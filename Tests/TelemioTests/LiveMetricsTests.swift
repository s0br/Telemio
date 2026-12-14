import XCTest
@testable import Telemio

final class LiveMetricsTests: XCTestCase {
    func testAudioQueueCountsBusyAndSkippedSeparatelyAndRecoversCapacity() {
        let app = AudioPacketGate()
        let mic = AudioPacketGate()
        for _ in 0..<8 { XCTAssertTrue(app.admit()) }
        XCTAssertFalse(app.admit())
        XCTAssertEqual(app.snapshot().inFlight, 8)
        XCTAssertEqual(mic.snapshot().offered, 0)
        app.finish(delivered: false)
        XCTAssertTrue(app.admit())
        for _ in 0..<8 { app.finish(delivered: true) }
        let counts = app.snapshot()
        XCTAssertEqual(counts.offered, 10)
        XCTAssertEqual(counts.busyDrops, 1)
        XCTAssertEqual(counts.skipped, 1)
        XCTAssertEqual(counts.delivered, 8)
        XCTAssertEqual(counts.inFlight, 0)
    }

    func testPollingDoesNotConsumeFramesAndRatesDecayDuringStalls() throws {
        let timing = CaptureTiming()
        timing.input(frame: 0, host: 100, presentation: 99.99)
        timing.processed(host: 100.01)
        let before = timing.snapshot(at: 100.02)
        XCTAssertNil(before.callbackToUIMS)
        XCTAssertNil(before.sinceLastUIReceiptMS)
        XCTAssertNil(before.rates)
        XCTAssertEqual(before.workerCompletions, 1)
        XCTAssertEqual(before.timedReceipts, 0)

        XCTAssertNotNil(timing.receive(0, host: 100.04))
        // Rates count (host - span, host]. The origin at 100 is excluded.
        timing.input(frame: nil, host: 100.25)
        timing.input(frame: nil, host: 100.5)
        let active = timing.snapshot(at: 101.5)
        XCTAssertEqual(active.timedReceipts, 1)
        XCTAssertEqual(try XCTUnwrap(active.callbackToUIMS?.p50), 40, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(active.framePTSToUIMS?.p95), 50, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(active.sinceLastUIReceiptMS), 1_460, accuracy: 0.001)
        let rates = try XCTUnwrap(active.rates)
        XCTAssertEqual(rates.seconds, 1.5)
        XCTAssertEqual(rates.inputFPS, 2 / 1.5)
        XCTAssertEqual(rates.workerFPS, 1 / 1.5)
        XCTAssertEqual(rates.uiFPS, 1 / 1.5)
        let idle = timing.snapshot(at: 104)
        XCTAssertEqual(idle.rates?.seconds, 3)
        XCTAssertEqual(idle.rates?.inputFPS, 0)
        XCTAssertEqual(idle.rates?.uiFPS, 0)
        XCTAssertEqual(idle.timedReceipts, 1)
        XCTAssertEqual(idle.callbackToUIMS?.count, 1)
    }

    func testIncompatiblePTSCannotRecycleOldMeasurements() throws {
        let timing = CaptureTiming()
        for i in 0...300 {
            let host = 500 + Double(i)
            timing.input(frame: Double(i), host: host, presentation: i == 0 ? host : 0)
            XCTAssertNotNil(timing.receive(Double(i), host: host + Double(i) / 1_000))
            if i == 1 {
                let mixed = timing.snapshot(at: 502)
                XCTAssertEqual(mixed.framePTSToUIMS?.count, 1)
                XCTAssertEqual(mixed.callbackToUIMS?.count, 2)
            }
        }
        let last = timing.snapshot(at: 801)
        XCTAssertEqual(last.timedReceipts, 301)
        XCTAssertNil(last.framePTSToUIMS)
        let sample = try XCTUnwrap(last.callbackToUIMS)
        XCTAssertEqual(sample.count, 300)
        XCTAssertEqual(sample.p50, 150, accuracy: 0.001)
        XCTAssertEqual(sample.p95, 285, accuracy: 0.001)
        XCTAssertNil(LiveMetrics.Distribution([.nan, .infinity, -1]))
    }

