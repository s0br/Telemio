import XCTest
@testable import Telemio

final class CoachPolicyTests: XCTestCase {
    private func cue(_ end: Double, _ kind: SalesIntelligence.Kind, _ status: SalesIntelligence.Status = .open,
                     speaker: String = "Lee") -> SalesIntelligence.Cue {
        .init(id: "\(end)-\(kind)", line: .init(start: end - 1, end: end, speaker: speaker, text: "Fixture"),
              kind: kind, question: kind.question, reason: "Fixture", status: status, reply: nil)
    }

    func testTimeAndRoleBoundaries() {
        var policy = CoachPolicy()
        let issue = cue(2, .pricing)
        func pick(_ time: Double) -> SalesIntelligence.Cue? {
            policy.choose([issue, cue(3, .blocker, speaker: "sAM"), cue(4, .pricing, .resolved),
                           cue(5, .authority, .addressed)], at: time, frequency: .balanced,
                          sellers: ["Sam"], buyers: ["Lee"])
        }
        XCTAssertNil(pick(1.999))
        XCTAssertEqual(pick(2), issue)
        XCTAssertEqual(pick(10), issue)
        XCTAssertNil(pick(20.01))
        XCTAssertEqual(pick(2), issue)
        policy.dismiss(issue)
        XCTAssertNil(pick(4))
        XCTAssertNil(pick(1))
        XCTAssertEqual(pick(2), issue)
    }

    func testSnoozeUsesSourceClockAndNeverShowsOldEvidence() {
        var policy = CoachPolicy()
        policy.snooze(at: 4)
        let latest = cue(63, .pricing)
        XCTAssertNil(policy.choose([latest], at: 63.99, frequency: .balanced, sellers: [], buyers: []))
        XCTAssertEqual(policy.choose([latest], at: 64, frequency: .balanced, sellers: [], buyers: []), latest)
        policy.snooze(at: 64)
        policy.resume()
        XCTAssertFalse(policy.isSnoozed(at: 66))
    }

    func testPreemptionDismissAndRepetition() {
        var policy = CoachPolicy()
        let items = [cue(1, .clarification), cue(2, .pricing), cue(3, .pricing), cue(4, .pricing), cue(5, .blocker)]
        func pick(_ time: Double) -> SalesIntelligence.Cue? {
            policy.choose(items, at: time, frequency: .balanced, sellers: [], buyers: ["Lee"])
        }
        XCTAssertEqual(pick(1), items[0])
        XCTAssertEqual(pick(2), items[1])
        XCTAssertEqual(pick(3), items[1])
        policy.dismiss(items[1])
        XCTAssertNil(pick(4))
        XCTAssertEqual(pick(5), items[4])
    }

    func testAllIncludesUnassignedAndEssentialRetainsUrgentIssues() {
        for kind in SalesIntelligence.Kind.allCases {
            XCTAssertNotNil(CoachPolicy.rank(kind, frequency: .all, confirmedBuyer: false))
        }
        XCTAssertNil(CoachPolicy.rank(.value, frequency: .essential, confirmedBuyer: true))
        XCTAssertNotNil(CoachPolicy.rank(.pricing, frequency: .essential, confirmedBuyer: false))
        XCTAssertNotNil(CoachPolicy.rank(.value, frequency: .balanced, confirmedBuyer: false))
    }

    func testRecentTurnsUseCompletionOrderAndLimitWithoutDroppingShortOverlaps() {
        let lines = (1...100).map { TranscriptLine(start: Double($0), end: Double($0 + 1), speaker: "Li", text: "Turn") }
        let track = CaptionTrack([.init(start: 0, end: 200, speaker: "Long", text: "Still speaking")] + lines)
        let recent = track.recent(completed: track.completed(at: 97.5))
        XCTAssertEqual(recent.count, 80)
        XCTAssertEqual(recent.last, lines[95])
        XCTAssertTrue(recent.allSatisfy { $0.end <= 97.5 })
        XCTAssertEqual(track.recent(completed: 101, limit: 1).first?.speaker, "Long")
    }

    @MainActor
    func testFinalTurnTriggersRealSessionAndCorrectedRoleInvalidatesPrompt() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Fixture")
        let line = TranscriptLine(start: 1, end: 3, speaker: "Untrusted", text: "That is over our budget.")
        session.appendLiveTranscript([line])
        await session.guidance.wait()
        let prompt = try XCTUnwrap(session.guidance.current)
        XCTAssertEqual(prompt.kind, .pricing)
        XCTAssertEqual(prompt.line.speaker, "")
        session.guidance.rate(prompt, helpful: true)
        session.guidance.rate(prompt, helpful: false)
        let saved = try XCTUnwrap(session.guidance.merging(nil, lines: session.lines, edited: false))
        XCTAssertEqual(saved.count, 1)
        XCTAssertFalse(saved[0].helpful)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("budget"))
        session.lines = [.init(start: 1, end: 3, speaker: "Me", text: line.text)]
        await session.guidance.wait()
        XCTAssertNil(session.guidance.current)
        XCTAssertNil(session.guidance.merging(saved, lines: session.lines, edited: true))
        session.stopLive()
    }

    @MainActor
    func testSeekLatestWinsAndStopCannotResurrectPendingPrompt() async throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.beginLiveReview(title: "Live")
        s.lines = [.init(start: 1, end: 3, speaker: "Buyer", text: "That is over our budget.")]
        await s.guidance.wait()
        XCTAssertNil(s.guidance.current)
        let mailbox = LiveMailbox()
        mailbox.send(.init(frame: .init(time: 3, faces: []), events: [], suggestion: nil, costMS: 1), aspect: 1)
        s.receive(try XCTUnwrap(mailbox.take()))
        s.me = "Buyer"
        await s.guidance.wait()
        XCTAssertNil(s.guidance.current)
        s.me = "Me"
        await s.guidance.wait()
        XCTAssertNotNil(s.guidance.current)
        s.options.coachNow = false
        XCTAssertNil(s.guidance.current)
        s.options.coachNow = true
        s.stopLive()
        await s.guidance.wait()
        XCTAssertNil(s.guidance.current)
        s.beginLiveReview(title: "Another call")
        XCTAssertNil(s.guidance.current)
        s.stopLive()
    }

    @MainActor
    func testCaptionDeliveryLatencyAndBoundedProcessing() async throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.beginLiveReview(title: "Synthetic delivery")
        s.goalsEnabled = false
        var samples = [Double]()
        for n in 0..<100 {
            let start = Double(n) * 5
            s.appendLiveTranscript([.init(start: start, end: start + 2, speaker: "", text: "That is over our budget.")])
            await s.guidance.wait()
            XCTAssertEqual(s.guidance.current?.kind, .pricing)
            samples.append(try XCTUnwrap(s.guidance.lastProcessingMS))
        }
        samples.sort()
        print(String(format: "Coach compute and delivery · 100 synthetic finals · p50 %.2f ms · p95 %.2f ms", samples[49], samples[94]))
        s.stopLive()
    }
}
