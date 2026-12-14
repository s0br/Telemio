import XCTest
@testable import Telemio

final class DialogueCoachTests: XCTestCase {
    private typealias Cue = SalesIntelligence.Cue
    private typealias Advice = DialogueCoach.Advice

    private func turn(_ start: Double, _ text: String, speaker: String = "Pat") -> TranscriptLine {
        .init(start: start, end: start + 1, speaker: speaker, text: text)
    }

    private var exchange: [TranscriptLine] {
        [
            turn(0, "Our target is to increase the conversion rate."),
            turn(3, "This package is over our budget."),
            turn(6, "We can adjust the price for a shorter rollout.", speaker: "Ari"),
            turn(9, "The fee is too high."),
            turn(12, "Even the limited package is too expensive.")
        ]
    }

    private func analyze(_ lines: [TranscriptLine]) -> [Cue] {
        SalesIntelligence.analyze(lines, sellers: ["Ari"], buyers: ["Pat", "Drew"], through: 900)
    }

    private func advice(_ cue: Cue, lines: [TranscriptLine], goal: String? = GoalRule.pilot.rawValue,
                        history: [Review] = [], through time: Double? = nil, buyers: Set<String> = ["Pat", "Drew"],
                        sellers: Set<String> = ["Ari"]) -> Advice {
        DialogueCoach.advise(cue: cue, cues: analyze(lines), lines: lines, sellers: sellers, buyers: buyers,
                             goal: goal, history: history, through: time ?? cue.line.end)
    }

    func testPilotAdaptsToEarlierMeasureAndRecurringPricingAfterReply() throws {
        let lines = exchange
        let cues = analyze(lines)
        XCTAssertEqual(cues.map(\.kind), [.value, .pricing, .pricing, .pricing])
        XCTAssertEqual(cues[1].status, .addressed)
        let cue = try XCTUnwrap(cues.last)
        let pick = advice(cue, lines: lines.reversed())
        XCTAssertTrue(pick.question.lowercased().contains("pilot"))
        XCTAssertTrue(pick.reason.contains("3"))
        XCTAssertTrue(pick.reason.lowercased().contains("repl"))
        XCTAssertEqual(pick.evidence, lines)
        XCTAssertFalse(pick.reason.lowercased().contains("failed"))
        XCTAssertFalse(pick.reason.contains(lines[0].text))
        XCTAssertFalse(pick.question.contains("Pat"))
    }

    func testTopicResetOnExplicitResolution() throws {
        let lines = [
            turn(0, "The fee is too high."),
            turn(3, "The renewal price fits our budget."),
            turn(6, "This service is too expensive.")
        ]
        let cues = analyze(lines)
        XCTAssertEqual(cues.first?.status, .resolved)
        let latest = try XCTUnwrap(cues.last)
        XCTAssertEqual(advice(latest, lines: lines).evidence, [latest.line])
        let first = try XCTUnwrap(cues.first)
        XCTAssertTrue(advice(first, lines: lines, through: 5).evidence.isEmpty)
    }

    func testOverlapsUnassignedInterruptionsAndOtherBuyersBreakTheChain() throws {
        let price = turn(0, "We cannot afford it.")
        let again = turn(9, "That renewal is too expensive.")
        let priceCue = try XCTUnwrap(analyze([again]).first)
        for bridge in [
            [turn(3, "Can I ask something?", speaker: "Drew")],
            [turn(3, "Can I ask something?", speaker: "")],
            [turn(3, "We can lower the price.", speaker: "Ari"), turn(3.5, "Which project?")],
            [turn(3, "Can I ask something?", speaker: "Observer")]
        ] {
            let lines = [price] + bridge + [again]
            XCTAssertEqual(advice(priceCue, lines: lines).evidence, [again])
        }
        let stale = turn(400, "This is too expensive.")
        let laterCue = try XCTUnwrap(analyze([stale]).first)
        XCTAssertEqual(advice(laterCue, lines: [price, stale]).evidence, [stale])
    }

    func testDifferentBlockersDoNotCountAsRepeatedConcern() throws {
        let a = turn(2, "Security is a blocker.")
        let b = turn(7, "Legal is a blocker.")
        let cue = try XCTUnwrap(analyze([a, b]).last)
        XCTAssertEqual(advice(cue, lines: [a, b]).evidence, [b])
    }