    func testCoverageUsesTimeWindowsAndSeparatesMissingAndUnavailable() throws {
        let box = FaceSample(id: 7, box: .zero, points: [], quality: 0, brow: nil, eye: nil, mouth: nil)
        let landmarks = FaceSample(id: 8, box: .zero, points: [CGPoint(x: 0.3, y: 0.4)],
                                   quality: 1, brow: nil, eye: nil, mouth: nil)
        let frames: [AnalysisFrame] = [
            .init(time: 1, faces: [box, box, box]),
            .init(time: 2, faces: []),
            .init(time: 3, faces: [box]),
            .init(time: 4, faces: [box, landmarks])
        ]
        let video = try XCTUnwrap(LiveMetrics.VideoCoverage(frames, at: 4, posture: false, previewTime: 3.94))
        XCTAssertEqual(video.frames, 3)
        XCTAssertEqual(video.framesWithFaces, 2)
        XCTAssertEqual(video.framesWithLandmarks, 1)
        XCTAssertEqual(video.peakFaces, 2)
        XCTAssertNil(video.framesWithPoses)
        XCTAssertEqual(try XCTUnwrap(video.previewLagMS), 60, accuracy: 0.001)
        XCTAssertNil(LiveMetrics.VideoCoverage(frames, at: 7, posture: true, previewTime: nil))
        var trace = VoiceTrace()
        trace.append([.init(time: 1, pitchHz: 131, levelDB: -34),
                      .init(time: 12, pitchHz: nil, levelDB: -60),
                      .init(time: 13, pitchHz: 127, levelDB: -20)])
        let audio = LiveMetrics.AudioCoverage(trace, at: 13)
        XCTAssertEqual(audio.windows, 2)
        XCTAssertEqual(audio.withPitch, 1)
        XCTAssertEqual(audio.withLevel, 2)
        let replay = LiveMetrics.Replay(.init(range: 10...23.5, count: 77, dropped: 3))
        XCTAssertEqual(replay.retainedFrames, 77)
        XCTAssertEqual(replay.mediaSpanSeconds, 13.5)
        XCTAssertEqual(replay.dropped, 3)
    }

    @MainActor
    func testStopFreezesAnonymousJSONUntilSourceChanges() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        XCTAssertNil(session.liveMetricsSnapshot())
        session.beginLiveReview(title: "secret-room")
        session.note = "secret-note"
        session.lines = [.init(start: 0, end: 1, speaker: "secret-speaker", text: "secret-text")]
        session.appAudio = true
        session.rollingReplay = RollingReplay(appAudio: true, microphone: false)
        let mailbox = LiveMailbox()
        mailbox.send(.init(frame: .init(time: 2, faces: []), events: [],
                           suggestion: "secret-caption", costMS: 19), aspect: 1, preview: nil)
        session.receive(try XCTUnwrap(mailbox.take()))
        session.voice.append([.init(time: 1, pitchHz: 141.123, levelDB: -12.345)])
        let active = try XCTUnwrap(session.liveMetricsSnapshot())
        XCTAssertNil(active.capture)
        XCTAssertNil(active.elapsedSeconds)
        XCTAssertNil(active.recentVideo)
        XCTAssertEqual(active.analysisMS?.count, 1)
        XCTAssertEqual(active.analysisMS?.p95, 19)
        XCTAssertEqual(active.appAudio?.windows, 1)
        XCTAssertNil(active.microphone)
        XCTAssertTrue(active.replayEnabled)
        XCTAssertNil(active.replay)

        session.stopLive()
        XCTAssertNil(session.rollingReplay)
        let data = try XCTUnwrap(session.liveMetricsSnapshot()).json()
        let snapshot = try JSONDecoder().decode(LiveMetrics.self, from: data)
        XCTAssertEqual(snapshot.kind, "live")
        XCTAssertEqual(snapshot.schemaVersion, 1)
        XCTAssertTrue(snapshot.replayEnabled)
        let text = String(decoding: data, as: UTF8.self)
        for restricted in ["secret-", "141.123", "-12.345", "microphone", "sourceID", "windowTitle"] {
            XCTAssertFalse(text.contains(restricted))
        }
        session.appAudio = false
        XCTAssertEqual(try session.liveMetricsSnapshot()?.json(), data)
        session.closeSource()
        XCTAssertNil(session.liveMetricsSnapshot())
        XCTAssertNil(session.finalLiveMetrics)
    }
}
