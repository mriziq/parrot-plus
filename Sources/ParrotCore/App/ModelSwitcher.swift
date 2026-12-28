import Foundation

/// A transcriber whose model lifecycle the switcher can own.
protocol LoadableTranscriber: Transcriber, Sendable {
    func warmUp(progress: (@Sendable (Double) -> Void)?) async throws
    func unload() async
}

extension WhisperKitTranscriber: LoadableTranscriber {}

/// The menu-bar slots the model switcher updates.
@MainActor
protocol ModelSwitchMenu: AnyObject {
    func setModel(_ modelID: String)
    func setHotkeyHealth(_ health: HotkeyHealth)
}

extension MenuBarController: ModelSwitchMenu {}

/// Applies a model change while Parrot runs (#43): loads the new model behind
/// the menu bar, downloading it first if needed, while the current one keeps
/// serving presses, then swaps it into the `DictationController` between
/// dictations.
///
/// All model loads are serialized through this type, including the initial
/// startup load. CoreML/ANE compilation cannot be interrupted, so a change
/// while another model is still loading cancels that load and waits for its
/// task (and cleanup) to finish before starting the next one. Starting two
/// WhisperKit loads at once can wedge Apple's ANE compiler.
///
/// A failed non-startup load logs, shows a short status, and keeps the current
/// model; the setting stays as chosen, so the next change or the next launch
/// tries again. The initial load retries with backoff, since the login item
/// does not relaunch.
@MainActor
final class ModelSwitcher {
    /// The model the controller transcribes with once loaded, or the initial
    /// model while the first load is still running.
    private(set) var model: TranscriptionModel
    private var transcriber: any LoadableTranscriber
    /// Set by the daemon once the controller exists.
    weak var controller: DictationController?

    private let menuBar: any ModelSwitchMenu
    private let status: ModelLoadStatus
    private let engineFactory: (TranscriptionModel) -> any LoadableTranscriber
    private let retryDelay: TimeInterval
    private let maxRetryDelay: TimeInterval
    /// How long after download before a still-running load reports itself as
    /// preparing (compiling for the Neural Engine), and how often to tick.
    private let prepareGrace: TimeInterval
    private let prepareTick: TimeInterval

    /// Called once on the main actor after the first model is ready. The
    /// daemon starts the hotkey here, so a press never reaches an unloaded
    /// transcriber.
    var onFirstReady: (() -> Void)?

    /// The latest load job. Kept even when canceled: a newer job awaits it so
    /// two CoreML compilations never overlap.
    private var inFlight: Task<Void, Never>?
    private var inFlightJobID = 0
    private var nextJobID = 0
    /// Bumped on every selection, so a superseded load cannot swap or report.
    private var generation = 0
    private var started = false
    private var hasReadyModel = false
    /// The model a load is currently working toward, if any.
    private var pendingModelID: String?
    /// When preparation (compile) started for the current load, if the
    /// download is already done. Drives the elapsed clock in the status.
    private var prepareStartedAt: Date?
    private var prepareTicker: Task<Void, Never>?

    init(
        model: TranscriptionModel,
        transcriber: any LoadableTranscriber,
        menuBar: any ModelSwitchMenu,
        status: ModelLoadStatus? = nil,
        engineFactory: @escaping (TranscriptionModel) -> any LoadableTranscriber = {
            WhisperKitTranscriber(model: $0)
        },
        retryDelay: TimeInterval = 30,
        maxRetryDelay: TimeInterval = 600,
        prepareGrace: TimeInterval = 2,
        prepareTick: TimeInterval = 1
    ) {
        self.model = model
        self.transcriber = transcriber
        self.menuBar = menuBar
        self.status = status ?? .shared
        self.engineFactory = engineFactory
        self.retryDelay = retryDelay
        self.maxRetryDelay = maxRetryDelay
        self.prepareGrace = prepareGrace
        self.prepareTick = prepareTick
    }

    /// Starts loading the initial model. Call once, after wiring the
    /// controller and `onFirstReady`.
    func start() {
        guard !started else { return }
        started = true
        pendingModelID = model.id
        menuBar.setHotkeyHealth(.modelLoading)
        launch(model, engine: transcriber, generation: generation, startup: true)
    }