    func testRejectsStaleMissingDuplicateChangedOrFutureEvidence() throws {
        let first = turn(2, "This is too expensive.")
        let cue = try XCTUnwrap(analyze([first]).first)
        for time in [Double.nan, .infinity, -1, 2.8, 33] {
            let pick = advice(cue, lines: [first], through: time)
            XCTAssertTrue(pick.question.isEmpty)
            XCTAssertTrue(pick.evidence.isEmpty)
        }
        for input: [TranscriptLine] in [[], [first, first], [turn(2, "This is fine.")], [first, turn(2.1, "Another turn")]] {
            XCTAssertTrue(advice(cue, lines: input).evidence.isEmpty)
        }
        XCTAssertTrue(advice(cue, lines: [first], sellers: ["Pat"]).evidence.isEmpty)
        XCTAssertTrue(advice(cue, lines: [first], buyers: [], sellers: [" PAT "]).evidence.isEmpty)
    }

    func testNoLookingAheadEvenWithFullRecordingInputs() throws {
        let lines = exchange
        let early = Array(lines.prefix(2))
        let rawCue = try XCTUnwrap(analyze(early).last)
        let later = try XCTUnwrap(analyze(lines).first(where: { $0.line == rawCue.line }))
        XCTAssertEqual(later.status, .addressed)
        XCTAssertEqual(advice(later, lines: lines, through: 4), advice(rawCue, lines: early, through: 4))
        XCTAssertTrue(advice(later, lines: lines, through: 7).question.isEmpty)
    }

    func testSnoozedBuyerRequestDoesNotPushForAPilot() throws {
        let line = turn(2, "Let's wait until the next fiscal year.")
        let cue = try XCTUnwrap(analyze([line]).first)
        XCTAssertEqual(cue.kind, .deferral)
        let pick = advice(cue, lines: [line])
        XCTAssertFalse(pick.question.lowercased().contains("pilot"))
        XCTAssertEqual(pick.evidence, [line])
    }

    func testUnassignedTurnsStayLocalToOneCaptionEvenIfMisconfiguredAsBuyer() throws {
        for speaker in ["", "Unassigned", "Observer", "unknown speaker", "Speaker", "Unidentified"] {
            let lines = [
                turn(0, "The price is high.", speaker: speaker),
                turn(2, "This is over our budget.", speaker: speaker)
            ]
            let cue = try XCTUnwrap(analyze(lines).last)
            let pick = advice(cue, lines: lines, buyers: [speaker])
            XCTAssertFalse(pick.question.isEmpty)
            XCTAssertEqual(pick.evidence, [lines[1]])
            XCTAssertFalse(pick.reason.lowercased().contains("buyer"))
        }
    }

    func testFourGoalPresetsProduceDifferentFollowUpsAndNilKeepsDefault() throws {
        let line = turn(2, "This subscription is too expensive.")
        let cue = try XCTUnwrap(analyze([line]).first)
        let questions = GoalRule.allCases.map { advice(cue, lines: [line], goal: $0.rawValue).question }
        XCTAssertEqual(Set(questions).count, 4)
        XCTAssertTrue(questions.allSatisfy { $0.hasSuffix("?") && $0.count <= 130 })
        XCTAssertEqual(advice(cue, lines: [line], goal: nil).question, cue.question)
        XCTAssertEqual(advice(cue, lines: [line], goal: "Avoid a pilot and avoid a deadline").question, cue.question)
    }

    private func rated(_ id: String, _ votes: [Bool], kind: SalesIntelligence.Kind = .pricing) -> Review {
        var review = Review(sourceID: "file:v2:" + SourceIdentity.digest(id), title: "Fixture",
                            updatedAt: Date(timeIntervalSince1970: 42))
        review.coachingFeedback = votes.enumerated().map { index, helpful in
            let line = turn(1 + Double(index), "Private note")
            return CoachFeedback(kind: kind, time: line.end, helpful: helpful, anchor: SalesAnchor(line))
        }
        return review
    }

