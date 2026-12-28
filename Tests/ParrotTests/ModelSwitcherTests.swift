import XCTest
@testable import ParrotCore

@MainActor
final class ModelSwitcherTests: XCTestCase {
    func testStartupAndModelChangeNeverCompileConcurrently() async {
        let base = model("whisper-base.en")
        let small = model("whisper-small.en")
        let log = EngineLog()
        let baseGate = Gate()
        let baseEngine = MockEngine(modelID: base.id, name: "base", log: log, gate: baseGate)
        let smallEngine = MockEngine(modelID: small.id, name: "small", log: log)
        let menu = FakeMenu()
        let status = ModelLoadStatus()
        var ready = 0

        let switcher = ModelSwitcher(
            model: base,
            transcriber: baseEngine,
            menuBar: menu,
            status: status,
            engineFactory: engines(baseEngine, smallEngine),
            retryDelay: 0.001
        )
        switcher.onFirstReady = { ready += 1 }
        switcher.start()

        await waitFor("base starts") { await log.snapshot() == [.loading("base")] }
        switcher.select(small.id)
        try? await Task.sleep(nanoseconds: 50_000_000)

        let before = await log.snapshot()
        XCTAssertEqual(before, [.loading("base")], "small must wait for the in-flight compile")
        XCTAssertEqual(switcher.model.id, base.id)
        XCTAssertEqual(ready, 0)

        baseGate.open()
        await waitFor("small active") { switcher.model.id == small.id && status.current == nil }

        let events = await log.snapshot()
        let baseLoaded = events.firstIndex(of: .loaded("base"))
        let smallLoading = events.firstIndex(of: .loading("small"))
        XCTAssertNotNil(baseLoaded)
        XCTAssertNotNil(smallLoading)
        if let baseLoaded, let smallLoading {
            XCTAssertLessThan(baseLoaded, smallLoading)
        }
        XCTAssertTrue(events.contains(.unloaded("base")))
        XCTAssertEqual(ready, 1)
        XCTAssertEqual(menu.modelTitles.last, small.id)
    }

    func testRapidSelectionsOnlyLoadTheLatestAfterTheInFlightLoadFinishes() async {
        let base = model("whisper-base.en")
        let smallEn = model("whisper-small.en")
        let small = model("whisper-small")
        let log = EngineLog()
        let baseGate = Gate()
        let baseEngine = MockEngine(modelID: base.id, name: "base", log: log, gate: baseGate)
        let smallEnEngine = MockEngine(modelID: smallEn.id, name: "smallEn", log: log)
        let smallEngine = MockEngine(modelID: small.id, name: "small", log: log)
        let menu = FakeMenu()
        let status = ModelLoadStatus()
        var ready = 0

        let switcher = ModelSwitcher(
            model: base,
            transcriber: baseEngine,
            menuBar: menu,
            status: status,
            engineFactory: engines(baseEngine, smallEnEngine, smallEngine),
            retryDelay: 0.001
        )
        switcher.onFirstReady = { ready += 1 }
        switcher.start()

        await waitFor("base starts") { await log.snapshot() == [.loading("base")] }
        switcher.select(smallEn.id)
        switcher.select(small.id)
        baseGate.open()

        await waitFor("only the latest model swapped in") {
            switcher.model.id == small.id && status.current == nil
        }
        let events = await log.snapshot()
        XCTAssertFalse(events.contains(.loading("smallEn")))
        let baseLoaded = events.firstIndex(of: .loaded("base"))
        let smallLoading = events.firstIndex(of: .loading("small"))
        XCTAssertNotNil(baseLoaded)
        XCTAssertNotNil(smallLoading)
        if let baseLoaded, let smallLoading {
            XCTAssertLessThan(baseLoaded, smallLoading)
        }
        XCTAssertEqual(ready, 1)
        XCTAssertEqual(menu.modelTitles.last, small.id)
    }

