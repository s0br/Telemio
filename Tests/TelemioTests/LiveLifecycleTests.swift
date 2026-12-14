import XCTest
@testable import Telemio

final class LiveLifecycleTests: XCTestCase {
    func testDelayedIncreasingPTSDoesNotRewindTheIdleProjection() {
        let clock = CaptureClock()
        XCTAssertEqual(clock.observe(100, host: 100), 0)
        XCTAssertEqual(clock.projected(at: 105), 5)
        XCTAssertEqual(clock.observe(101, screenAccepted: true, host: 105), 1)
        XCTAssertEqual(clock.elapsed(), 1)
        XCTAssertEqual(clock.projected(at: 105), 5)
        XCTAssertEqual(clock.projected(at: 107), 7)
        XCTAssertFalse(CaptureWatch.fresh(1, now: clock.projected(at: 107) ?? 0))
        XCTAssertEqual(clock.observe(102, host: 107), 2)
        XCTAssertEqual(clock.projected(at: 108), 8)
        XCTAssertEqual(clock.observe(110, host: 108), 10)
        XCTAssertEqual(clock.projected(at: 109), 11)
        XCTAssertEqual(clock.stats().input, 1)
    }

    func testClosingInboxReleasesPartialPCMAndDrainsMeasurementsOnce() throws {
        var engine: VoiceEngine? = VoiceEngine()
        weak var retained = engine
        let inbox = LiveVoiceInbox(engine: try XCTUnwrap(engine))
        engine = nil
        inbox.feed(Array(repeating: 0, count: 2_400), at: 0)
        XCTAssertNotNil(retained)
        let points = inbox.close()
        XCTAssertEqual(points.count, 1)
        XCTAssertNil(retained)
        inbox.feed(Array(repeating: 0, count: 3_200), at: 0.15)
        XCTAssertTrue(inbox.drain().isEmpty)
        XCTAssertTrue(inbox.close().isEmpty)
    }