    func testFeedbackNeedsIndependentMeetingsAndStrongNegativeConsensus() throws {
        let line = turn(0, "The fee is too high.")
        let cue = try XCTUnwrap(analyze([line]).first)
        let baseline = advice(cue, lines: [line])
        let a = rated("a", [false, false, false])
        let b = rated("b", [false])
        let c = rated("c", [false])
        for samples in [[a, a, a, b], [a, b, rated("c", [true, false])],
                        [a, b, c, rated("c", [true])], [a, b, rated("c", [false], kind: .authority)]] {
            XCTAssertEqual(advice(cue, lines: [line], history: samples), baseline)
        }
        let samples = [a, b, c]
        let adapted = advice(cue, lines: [line], history: samples)
        XCTAssertNotEqual(adapted.question, baseline.question)
        XCTAssertTrue(adapted.question.lowercased().contains("pilot"))
        XCTAssertTrue(adapted.reason.lowercased().contains("rating"))
        XCTAssertFalse(adapted.reason.contains("Private note"))
        XCTAssertEqual(adapted.evidence, baseline.evidence)
        XCTAssertEqual(adapted, DialogueCoach.advise(cue: cue, cues: [cue], lines: [line], sellers: ["Ari"],
            buyers: ["Pat"], goal: GoalRule.pilot.rawValue,
            preferences: DialogueCoach.preferences(history: samples), through: line.end))
    }
}

extension DialogueCoachTests {
    func testPricingAfterRelatedReplyVersusChangeOfTopic() throws {
        let initial = turn(1, "The price is too high.")
        let price = turn(6, "The quote is too expensive.")
        let seller = turn(3, "The price includes support.", speaker: "Ari")
        let pivot = turn(3, "Let's switch topics.", speaker: "Ari")
        let first = advice(try XCTUnwrap(analyze([initial]).first), lines: [initial])
        let resumed = [initial, seller, price]
        let afterReply = advice(try XCTUnwrap(analyze(resumed).last), lines: resumed)
        let interrupted = [initial, pivot, price]
        let afterPivot = advice(try XCTUnwrap(analyze(interrupted).last), lines: interrupted)
        XCTAssertEqual(afterReply.evidence, resumed)
        XCTAssertEqual(afterPivot.evidence, interrupted)
        XCTAssertTrue(afterPivot.reason.contains("another topic"))
        XCTAssertNotEqual(afterReply.question, afterPivot.question)
        XCTAssertNotEqual(first.question, afterReply.question)
        XCTAssertNotEqual(first.question, afterPivot.question)
        let early = Array(interrupted.prefix(2))
        let missed = try XCTUnwrap(analyze(early).first)
        let pick = advice(missed, lines: early, through: 4)
        XCTAssertEqual(pick.evidence, early)
        XCTAssertTrue(pick.reason.contains("change of topic"))
    }

    func testEvidenceBoundAndNoDisclosureOfPrivateHistory() throws {
        let lines = exchange + [turn(14, "The quote is still too expensive."),
                                turn(16, "Let's switch topics.", speaker: "Ari")]
        let cue = try XCTUnwrap(analyze(lines).last)
        let pick = advice(cue, lines: lines, through: 17)
        XCTAssertLessThanOrEqual(pick.evidence.count, 6)
        XCTAssertTrue(pick.evidence.contains(cue.line))
        XCTAssertTrue(zip(pick.evidence, pick.evidence.dropFirst()).allSatisfy { $0.end <= $1.start })
        XCTAssertFalse(pick.reason.contains("4 turns"))
        XCTAssertFalse(pick.reason.contains("seller reply"))
    }

    func testTentativeOutcomeDoesNotCrossAnotherBuyerOrUnknownRole() throws {
        let previous = turn(0, "Our goal is to improve adoption.")
        let later = turn(8, "The cost is too high.")
        for who in ["Drew", "", "Unknown"] {
            let lines = [previous, turn(4, "One other issue.", speaker: who), later]
            let cue = try XCTUnwrap(analyze(lines).last)
            let pick = advice(cue, lines: lines)
            XCTAssertEqual(pick.evidence, [later])
            XCTAssertFalse(pick.reason.contains("measure results"))
        }
    }
}
