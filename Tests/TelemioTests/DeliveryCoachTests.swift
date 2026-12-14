import XCTest
import SwiftUI
@testable import Telemio

@MainActor
final class DeliveryCoachTests: XCTestCase {
    private func live(mic: Bool = true, app: Bool = true) -> Session {
        let s = Session(readHistory: false)
        s.micAudio = mic
        s.appAudio = app
        s.beginLiveReview(title: "Generated turns")
        return s
    }

    private func advance(_ s: Session, _ now: Double) async throws {
        let mailbox = LiveMailbox()
        mailbox.send(.init(frame: .init(time: now, faces: []), events: [], suggestion: nil, costMS: 1), aspect: 1)
        s.receive(try XCTUnwrap(mailbox.take()))
        await s.guidance.wait()
    }

    private func streams(_ s: Session, count: Int = 100, mic: [Range<Int>] = [0..<100],
                         meeting: [Range<Int>] = [40..<50, 88..<100]) {
        func points(_ source: VoicePoint.Source, _ intervals: [Range<Int>], _ hz: Double) -> [VoicePoint] {
            (0..<count).map { i in
                let active = intervals.contains { $0.contains(i) }
                return VoicePoint(time: Double(i + 1) / 10, pitchHz: active ? hz + Double(i % 11) : nil,
                    levelDB: active ? -24 + Double(i % 5) : nil, flags: active ? [] : .digitalSilence, source: source)
            }
        }
        s.microphone.append(points(.microphone, mic, 130), live: true)
        s.voice.append(points(.application, meeting, 190), live: true)
    }

    private var pricing: [TranscriptLine] {
        [.init(start: 0, end: 1, speaker: "Buyer", text: "How much does the trial cost?"),
         .init(start: 4, end: 5, speaker: "Me", text: "Let’s move on to the demo."),
         .init(start: 9, end: 10, speaker: "Buyer", text: "What’s the price per seat?")]
    }

    func testOverlapWinsThenYieldsToReplyAndReturnsToQuestion() async throws {
        let s = live()
        defer { s.shutdown() }
        s.lines = pricing
        streams(s, count: 130, meeting: [40..<50, 88..<115])
        try await advance(s, 10)
        guard case .delivery(let cue) = s.guidance.prompt(s) else { return XCTFail("Expected turn cue") }
        XCTAssertEqual(cue.kind, .overlap)
        XCTAssertEqual(s.guidance.delivery.timing.overlaps.count, 2)
        XCTAssertNotNil(s.guidance.current)
        XCTAssertFalse(cue.title.contains("Buyer"))
        try await advance(s, 11)
        XCTAssertNil(s.guidance.prompt(s))
        try await advance(s, 12.5)
        guard case .nudge(let item) = s.guidance.prompt(s) else { return XCTFail("Expected anchored question") }
        XCTAssertEqual(item.kind, .recurring)
        XCTAssertFalse(item.reason.contains("same buyer"))
        XCTAssertEqual(item.line, pricing.last)
        s.guidance.dismissPrompt(.nudge(item), in: s)
        XCTAssertNil(s.guidance.prompt(s))
    }

    func testConsentInputLossAndStaleCoverageClearPrompt() async throws {
        for disabled in ["mic", "app", "delivery", "audio", "coach", "stale", "essential", "lostMic", "lostApp"] {
            let s = live(mic: disabled != "mic", app: disabled != "app")
            defer { s.shutdown() }
            if disabled == "essential" { s.options.coachFrequency = .essential }
            streams(s)
            try await advance(s, 10)
            if disabled != "mic", disabled != "app" { XCTAssertNotNil(s.guidance.prompt(s), disabled) }
            switch disabled {
            case "delivery": s.options.deliveryCoaching = false
            case "audio": s.options.audioContext = false
            case "coach": s.options.coachNow = false
            case "lostMic": s.loseInput(.mic, detail: "Ended")
            case "lostApp": s.loseInput(.app, detail: "Ended")
            case "stale": try await advance(s, 11)
            case "essential": s.stopLive()
            default: break
            }
            XCTAssertNil(s.guidance.prompt(s), disabled)
            XCTAssertNil(s.guidance.delivery.cue, disabled)
        }
    }

    func testTimingControlsAreSessionLocal() async throws {
        let s = live()
        defer { s.shutdown() }
        streams(s, count: 120, mic: [0..<120], meeting: [40..<50, 88..<112])
        try await advance(s, 10)
        let first = try XCTUnwrap(s.guidance.prompt(s))
        s.guidance.dismissPrompt(first, in: s)
        try await advance(s, 10.5)
        XCTAssertNil(s.guidance.prompt(s))
        s.stopLive()
        s.beginLiveReview(title: "New input")
        streams(s)
        try await advance(s, 10)
        let next = try XCTUnwrap(s.guidance.prompt(s))
        s.guidance.dismissPrompt(next, in: s, snooze: true)
        s.lines = pricing
        await s.guidance.wait()
        XCTAssertTrue(s.guidance.isSnoozed(69.99))
        XCTAssertNil(s.guidance.prompt(s))
        s.guidance.resume(s)
        await s.guidance.wait()
        XCTAssertFalse(s.guidance.isSnoozed(10))
        XCTAssertNotNil(s.guidance.prompt(s))
    }

