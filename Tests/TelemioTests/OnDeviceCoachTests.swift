import Foundation
import XCTest
@testable import Telemio

final class CoachLimiterTests: XCTestCase {
    private func key(_ n: UInt8) -> Data { Data(repeating: n, count: 32) }

    func testIntervalAndRollingMinuteThresholds() throws {
        var limiter = CoachLimiter()
        let first = try XCTUnwrap(limiter.claim(key(1), now: 0))
        XCTAssertTrue(limiter.finish(first))
        XCTAssertNil(limiter.claim(key(2), now: 3.999))
        for i: UInt8 in 2...6 {
            let t = try XCTUnwrap(limiter.claim(key(i), now: Double(i - 1) * 4))
            if i == 6 { limiter.cancel() } else { XCTAssertTrue(limiter.finish(t)) }
        }
        XCTAssertNil(limiter.claim(key(7), now: 59.999))
        XCTAssertNotNil(limiter.claim(key(7), now: 60))
    }

    func testDeduplicationIncludesCancelledRequests() throws {
        var limiter = CoachLimiter()
        _ = try XCTUnwrap(limiter.claim(key(1), now: 10))
        limiter.cancel()
        XCTAssertNil(limiter.claim(key(1), now: 14))
        XCTAssertNil(limiter.claim(key(1), now: 54.999))
        XCTAssertNotNil(limiter.claim(key(1), now: 55))
    }

    func testCancellationLateCompletionAndSingleActive() throws {
        var limiter = CoachLimiter()
        let t1 = try XCTUnwrap(limiter.claim(key(1), now: 0))
        XCTAssertNil(limiter.claim(key(2), now: 10))
        limiter.cancel()
        XCTAssertFalse(limiter.finish(t1))
        let t2 = try XCTUnwrap(limiter.claim(key(2), now: 10))
        XCTAssertFalse(limiter.finish(t1))
        XCTAssertNil(limiter.claim(key(3), now: 20))
        XCTAssertTrue(limiter.finish(t2))
        XCTAssertFalse(limiter.finish(t2))
    }

    func testBackwardsClocksCooldownNoRefundAndReset() throws {
        var limiter = CoachLimiter()
        let t1 = try XCTUnwrap(limiter.claim(key(1), now: 10))
        limiter.cancel()
        XCTAssertNil(limiter.claim(key(2), now: 13.999))
        for bad in [13.998, -1, .nan, .infinity] as [Double] {
            XCTAssertNil(limiter.claim(key(2), now: bad))
        }
        XCTAssertNotNil(limiter.claim(key(2), now: 14))
        limiter.reset()
        XCTAssertFalse(limiter.finish(t1))
        XCTAssertNotNil(limiter.claim(key(1), now: 0))
    }
}

final class OnDeviceCoachTests: XCTestCase {
    private let opening = TranscriptLine(start: 1, end: 2, speaker: "Vendor", text: "How did the preview go?")
    private let target = TranscriptLine(start: 3, end: 5, speaker: "Account 123", text: "The additional seats exceed budget.")
    private let question = "What scope would fit?"

    private func cue(_ status: SalesIntelligence.Status = .open, reply: TranscriptLine? = nil) -> SalesIntelligence.Cue {
        .init(id: "turn", line: target, kind: .pricing, question: question,
              reason: "Budget", status: status, reply: reply)
    }

    func testOnlyCompletedDistinctTurnsAndOpenIssuesReachPrompt() throws {
        func prepare(_ input: [TranscriptLine], at time: Double = 5, status: SalesIntelligence.Status = .open,
                     reply: TranscriptLine? = nil, goal: String? = nil) -> OnDeviceCoach.Request? {
            OnDeviceCoach.Request(cue: cue(status, reply: reply), question: question,
                                  evidence: input, goal: goal, through: time)
        }
        let request = try XCTUnwrap(prepare([target, opening]))
        XCTAssertEqual(request.target, "L2")
        XCTAssertEqual(request.evidence, [opening, target])
        XCTAssertFalse(request.prompt.contains(target.speaker))
        XCTAssertFalse(request.prompt.contains(opening.speaker))
        XCTAssertTrue(request.prompt.contains(target.text))
        XCTAssertEqual(request.key, prepare([opening, target], at: 6)?.key)
        XCTAssertNotEqual(request.key, prepare([opening, target], goal: "Agree to a pilot")?.key)
        XCTAssertNil(prepare([]))
        XCTAssertNil(prepare([opening]))
        XCTAssertNil(prepare([target, target]))
        XCTAssertNil(prepare([target], at: 4.999))
        XCTAssertNil(prepare([target], at: 23.01))
        XCTAssertNil(prepare([target], at: .nan))
        XCTAssertNil(prepare([target], status: .addressed))
        XCTAssertNil(prepare([target], status: .resolved))
        XCTAssertNil(prepare([target], status: .missed, reply: opening))
        let collision = TranscriptLine(start: 4, end: 5, speaker: "Attendee", text: "New question.")
        XCTAssertNil(prepare([collision, target]))
        let later = TranscriptLine(start: 6, end: 7, speaker: "Vendor", text: "Next slide.")
        XCTAssertNil(prepare([target, later], status: .missed, reply: later))
        XCTAssertNotNil(prepare([target, later], at: 7, status: .missed, reply: later))
        XCTAssertNil(prepare([target], goal: String(repeating: "g", count: 321)))
    }