    func testSelectingActiveModelCancelsPendingLoadAndStillSerializesTheNextLoad() async {
        let base = model("whisper-base.en")
        let small = model("whisper-small.en")
        let multi = model("whisper-small")
        let log = EngineLog()
        let baseEngine = MockEngine(modelID: base.id, name: "base", log: log)
        let smallGate = Gate()
        let smallEngine = MockEngine(modelID: small.id, name: "small", log: log, gate: smallGate)
        let multiEngine = MockEngine(modelID: multi.id, name: "multi", log: log)
        let menu = FakeMenu()
        let status = ModelLoadStatus()
        var ready = 0

        let switcher = ModelSwitcher(
            model: base,
            transcriber: baseEngine,
            menuBar: menu,
            status: status,
            engineFactory: engines(baseEngine, smallEngine, multiEngine),
            retryDelay: 0.001
        )
        switcher.onFirstReady = { ready += 1 }
        switcher.start()

        await waitFor("base ready") { switcher.model.id == base.id && ready == 1 && status.current == nil }
        switcher.select(small.id)
        await waitFor("small starts loading") { await log.snapshot().contains(.loading("small")) }
        XCTAssertEqual(status.current?.modelID, small.id)

        // Back to the ready model: the pending load is canceled and the UI
        // shows the active model again.
        switcher.select(base.id)
        XCTAssertNil(status.current)
        XCTAssertEqual(menu.modelTitles.last, base.id)
        XCTAssertEqual(switcher.model.id, base.id)

        // A new selection must wait for the canceled (but non-interruptible)
        // small compile to finish and unload before starting.
        switcher.select(multi.id)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let beforeGate = await log.snapshot()
        XCTAssertFalse(beforeGate.contains(.loading("multi")))

        smallGate.open()
        await waitFor("multi active") { switcher.model.id == multi.id && status.current == nil }
        let events = await log.snapshot()
        let smallLoaded = events.firstIndex(of: .loaded("small"))
        let multiLoading = events.firstIndex(of: .loading("multi"))
        XCTAssertNotNil(smallLoaded)
        XCTAssertNotNil(multiLoading)
        if let smallLoaded, let multiLoading {
            XCTAssertLessThan(smallLoaded, multiLoading)
        }
        XCTAssertEqual(ready, 1)
        XCTAssertEqual(menu.modelTitles.last, multi.id)
    }

    func testPreparingStatusShowsWhileCompilingBehindActiveModel() async {
        let base = model("whisper-base.en")
        let small = model("whisper-small.en")
        let log = EngineLog()
        let baseEngine = MockEngine(modelID: base.id, name: "base", log: log)
        let smallGate = Gate()
        let smallEngine = MockEngine(
            modelID: small.id,
            name: "small",
            log: log,
            reportsDownloaded: true,
            gate: smallGate
        )
        let menu = FakeMenu()
        let status = ModelLoadStatus()

        let switcher = ModelSwitcher(
            model: base,
            transcriber: baseEngine,
            menuBar: menu,
            status: status,
            engineFactory: engines(baseEngine, smallEngine),
            retryDelay: 0.001,
            prepareGrace: 0.005,
            prepareTick: 0.005
        )
        switcher.start()
        await waitFor("base ready") { switcher.model.id == base.id && status.current == nil }

        switcher.select(small.id)
        await waitFor("preparing status") {
            if case .preparing = status.current?.phase { return true }
            return false
        }
        if case .preparing(let elapsed, let estimate) = status.current?.phase {
            XCTAssertGreaterThanOrEqual(elapsed, 0)
            XCTAssertEqual(estimate, 40)
        } else {
            XCTFail("expected preparing phase")
        }
        XCTAssertEqual(status.current?.modelID, small.id)
        XCTAssertTrue(menu.modelTitles.last?.contains("preparing \(small.id)") == true)
        XCTAssertEqual(switcher.model.id, base.id, "the active model serves presses while preparing")

        smallGate.open()
        await waitFor("small active") { switcher.model.id == small.id && status.current == nil }
        XCTAssertEqual(menu.modelTitles.last, small.id)
    }

    func testStartupReportsPreparingAndClearsOnReady() async {
        let base = model("whisper-base.en")
        let log = EngineLog()
        let gate = Gate()
        let engine = MockEngine(
            modelID: base.id,
            name: "base",
            log: log,
            reportsDownloaded: true,
            gate: gate
        )
        let menu = FakeMenu()
        let status = ModelLoadStatus()
        var ready = 0

        let switcher = ModelSwitcher(
            model: base,
            transcriber: engine,
            menuBar: menu,
            status: status,
            engineFactory: engines(engine),
            retryDelay: 0.001,
            prepareGrace: 0.005,
            prepareTick: 0.005
        )
        switcher.onFirstReady = { ready += 1 }
        switcher.start()

        await waitFor("startup preparing status") {
            guard status.current?.modelID == base.id else { return false }
            if case .preparing = status.current?.phase { return true }
            return false
        }
        XCTAssertEqual(ready, 0)
        XCTAssertTrue(menu.modelTitles.last?.contains("preparing \(base.id)") == true)

        gate.open()
        await waitFor("base ready") { switcher.model.id == base.id && ready == 1 && status.current == nil }
        XCTAssertEqual(menu.modelTitles.last, base.id)
    }

    func testStartupFailureRetriesThenStartsHotkeyOnFirstReady() async {
        let base = model("whisper-base.en")
        let log = EngineLog()
        let failing = MockEngine(modelID: base.id, name: "base", log: log, failuresBeforeSuccess: 1)
        let menu = FakeMenu()
        let status = ModelLoadStatus()
        var ready = 0

        let switcher = ModelSwitcher(
            model: base,
            transcriber: failing,
            menuBar: menu,
            status: status,
            engineFactory: engines(failing),
            retryDelay: 0.001,
            maxRetryDelay: 0.002
        )
        switcher.onFirstReady = { ready += 1 }
        switcher.start()

        await waitFor("base ready after retry") { switcher.model.id == base.id && ready == 1 }
        let events = await log.snapshot()
        XCTAssertEqual(events, [.loading("base"), .failed("base"), .loading("base"), .loaded("base")])
        XCTAssertTrue(menu.health.contains(.modelFailed))
        XCTAssertTrue(menu.health.contains(.modelLoading))
        XCTAssertNil(status.current)
    }