    func testMicOnlyRhythmAndConservativeFrequency() async throws {
        let s = live(app: false)
        defer { s.shutdown() }
        for i in 0..<250 {
            let pitch = i.isMultiple(of: 2) ? 140.0 : 180.0
            s.microphone.append([.init(time: Double(i + 1) / 10, pitchHz: pitch,
                levelDB: i.isMultiple(of: i < 150 ? 5 : 3) ? -30 : -18, source: .microphone)], live: true)
        }
        try await advance(s, 25)
        guard case .delivery(let cue) = s.guidance.prompt(s) else { return XCTFail("No rhythm cue") }
        XCTAssertEqual(cue.kind, .pace)
        XCTAssertFalse(s.guidance.delivery.timing.ready)
        s.options.coachFrequency = .essential
        await s.guidance.wait()
        XCTAssertNil(s.guidance.prompt(s))
    }

    func testLongMicTurnAndBriefRestartUseBothChannels() async throws {
        let s = live()
        defer { s.shutdown() }
        streams(s, count: 550, mic: [0..<50, 59..<550], meeting: [])
        try await advance(s, 6.6)
        XCTAssertEqual(s.guidance.delivery.cue?.kind, .wait)
        try await advance(s, 55)
        XCTAssertEqual(s.guidance.delivery.cue?.kind, .invite)
    }

    func testCorrectedRoleAndTimeInvalidateQuestion() async throws {
        let s = live(mic: false, app: false)
        defer { s.shutdown() }
        s.lines = pricing
        try await advance(s, 5)
        guard case .nudge(let item) = s.guidance.prompt(s) else { return XCTFail("Missing pivot") }
        XCTAssertEqual(item.kind, .unanswered)
        XCTAssertEqual(item.line, pricing.first)
        s.buyers = []
        await s.guidance.wait()
        if case .nudge = s.guidance.prompt(s) { XCTFail("Stale buyer assignment") }
        s.buyers = ["Buyer"]
        try await advance(s, 10)
        guard case .nudge = s.guidance.prompt(s) else { return XCTFail("Missing recurring prompt") }
        try await advance(s, 29)
        XCTAssertNil(s.guidance.prompt(s))
    }

    func testNativePreviewWithGeneratedTracksAndLiveOverlap() async throws {
        let s = live()
        defer { s.shutdown() }
        streams(s, count: 150, mic: [0..<150], meeting: [65..<77, 137..<150])
        let faces = (1...3).map { id in
            FaceSample(id: id, box: CGRect(x: 0.09 + CGFloat(id - 1) * 0.33, y: 0.25, width: 0.16, height: 0.48),
                       points: [.zero], quality: 0.91, brow: nil, eye: nil, mouth: nil)
        }
        let frame = AnalysisFrame(time: 15, faces: faces, sourceEpoch: 4)
        let packet = Analyzer.Packet(frame: frame, events: [], suggestion: nil, costMS: 1)
        s.receive(.init(packet: packet, aspect: 16/9, preview: .hold, events: []))
        s.annotateReaction(.interested, topic: "pilot", track: 1)
        s.annotateReaction(.concerned, topic: "rollout", track: 2)
        await s.reactionFeed.settle(s)
        await s.guidance.wait()
        let cues = s.reactionFeed.visible(s, frame: frame)
        XCTAssertEqual(cues[1].flatMap(ParticipantBadge.init)?.title, "Interested in pilot")
        XCTAssertEqual(cues[2].flatMap(ParticipantBadge.init)?.title, "Rollout concern")
        XCTAssertNil(cues[3])
        guard case .delivery(let cue) = s.guidance.prompt(s) else { return XCTFail("Expected delivery") }
        s.inspectTrack(1)
        let view = VStack(spacing: 10) {
            ParticipantOverlay(s: s, frame: frame).frame(height: 270)
            DeliveryStrip(title: cue.title, reason: cue.reason, mic: s.microphone.points, meeting: s.voice.points,
                          overlaps: s.guidance.delivery.timing.overlaps, now: s.time,
                          replay: {}, dismiss: {}, snooze: {})
        }.frame(width: 1000).padding(14).background(Color.black).preferredColorScheme(.dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 1028)
        XCTAssertEqual(image.height, 400)
        // Only the generated measurements, empty boxes and scripted notes above.
        if let output = ProcessInfo.processInfo.environment["TELEMIO_DELIVERY_PREVIEW"] {
            let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: output))
        }
    }

    func testCheckInKeepsNamesOffFloatingBanner() {
        let item = ConversationNudge(kind: .checkIn, line: pricing[0], title: "Invite Sam",
            reason: "Sam spoke earlier.", question: "Sam, what would you add?")
        let copy = CoachOverlayBanner(prompt: .nudge(item)).copy
        XCTAssertFalse(copy.0.contains("Sam") || copy.1.contains("Sam"))
        XCTAssertFalse(copy.1.contains(item.line.text))
    }

    func testDeliveryPreferenceMigratesAndRoundTrips() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        var options = try decoder.decode(ReviewOptions.self, from: encoder.encode(ReviewOptions()))
        XCTAssertTrue(options.deliveryCoaching)
        XCTAssertFalse(options.coachOnCall)
        options.deliveryCoaching = false
        XCTAssertFalse(try decoder.decode(ReviewOptions.self, from: encoder.encode(options)).deliveryCoaching)
    }
}