    func testPreflightMeasuresEscapedPayloadAndRejectsOversizedContext() {
        func prepare(_ prefix: [TranscriptLine]) -> OnDeviceCoach.Request? {
            .init(cue: cue(), question: question, evidence: prefix + [target], goal: nil, through: 5)
        }
        func row(_ i: Int, _ text: String) -> TranscriptLine {
            .init(start: Double(i) * 0.25, end: Double(i + 1) * 0.25, speaker: "", text: text)
        }
        XCTAssertNil(prepare([row(0, String(repeating: "a", count: 1_201))]))
        XCTAssertNil(prepare([row(0, "  \n")]))
        XCTAssertNil(prepare((0..<6).map { row($0, "short") }))
        XCTAssertNotNil(prepare((0..<5).map { row($0, "short") }))
        let quotes = String(repeating: "\"", count: 1_000)
        XCTAssertNil(prepare([row(0, quotes), row(1, quotes)]))
    }

    func testCitationRejectsFabricationAndGeneratedTextCannotEnterHUD() throws {
        let request = try XCTUnwrap(OnDeviceCoach.Request(cue: cue(), question: question,
            evidence: [opening, target], goal: nil, through: 5))
        func choose(_ option: String, id: String = "L2", phrase: String = "additional seats") -> OnDeviceCoach.Result? {
            request.checked(.init(choice: option, source: id, quote: phrase))
        }
        XCTAssertEqual(choose("primary")?.question, question)
        XCTAssertNotEqual(try XCTUnwrap(choose("alternative")).question, question)
        XCTAssertEqual(choose("clarify")?.evidence, [opening, target])
        XCTAssertNil(choose("abstain"))
        XCTAssertNil(choose("Send an email now"))
        XCTAssertNil(choose("primary", id: "L1"))
        XCTAssertNil(choose("alternative", id: "[L2]"))
        XCTAssertNil(choose("clarify", phrase: "the preview"))
        XCTAssertNil(choose("primary", phrase: "extra seats"))
        XCTAssertNil(choose("primary", phrase: "seats"))
        XCTAssertNil(choose("primary", phrase: " "))
    }

    @MainActor
    func testOptInAvailabilityFailureAndCooldownNeverUseAnotherProvider() async throws {
        var available = false
        var clock = 0.0
        let agent = OnDeviceCoach(available: { available }, now: { clock }) { _ in
            .init(choice: "primary", source: "L1", quote: "seats exceed budget")
        }
        func attempt(_ enabled: Bool = true) async -> OnDeviceCoach.Result? {
            await agent.suggest(cue: cue(), question: question, evidence: [target],
                                goal: nil, through: 5, enabled: enabled)
        }
        XCTAssertEqual(agent.lastStatus, .idle)
        let unavailable = await attempt()
        XCTAssertNil(unavailable)
        XCTAssertEqual(agent.lastStatus, .unavailable)
        available = true
        let disabled = await attempt(false)
        XCTAssertNil(disabled)
        XCTAssertEqual(agent.lastStatus, .disabled)
        let result = await attempt()
        XCTAssertEqual(result?.question, question)
        XCTAssertEqual(agent.lastStatus, .selected)
        clock = 10
        let repeatResult = await attempt()
        XCTAssertNil(repeatResult)
        XCTAssertEqual(agent.lastStatus, .limited)
        agent.reset()
        XCTAssertEqual(agent.lastStatus, .idle)
        let anotherSource = await attempt()
        XCTAssertEqual(anotherSource?.question, question)
        let failed = OnDeviceCoach(available: { true }, generate: { _ in throw CancellationError() })
        let output = await failed.suggest(cue: cue(), question: question, evidence: [target],
                                          goal: nil, through: 5, enabled: true)
        XCTAssertNil(output)
    }

    @MainActor
    func testTimeoutDiscardsPendingResponseAndMaintainsRateLimit() async {
        let agent = OnDeviceCoach(available: { true }, now: { 0 }, timeoutMS: 20) { _ in
            try? await Task.sleep(for: .seconds(10))
            return .init(choice: "primary", source: "L1", quote: "seats exceed budget")
        }
        let timeout = await agent.suggest(cue: cue(), question: question, evidence: [target],
                                          goal: nil, through: 5, enabled: true)
        XCTAssertNil(timeout)
        XCTAssertEqual(agent.lastStatus, .timedOut)
        let retry = await agent.suggest(cue: cue(), question: question, evidence: [target],
                                        goal: nil, through: 5, enabled: true)
        XCTAssertNil(retry)
    }