    func testFailedModelChangeKeepsActiveModelAndReportsFailure() async {
        let base = model("whisper-base.en")
        let small = model("whisper-small.en")
        let log = EngineLog()
        let baseEngine = MockEngine(modelID: base.id, name: "base", log: log)
        let failing = MockEngine(
            modelID: small.id,
            name: "small",
            log: log,
            failuresBeforeSuccess: Int.max
        )
        let menu = FakeMenu()
        let status = ModelLoadStatus()
        var ready = 0

        let switcher = ModelSwitcher(
            model: base,
            transcriber: baseEngine,
            menuBar: menu,
            status: status,
            engineFactory: engines(baseEngine, failing),
            retryDelay: 0.001
        )
        switcher.onFirstReady = { ready += 1 }
        switcher.start()

        await waitFor("base ready") { switcher.model.id == base.id && ready == 1 && status.current == nil }
        switcher.select(small.id)

        await waitFor("small failure") {
            status.current == ModelLoadStatus.State(modelID: small.id, phase: .failed)
        }
        XCTAssertEqual(switcher.model.id, base.id)
        XCTAssertEqual(ready, 1)
        XCTAssertEqual(menu.modelTitles.last, "\(base.id) · couldn't load \(small.id)")
        let failureEvents = await log.snapshot().filter {
            $0 == .loading("small") || $0 == .failed("small") || $0 == .unloaded("small")
        }
        XCTAssertEqual(failureEvents, [.loading("small"), .failed("small"), .unloaded("small")])

        switcher.select(base.id)
        XCTAssertNil(status.current)
        XCTAssertEqual(menu.modelTitles.last, base.id)
    }

    // MARK: - Helpers

    private func model(_ id: String) -> TranscriptionModel {
        fatalErrorIfMissing(ModelRegistry.find(id))
    }

    private func fatalErrorIfMissing(_ model: TranscriptionModel?, file: StaticString = #filePath, line: UInt = #line) -> TranscriptionModel {
        guard let model else {
            XCTFail("model not found in registry", file: file, line: line)
            fatalError("model not found in registry")
        }
        return model
    }

    private func engines(_ list: MockEngine...) -> (TranscriptionModel) -> any LoadableTranscriber {
        let map = Dictionary(uniqueKeysWithValues: list.map { ($0.modelID, $0) })
        return { model in
            guard let engine = map[model.id] else {
                XCTFail("unexpected model \(model.id)")
                fatalError("unexpected model \(model.id)")
            }
            return engine
        }
    }

    private func waitFor(
        _ description: String,
        timeout: TimeInterval = 3,
        until condition: @escaping @MainActor () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for \(description)")
    }
}

@MainActor
private final class FakeMenu: ModelSwitchMenu {
    var modelTitles: [String] = []
    var health: [HotkeyHealth] = []

    func setModel(_ modelID: String) {
        modelTitles.append(modelID)
    }

    func setHotkeyHealth(_ health: HotkeyHealth) {
        self.health.append(health)
    }
}

private actor EngineLog {
    enum Event: Equatable {
        case loading(String)
        case loaded(String)
        case failed(String)
        case unloaded(String)
    }

    private var events: [Event] = []

    func append(_ event: Event) {
        events.append(event)
    }

    func snapshot() -> [Event] {
        events
    }
}

private enum MockEngineError: Error {
    case failed
}

private actor MockEngine: LoadableTranscriber {
    let modelID: String
    private let name: String
    private let log: EngineLog
    private let gate: Gate?
    private let failuresBeforeSuccess: Int
    private let reportsDownloaded: Bool
    private var attempts = 0

    init(
        modelID: String,
        name: String,
        log: EngineLog,
        reportsDownloaded: Bool = false,
        gate: Gate? = nil,
        failuresBeforeSuccess: Int = 0
    ) {
        self.modelID = modelID
        self.name = name
        self.log = log
        self.reportsDownloaded = reportsDownloaded
        self.gate = gate
        self.failuresBeforeSuccess = failuresBeforeSuccess
    }

    func warmUp(progress: (@Sendable (Double) -> Void)?) async throws {
        await log.append(.loading(name))
        attempts += 1
        if reportsDownloaded { progress?(1) }
        if let gate { await gate.wait() }
        if attempts <= failuresBeforeSuccess {
            await log.append(.failed(name))
            throw MockEngineError.failed
        }
        await log.append(.loaded(name))
    }

    func unload() async {
        await log.append(.unloaded(name))
    }

    func transcribe(_ audio: [Float], context: TranscriptionContext) async throws -> Transcript {
        throw TranscriberError.notLoaded
    }
}

private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}
