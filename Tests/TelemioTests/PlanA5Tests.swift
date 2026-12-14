#if DEBUG
import XCTest
@testable import Telemio

final class PlanA5Tests: XCTestCase {
    private func data(_ op: String, _ args: [String: Any] = [:]) throws -> Data {
        var row: [String: Any] = ["schemaVersion": 1, "sequence": 1, "generation": 0, "op": op]
        for (name, value) in args { row[name] = value }
        return try JSONSerialization.data(withJSONObject: row)
    }

    func testRejectsUnsafeAndStaleRequestsBeforeExecuting() throws {
        for input in [
            try data("live"), try data("assistant"), try data("capture"), try data("unknown"),
            try data("open", ["value":"../recording.mov"]), try data("open", ["value":"pattern","url":"https://invalid.invalid"]),
            try data("open", ["value":"pattern","schemaVersion":2]), try data("search", ["value":"../directory"]),
            try data("seek", ["seconds":5]), try data("seek", ["seconds":-1]), try data("select", ["index":-7]),
            try data("play", ["generation":4]), try data("play", ["sequence":2]), Data(repeating: 16, count: 2100)
        ] {
            XCTAssertThrowsError(try ScenarioCommand.parse(input, sequence: 1, generation: 0))
        }
        let valid = try ScenarioCommand.parse(data("open", ["value":"pattern"]), sequence: 1, generation: 0)
        XCTAssertEqual(valid.op.rawValue, "open")
    }

    func testFrameReferenceIsIndependentOfPlayhead() throws {
        try ScenarioAssertions.checkSeek(request: 1.54, playhead: 1.54, frame: 1.5)
        XCTAssertThrowsError(try ScenarioAssertions.checkSeek(request: 1.54, playhead: 1.54, frame: 1.54))
        XCTAssertThrowsError(try ScenarioAssertions.checkSeek(request: 1.54, playhead: 1.53, frame: 1.5))
        XCTAssertThrowsError(try ScenarioAssertions.checkSeek(request: 1, playhead: 1, frame: nil))
    }

    @MainActor func testIdleCommandsAndDeadline() async throws {
        let fixture = try WorkflowJourney()
        defer { fixture.clean() }
        let driver = ScenarioDriver(fixture)
        do {
            _ = try await driver.step(data("play"))
            XCTFail("Play cannot start without a fixture")
        } catch ScenarioFailure.invalidState { }
        do {
            try await ScenarioAssertions.until(fixture.session, timeoutMS: 30) { false }
            XCTFail("An idle session must time out")
        } catch ScenarioFailure.timeout { }
        XCTAssertNil(fixture.session.player.currentItem)
    }
}
#endif