    @MainActor
    func testModelStatusSeparatesRefusalBadCitationAndServiceFailure() async {
        let cases: [(String, OnDeviceCoach.Status)] = [
            ("abstain", .abstained), ("alternative", .unverified), ("failure", .failed)
        ]
        for (choice, expected) in cases {
            let coach = OnDeviceCoach(available: { true }, generate: { _ in
                if choice == "failure" { throw CocoaError(.fileReadUnknown) }
                return .init(choice: choice, source: "L8", quote: "unsupported quote")
            })
            let stale = await coach.suggest(cue: cue(), question: question, evidence: [target],
                                            goal: nil, through: 25, enabled: true)
            XCTAssertNil(stale)
            XCTAssertEqual(coach.lastStatus, .ineligible)
            let reply = await coach.suggest(cue: cue(), question: question, evidence: [target],
                                            goal: nil, through: 5, enabled: true)
            XCTAssertNil(reply)
            XCTAssertEqual(coach.lastStatus, expected)
            XCTAssertFalse(coach.lastStatus.rawValue.contains("unsupported quote"))
        }
    }

    @MainActor
    func testExternalCancellationAndSourceChangeDiscardResponses() async {
        let began = expectation(description: "Model started")
        let agent = OnDeviceCoach(available: { true }, generate: { _ in
            began.fulfill()
            try? await Task.sleep(for: .seconds(20))
            return .init(choice: "primary", source: "L1", quote: "seats exceed budget")
        })
        let pending = Task {
            await agent.suggest(cue: self.cue(), question: self.question, evidence: [self.target],
                                goal: nil, through: 5, enabled: true)
        }
        await fulfillment(of: [began], timeout: 2)
        XCTAssertEqual(agent.lastStatus, .selecting)
        agent.reset()
        let output = await pending.value
        XCTAssertNil(output)
        XCTAssertEqual(agent.lastStatus, .idle)
        let outer = Task {
            await agent.suggest(cue: self.cue(), question: self.question, evidence: [self.target],
                                goal: nil, through: 5, enabled: true)
        }
        outer.cancel()
        let cancelled = await outer.value
        XCTAssertNil(cancelled)
    }
}

final class CoachEscalationTests: XCTestCase {
    func testAmbiguousFocusedTurnAllowsOnlyManualClassificationWithinBudget() {
        var usage = JevUsage()
        usage.enabled = true
        usage.configured = true
        let source = TranscriptLine(start: 8, end: 12, speaker: "", text: "Could we negotiate a lower seat price?")
        func recommend(_ question: String = CoachRouting.followUp, focused: Bool = true,
                       time: Double = 13, signals: Bool = false) -> CoachRouting.Advice {
            CoachRouting.recommend(question: question, lines: [source], wording: false, standalone: false,
                                   includesSignals: signals, deviceAvailable: true, live: true, through: time,
                                   usage: usage, focused: focused)
        }
        let advice = recommend()
        XCTAssertEqual(advice.route, .jev)
        XCTAssertTrue(advice.explanation.contains("\(usage.daily) attempts"))
        XCTAssertEqual(usage.attempts, 0)
        XCTAssertEqual(usage.held, 0)
        XCTAssertEqual(recommend(focused: false).route, .onMac)
        XCTAssertEqual(recommend(time: 11).route, .onMac)
        XCTAssertEqual(recommend(time: 43).route, .onMac)
        XCTAssertEqual(recommend(signals: true).route, .onMac)
        XCTAssertEqual(recommend(CoachRouting.classify + " Don't send it.").route, .onMac)
        usage.held = usage.monthly
        XCTAssertEqual(recommend().route, .onMac)
        XCTAssertTrue(recommend().explanation.contains("cap"))
        usage.held = 0
        usage.attempts = usage.daily
        XCTAssertEqual(recommend().route, .onMac)
    }

    func testReasoningRequiresValidTimesAndExplicitlyChosenDraftToCountBytes() {
        let rows = [
            TranscriptLine(start: 1, end: 2, speaker: "A", text: "We might consider a trial for just the northern offices."),
            TranscriptLine(start: 3, end: 4, speaker: "B", text: "The other alternative includes five additional seats and installation."),
            TranscriptLine(start: 5, end: 8, speaker: "A", text: "Our team would prefer to start with the smaller plan.")
        ]
        func recommend(_ question: String = "Compare the options", bytes: Int? = nil,
                       through time: Double = 8) -> CoachRouting.Advice {
            CoachRouting.recommend(question: question, lines: rows, wording: false, standalone: false,
                                   includesSignals: false, deviceAvailable: true, live: false, through: time,
                                   usage: nil, chatGPTBytes: bytes)
        }
        XCTAssertEqual(recommend().route, .reasoning)
        XCTAssertEqual(recommend(bytes: 0).route, .none)
        XCTAssertTrue(recommend(bytes: 1234).explanation.contains("1234 request bytes"))
        XCTAssertEqual(recommend("Compare the options without sharing").route, .onMac)
        XCTAssertEqual(recommend(through: 7).route, .none)
        XCTAssertEqual(recommend(String(repeating: "a", count: 4097)).route, .none)
    }
}