    /// Loads and swaps in `id`, a `ModelRegistry` id or nil for the
    /// recommended model.
    func select(_ id: String?) {
        guard let next = Daemon.knownModel(id).flatMap(ModelRegistry.find) ?? ModelRegistry.recommended() else { return }

        // Already loading this model: leave the in-flight job alone.
        if pendingModelID == next.id, inFlight != nil { return }

        // Back to the model already ready: cancel any pending load and restore
        // the menu/status to the active model.
        if hasReadyModel && next.id == model.id {
            generation += 1
            inFlight?.cancel()
            stopPrepareTicker()
            pendingModelID = nil
            status.show(nil)
            menuBar.setModel(model.id)
            return
        }

        // Before the initial load starts (or with no load pending), selecting
        // the current model is a no-op.
        if !hasReadyModel && next.id == model.id && pendingModelID == nil { return }

        let previous = inFlight
        previous?.cancel()
        generation += 1
        stopPrepareTicker()
        let generation = self.generation
        let startup = !hasReadyModel
        let engine = engineFactory(next)
        pendingModelID = next.id

        if next.id == model.id {
            status.show(nil)
            menuBar.setModel(model.id)
        } else {
            report(WhisperKitTranscriber.isCached(next) ? .loading : .downloading(nil), next, generation)
            Log.info("model: loading \(next.id) behind \(model.id)")
        }
        if startup {
            menuBar.setHotkeyHealth(.modelLoading)
        }
        launch(next, engine: engine, generation: generation, startup: startup, previous: previous)
    }

    private func launch(
        _ next: TranscriptionModel,
        engine: any LoadableTranscriber,
        generation: Int,
        startup: Bool,
        previous: Task<Void, Never>? = nil
    ) {
        nextJobID += 1
        let jobID = nextJobID
        // The switcher lives as long as the daemon, so the task holds it
        // strongly. It runs on the main actor except inside the awaits.
        let task = Task { @MainActor in
            // Never compile two models at once. A canceled task may still be
            // finishing a non-interruptible CoreML/ANE compile; wait for it
            // and its cleanup before starting this load.
            await previous?.value
            guard !Task.isCancelled, self.generation == generation else {
                if self.inFlightJobID == jobID { self.inFlight = nil }
                return
            }
            await self.load(next, engine: engine, generation: generation, startup: startup)
            if self.inFlightJobID == jobID { self.inFlight = nil }
        }
        inFlight = task
        inFlightJobID = jobID
    }

    private func load(
        _ next: TranscriptionModel,
        engine: any LoadableTranscriber,
        generation: Int,
        startup: Bool
    ) async {
        do {
            // A cached model goes straight to compiling; otherwise the
            // progress callback starts the preparation clock once the
            // download reports done.
            prepareStartedAt = WhisperKitTranscriber.isCached(next) ? Date() : nil
            report(prepareStartedAt == nil ? .downloading(nil) : .loading, next, generation)
            startPrepareTicker(for: next, generation: generation)
            if startup {
                try await warmUpWithRetries(engine, next: next, generation: generation)
            } else {
                try await engine.warmUp(progress: progressHandler(for: next, generation: generation))
            }
            stopPrepareTicker()
            try Task.checkCancellation()
            guard generation == self.generation else {
                await engine.unload()
                return
            }
            report(.loading, next, generation)
            // Swap between dictations: never under one that is recording
            // or transcribing.
            while (controller?.state ?? .idle) != .idle {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try Task.checkCancellation()
            guard generation == self.generation else {
                await engine.unload()
                return
            }
            await swap(to: next, engine: engine, generation: generation)
        } catch is CancellationError {
            stopPrepareTicker()
            await engine.unload()
        } catch {
            stopPrepareTicker()
            await engine.unload()
            guard generation == self.generation, !Task.isCancelled else { return }
            Log.error("couldn't load \(next.id): \(error); keeping \(model.id)")
            report(.failed, next, generation)
            pendingModelID = nil
        }
    }

    private func warmUpWithRetries(
        _ engine: any LoadableTranscriber,
        next: TranscriptionModel,
        generation: Int
    ) async throws {
        var delay = retryDelay
        while true {
            do {
                prepareStartedAt = WhisperKitTranscriber.isCached(next) ? Date() : nil
                try await engine.warmUp(progress: progressHandler(for: next, generation: generation))
                return
            } catch {
                if Task.isCancelled || generation != self.generation { throw CancellationError() }
                Log.error("\(StartupFailure.warmupFailed(error).message); retrying in \(Int(delay))s")
                menuBar.setHotkeyHealth(.modelFailed)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                delay = min(delay * 2, maxRetryDelay)
                if generation == self.generation { menuBar.setHotkeyHealth(.modelLoading) }
            }
        }
    }

    private func swap(
        to next: TranscriptionModel,
        engine: any LoadableTranscriber,
        generation: Int
    ) async {
        let outgoing = transcriber
        let firstReady = !hasReadyModel
        controller?.replaceTranscriber(engine)
        transcriber = engine
        model = next
        hasReadyModel = true
        pendingModelID = nil
        status.show(nil)
        menuBar.setModel(next.id)
        Log.info("model: \(next.id)")
        if firstReady {
            onFirstReady?()
            onFirstReady = nil
        }
        // Free the old model's memory. Nothing is transcribing with it: the
        // swap waited for the controller to go idle. Await it so the next
        // queued load cannot overlap an unload. At startup `engine` is the
        // transcriber we were handed, so skip unloading the pipeline we just
        // warmed up.
        if (outgoing as AnyObject) !== (engine as AnyObject) {
            await outgoing.unload()
        }
    }

    private func progressHandler(for next: TranscriptionModel, generation: Int) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor in
                guard let self, generation == self.generation else { return }
                if fraction >= 1 {
                    if self.prepareStartedAt == nil { self.prepareStartedAt = Date() }
                    self.report(.loading, next, generation)
                } else {
                    self.prepareStartedAt = nil
                    self.report(.downloading(fraction), next, generation)
                }
            }
        }
    }

    private func startPrepareTicker(for next: TranscriptionModel, generation: Int) {
        prepareTicker?.cancel()
        let grace = prepareGrace
        let tick = max(prepareTick, 0.001)
        let estimate = ModelLoadStatus.prepareEstimate(for: next)
        prepareTicker = Task { [weak self] in
            var lastShown = -1
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                guard generation == self.generation else { return }
                guard let start = self.prepareStartedAt else { continue }
                let elapsed = Date().timeIntervalSince(start)
                guard elapsed >= grace else { continue }
                let second = Int(elapsed)
                guard second != lastShown else { continue }
                lastShown = second
                self.report(.preparing(elapsed: elapsed, estimate: estimate), next, generation)
            }
        }
    }

    private func stopPrepareTicker() {
        prepareTicker?.cancel()
        prepareTicker = nil
        prepareStartedAt = nil
    }

    private func report(_ phase: ModelLoadStatus.Phase, _ next: TranscriptionModel, _ generation: Int) {
        // A progress callback can land after the swap it belonged to.
        guard generation == self.generation else { return }
        // Once a model is ready, progress for it is stale.
        if hasReadyModel && next.id == model.id { return }
        // Downloading → loading/preparing only moves forward; a late progress
        // callback must not put "downloading" back.
        if case .downloading = phase, let current = status.current, current.modelID == next.id {
            switch current.phase {
            case .loading, .preparing: return
            case .downloading, .failed: break
            }
        }
        let state = ModelLoadStatus.State(modelID: next.id, phase: phase)
        guard state != status.current else { return }
        status.show(state)
        menuBar.setModel(hasReadyModel ? "\(model.id) · \(state.text)" : state.text)
    }
}