    @MainActor
    func testResizeDropsCoalescedDraftAndEventsAndClearsDisplayedOCR() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Geometry")
        let gate = CaptureVideoState()
        let size = CGSize(width: 640, height: 360)
        let mailbox = LiveMailbox()
        func send(_ time: Double, _ caption: String?, from start: Double) {
            XCTAssertTrue(gate.admit(time, pixels: size, content: nil))
            let marker = MotionEvent(track: 1, start: start, end: time, label: "Blink", change: -80)
            mailbox.send(.init(frame: .init(time: time, faces: []), events: [marker],
                               suggestion: caption, costMS: 1), aspect: 16 / 9)
        }
        gate.configure(window: size, pixels: size)
        send(1, "Visible OCR", from: 1)
        session.receive(try XCTUnwrap(mailbox.take(accepting: gate.canDisplay)))
        XCTAssertEqual(session.proposedCaption, "Visible OCR")
        send(1.1, "Pending OCR", from: 1)
        gate.configure(window: size, pixels: size)
        send(1.2, nil, from: 1.1)
        send(1.3, nil, from: 1.2)
        session.discardInvalidPreview(canDisplay: gate.canDisplay)
        XCTAssertTrue(session.proposedCaption.isEmpty)
        let fresh = try XCTUnwrap(mailbox.take(accepting: gate.canDisplay))
        XCTAssertNil(fresh.caption)
        XCTAssertTrue(fresh.packet.clearCaption)
        XCTAssertEqual(fresh.events.map(\.confirmation), [1.3])
        session.receive(fresh)
        XCTAssertTrue(session.proposedCaption.isEmpty)
        send(4, "New OCR", from: 1.2)
        let long = try XCTUnwrap(mailbox.take(accepting: { CaptureWatch.fresh($0, now: 4) },
                                              currentGeometry: gate.canDisplay))
        XCTAssertEqual(long.events.first?.start, 1.2)
        XCTAssertEqual(long.caption?.text, "New OCR")
    }

    // Deterministic capture times and controlled completions exercise the
    // production gates and mailbox without requesting any device access.
    private final class Input {
        let clock = CaptureClock()
        let timing = CaptureTiming()
        let gate = CaptureVideoState()
        let queue = LiveMailbox()
        let size = CGSize(width: 1280, height: 720)
        init() { gate.configure(window: size, pixels: size) }
        func send(_ pts: Double, busy: Bool = false) {
            let host = pts + 0.01
            let t = clock.observe(pts, screenAccepted: !busy, host: host)
            let admitted = !busy && gate.admit(t, pixels: size, content: nil)
            timing.input(frame: admitted ? t : nil, host: host, presentation: pts)
            guard admitted else { return }
            timing.analyzed(frame: t, host: host + 0.020)
            let packet = Analyzer.Packet(frame: .init(time: t, faces: []), events: [],
                                         suggestion: nil, costMS: 20)
            queue.send(packet, aspect: 16 / 9)
            timing.processed(host: host + 0.030)
        }
    }

    func testControlledSourceAccountsForCoalescingLatePacketsAndTimingStages() throws {
        let source = Input()
        source.send(10)
        source.send(10.04, busy: true)
        source.send(10.25)
        let t = try XCTUnwrap(source.queue.take(accepting: source.gate.canDisplay)).packet.frame.time
        XCTAssertEqual(source.clock.stats().input, 3)
        XCTAssertEqual(source.clock.stats().dropped, 1)
        XCTAssertEqual(source.queue.stats().replaced, 1)
        XCTAssertEqual(source.queue.stats().received, 1)
        XCTAssertNotNil(source.timing.receive(t, host: 10.30))
        XCTAssertNil(source.timing.snapshot(at: 10.31).callbackToOverlayDrawMS)
        source.timing.drawn(frame: t - 0.1, host: 10.315)
        source.timing.drawn(frame: t, host: 10.32)
        source.timing.drawn(frame: t, host: 10.33)
        let metrics = source.timing.snapshot(at: 10.34)
        XCTAssertEqual(metrics.omissions?.timestampGapsOver100MS, 1)
        XCTAssertEqual(metrics.callbackToAnalysisMS?.count, 2)
        XCTAssertEqual(try XCTUnwrap(metrics.callbackToAnalysisMS?.p50), 20, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(metrics.analysisToUIMS?.p50), 20, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(metrics.receiptToOverlayDrawMS?.p50), 20, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(metrics.callbackToOverlayDrawMS?.p50), 60, accuracy: 0.001)
        XCTAssertEqual(metrics.callbackToOverlayDrawMS?.count, 1)
        source.send(10.36)
        source.gate.invalidate()
        XCTAssertNil(source.queue.take(accepting: source.gate.canDisplay))
        XCTAssertEqual(source.queue.stats().stale, 1)
        source.queue.close()
        source.send(10.40)
        XCTAssertNil(source.queue.take())
        XCTAssertEqual(source.queue.stats().offered, 3)
    }

    func testHiddenWindowGetsFreshStartupDeadlineAndDensityChangesResetGeometry() {
        let size = CGSize(width: 800, height: 450)
        var watch = CaptureWatch(size: size, scale: 1, now: 0)
        func state(_ now: Double, visible: Bool = true, scale: CGFloat = 1, authorized: Bool = true) -> CaptureWatch.Action {
            watch.observe(size: size, scale: scale, visible: visible, authorized: authorized,
                          received: false, now: now)
        }
        XCTAssertEqual(state(1), .keep)
        XCTAssertEqual(state(2, visible: false), .hidden)
        XCTAssertEqual(state(102, visible: false), .hidden)
        XCTAssertEqual(state(103), .reconfigure)
        XCTAssertEqual(state(105, scale: 2), .reconfigure)
        XCTAssertEqual(state(116.99, scale: 2), .keep)
        XCTAssertEqual(state(117, scale: 2), .timeout)
        XCTAssertEqual(state(120, authorized: false), .lostPermission)
        XCTAssertEqual(watch.observe(size: nil, scale: 1, visible: false,
                                     authorized: true, received: true, now: 123), .closed)
        XCTAssertTrue(CaptureWatch.fresh(10, now: 11.499))
        XCTAssertFalse(CaptureWatch.fresh(10, now: 11.5))
        XCTAssertFalse(CaptureWatch.fresh(10, now: 9))
    }

    @MainActor
    func testOptionalFailuresPreserveOtherInputsAndPurgeRevokedChannels() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Fixture")
        session.appAudio = true
        session.micAudio = true
        session.transcribeApp = true
        let replay = RollingReplay(appAudio: true, microphone: true, clock: { 0 })
        session.rollingReplay = replay
        replay.appendAppAudio([0.5], at: 1)
        replay.appendMicrophone([0.2], at: 1)
        session.loseInput(.speech, detail: "Speech unavailable")
        XCTAssertTrue(session.appAudio)
        XCTAssertTrue(session.micAudio)
        XCTAssertFalse(session.transcribeApp)
        session.loseInput(.mic, detail: "Permission denied")
        XCTAssertFalse(session.liveEnded)
        XCTAssertFalse(session.micAudio)
        XCTAssertTrue(session.appAudio)
        XCTAssertTrue(session.message.contains("Permission denied"))
        XCTAssertEqual(replay.channels, [.muted, .app])
        replay.appendMicrophone([1], at: 58)
        XCTAssertNil(replay.audio(.mic, at: 1, count: 1))
        XCTAssertEqual(replay.audio(.app, at: 1, count: 1), [0.5])
        session.loseInput(.app, detail: "App audio unavailable")
        XCTAssertFalse(session.appAudio)
        XCTAssertEqual(replay.channels, [.muted])
        XCTAssertNil(replay.audio(.app, at: 1, count: 1))
        XCTAssertTrue(replay.isActive)
        session.stopLive(reason: "Screen access revoked")
        XCTAssertFalse(replay.isActive)
        XCTAssertNil(session.rollingReplay)
        XCTAssertTrue(session.message.contains("Screen access revoked"))
    }

    @MainActor
    func testStopDuringSetupRestartAndShutdownNeverReuseABuffer() async {
        let session = Session(readHistory: false)
        for i in 0..<8 {
            session.beginLiveReview(title: "Fixture")
            let buffer = RollingReplay(appAudio: true, microphone: false)
            session.rollingReplay = buffer
            session.choose(.replay)
            if i == 7 { session.shutdown() } else {
                session.stopLive()
                XCTAssertNil(session.sheet)
                XCTAssertTrue(session.liveEnded)
            }
            buffer.appendAppAudio([1], at: 0)
            XCTAssertNil(buffer.audio(.app, at: 0, count: 1))
            XCTAssertFalse(buffer.isActive)
            XCTAssertNil(session.rollingReplay)
        }
    }
}
