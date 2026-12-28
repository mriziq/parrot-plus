import XCTest
@testable import ParrotCore

@MainActor
final class ModelLoadStatusTests: XCTestCase {
    func testText() {
        typealias State = ModelLoadStatus.State
        XCTAssertEqual(State(modelID: "whisper-small", phase: .downloading(nil)).text, "downloading whisper-small…")
        XCTAssertEqual(State(modelID: "whisper-small", phase: .downloading(0.426)).text, "downloading whisper-small… 42%")
        XCTAssertEqual(State(modelID: "whisper-small", phase: .loading).text, "loading whisper-small…")
        XCTAssertEqual(State(modelID: "whisper-small", phase: .failed).text, "couldn't load whisper-small")
    }

    func testPreparingText() {
        typealias State = ModelLoadStatus.State
        XCTAssertEqual(
            State(modelID: "whisper-large-v3-turbo-632mb", phase: .preparing(elapsed: 252, estimate: 720)).text,
            "preparing whisper-large-v3-turbo-632mb for Apple Neural Engine (first time only)… 4:12 elapsed, about 8 min left"
        )
        XCTAssertEqual(
            State(modelID: "whisper-base.en", phase: .preparing(elapsed: 5, estimate: 10)).text,
            "preparing whisper-base.en for Apple Neural Engine (first time only)… 0:05 elapsed, about 5 s left"
        )
        XCTAssertEqual(
            State(modelID: "whisper-large-v3-turbo-632mb", phase: .preparing(elapsed: 800, estimate: 720)).text,
            "still preparing whisper-large-v3-turbo-632mb for Apple Neural Engine… 13:20 elapsed"
        )
        XCTAssertEqual(
            State(modelID: "custom", phase: .preparing(elapsed: 65, estimate: nil)).text,
            "preparing custom for Apple Neural Engine… 1:05 elapsed"
        )
    }

    func testPrepareEstimateScalesWithModelSize() {
        func estimate(_ id: String) -> TimeInterval? {
            ModelRegistry.find(id).map(ModelLoadStatus.prepareEstimate(for:))
        }
        XCTAssertEqual(estimate("whisper-base.en"), 10)
        XCTAssertEqual(estimate("whisper-small.en"), 40)
        XCTAssertEqual(estimate("whisper-distil-large-v3-turbo-600mb"), 720)
        XCTAssertEqual(estimate("whisper-large-v3-turbo-632mb"), 720)
    }

    func testShowsWholePercentStepsOnly() {
        let status = ModelLoadStatus()
        var changes = 0
        let sink = status.objectWillChange.sink { changes += 1 }
        status.show(.init(modelID: "m", phase: .downloading(0.101)))
        status.show(.init(modelID: "m", phase: .downloading(0.104)))
        status.show(.init(modelID: "m", phase: .downloading(0.111)))
        status.show(nil)
        XCTAssertEqual(changes, 3)
        XCTAssertNil(status.current)
        _ = sink
    }
}