/// A model loading behind the one in use, for the Settings window and the
/// menu. One daemon, one status: `shared` is the only instance the app uses.
@MainActor
final class ModelLoadStatus: ObservableObject {
    static let shared = ModelLoadStatus()

    enum Phase: Equatable {
        /// Fraction done, 0 to 1, once the download reports one.
        case downloading(Double?)
        case loading
        /// Downloaded; CoreML is compiling the model for the Neural Engine on
        /// first use. `estimate` is a rough total from the model's size.
        case preparing(elapsed: TimeInterval, estimate: TimeInterval?)
        case failed
    }

    struct State: Equatable {
        var modelID: String
        var phase: Phase

        /// For example "downloading whisper-large-v3-turbo… 42%".
        var text: String {
            switch phase {
            case .downloading(let fraction?):
                return "downloading \(modelID)… \(Int((fraction * 100).rounded(.down)))%"
            case .downloading(nil):
                return "downloading \(modelID)…"
            case .loading:
                return "loading \(modelID)…"
            case .preparing(let elapsed, let estimate):
                let clock = ModelLoadStatus.clock(elapsed)
                if let estimate, elapsed < estimate {
                    return "preparing \(modelID) for Apple Neural Engine (first time only)… \(clock) elapsed, about \(ModelLoadStatus.remaining(estimate - elapsed)) left"
                }
                if estimate == nil {
                    return "preparing \(modelID) for Apple Neural Engine… \(clock) elapsed"
                }
                return "still preparing \(modelID) for Apple Neural Engine… \(clock) elapsed"
            case .failed:
                return "couldn't load \(modelID)"
            }
        }
    }

    /// Elapsed clock as m:ss (or h:mm:ss past an hour).
    nonisolated static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Time left as whole seconds under a minute, else rounded-up minutes.
    nonisolated static func remaining(_ seconds: TimeInterval) -> String {
        let rounded = max(0, Int(seconds.rounded(.up)))
        return rounded >= 60 ? "\(Int((Double(rounded) / 60).rounded(.up))) min" : "\(rounded) s"
    }

    /// Rough first-run Neural Engine compile time by model size: base takes
    /// seconds, small under a minute, large and turbo around a dozen minutes.
    /// A guide only; the elapsed clock is the truth.
    nonisolated static func prepareEstimate(for model: TranscriptionModel) -> TimeInterval {
        switch model.sizeMB {
        case ..<250: return 10
        case ..<550: return 40
        default: return 12 * 60
        }
    }

    /// Nil when no load is running or has just failed.
    @Published private(set) var current: State?

    func show(_ state: State?) {
        // Whole percents only: the menu and the window need no finer steps.
        if let state, let current, state.text == current.text { return }
        current = state
    }
}
