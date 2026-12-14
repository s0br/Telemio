import XCTest
@testable import Telemio

final class LiveTranscriberTests: XCTestCase {
    func testStopWarnsOnlyForUnfinishedAppAudioDuringRecognition() {
        let app = AudioPacketGate()
        let mic = AudioPacketGate()
        XCTAssertTrue(mic.admit())
        func snapshot() -> LiveMetrics.Capture {
            .init(input: 0, busyDrops: 0, delivery: CaptureTiming().snapshot(at: 1),
                  appAudioPackets: app.snapshot(), microphonePackets: mic.snapshot())
        }
        XCTAssertEqual(Session.liveStopMessage(reason: nil, recognizing: true, capture: snapshot()), "")
        XCTAssertTrue(app.admit())
        let frozen = snapshot()
        app.finish(delivered: false)
        XCTAssertEqual(Session.liveStopMessage(reason: nil, recognizing: false, capture: frozen), "")
        XCTAssertEqual(Session.liveStopMessage(reason: nil, recognizing: true, capture: snapshot()), "")
        let warning = Session.liveStopMessage(reason: nil, recognizing: true, capture: frozen)
        XCTAssertTrue(warning.contains("missing final words"))
        let interrupted = Session.liveStopMessage(reason: "Access revoked.", recognizing: true, capture: frozen)
        XCTAssertTrue(interrupted.contains("Access revoked."))
        XCTAssertTrue(interrupted.contains(warning))
        XCTAssertEqual(Session.liveStopMessage(reason: nil, recognizing: true, capture: nil), "")
        mic.finish(delivered: false)
    }

    func testOptInRequestNeverAllowsNetworkRecognition() {
        let request = LiveTranscriber.localRequest()
        XCTAssertTrue(request.requiresOnDeviceRecognition)
        XCTAssertTrue(request.shouldReportPartialResults)
    }

    func testRejectsInvalidAppAudio() {
        XCTAssertNil(LiveTranscriber.Packet([], at: 0))
        XCTAssertNil(LiveTranscriber.Packet([.nan], at: 1))
        XCTAssertNil(LiveTranscriber.Packet([0.1], at: -.infinity))
        XCTAssertNil(LiveTranscriber.Packet([0.1], at: -0.1))
        XCTAssertNil(LiveTranscriber.Packet(Array(repeating: 1, count: 16_001), at: 0))
    }

    func testGapStartsNewRecognitionClockWithoutFillingInMissingAudio() throws {
        var window = LiveTranscriber.Window()
        let silence = try XCTUnwrap(LiveTranscriber.Packet([0, 0], at: 2))
        XCTAssertFalse(window.accept(silence))
        let first = try XCTUnwrap(LiveTranscriber.Packet(Array(repeating: 0.1, count: 8000), at: 12.125))
        XCTAssertTrue(window.accept(first))
        XCTAssertEqual(window.start, 12.125)
        XCTAssertEqual(window.duration, 0.5)
        XCTAssertFalse(window.needsRestart(try XCTUnwrap(.init([0.1], at: 12.625))))
        XCTAssertTrue(window.needsRestart(try XCTUnwrap(.init([0.1], at: 12.25))))
        XCTAssertTrue(window.needsRestart(try XCTUnwrap(.init([0.1], at: 13))))
    }

    func testQuietBoundaryAndContinuousInputLimit() throws {
        var window = LiveTranscriber.Window()
        XCTAssertTrue(window.accept(try XCTUnwrap(.init(Array(repeating: 0.4, count: 8000), at: 0))))
        XCTAssertFalse(window.ready)
        XCTAssertTrue(window.accept(try XCTUnwrap(.init(Array(repeating: 0, count: 8000), at: 0.5))))
        XCTAssertTrue(window.ready)
        var continuous = LiveTranscriber.Window()
        for second in 0..<14 {
            XCTAssertFalse(continuous.ready)
            XCTAssertTrue(continuous.accept(try XCTUnwrap(.init(Array(repeating: 0.05, count: 16_000), at: Double(second)))))
        }
        XCTAssertTrue(continuous.ready)
        XCTAssertEqual(continuous.duration, 14)
    }

    @MainActor
    func testCancellationPrecedesPermissionPrompt() async throws {
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await LiveTranscriber.start(onLines: { _ in XCTFail() }, onError: { _ in XCTFail() })
                XCTFail("Should not request permission")
            } catch is CancellationError {}
        }.value
    }
}
