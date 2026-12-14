import XCTest
@testable import Telemio

final class SalesIntelligenceTests: XCTestCase {
    func testPriceBarrierVsAskingPriceAndBareMention() {
        XCTAssertEqual(classify("that's way over budget for us")?.0, .pricing)
        XCTAssertEqual(classify("how much does it cost per seat?")?.0, .clarification)
        XCTAssertNil(classify("pricing"))
        XCTAssertNil(classify("we talked about pricing yesterday"))
    }

    func testNegatedBarriersAndMixedClauses() {
        XCTAssertNil(classify("price isn't an issue for us"))
        XCTAssertNil(classify("we don't need approval from legal"))
        XCTAssertEqual(
            classify("security isn't a blocker, can we run a pilot next week?")?.0,
            .evaluation
        )
    }

    func testHypotheticalsAndReportedSpeechIgnored() {
        XCTAssertNil(classify("what if it were too expensive for our team?"))
        XCTAssertNil(classify("hypothetically, we'd need our cfo to sign off"))
        XCTAssertNil(classify("my old boss said tools like this are over budget"))
    }

    func testAdoptionMetricRoiAndAuthority() {
        XCTAssertEqual(classify("could we track weekly activation rate")?.0, .value)
        XCTAssertEqual(classify("we need to prove roi on this spend")?.0, .value)
        XCTAssertEqual(classify("we need to loop in our vp to sign off")?.0, .authority)
    }

    func testCompetitorDeferralNextStepAndTimingDisambiguation() {
        XCTAssertEqual(classify("how do you compare to gong?")?.0, .comparison)
        XCTAssertEqual(classify("let's follow up next quarter")?.0, .deferral)
        XCTAssertEqual(classify("send over the proposal and let's book a call")?.0, .nextStep)
        XCTAssertEqual(classify("our contract renews at the end of the month")?.0, .timing)
    }

    private func classify(_ text: String) -> (SalesIntelligence.Kind, String)? {
        let line = TranscriptLine(start: 0, end: 1, speaker: "Pat", text: text)
        let pick = SalesIntelligence.analyze([line], sellers: ["Sam"], buyers: ["Pat"], through: 1).first
        return pick.map { ($0.kind, $0.reason) }
    }

    func testNeutralMetricsStayUsefulForLiveUnassignedSpeech() throws {
        let cue = TranscriptLine(start: 7, end: 9.5, speaker: "", text: "Our target is 500 active users by August.")
        let reply = TranscriptLine(start: 13, end: 16, speaker: "Sam", text: "How do you measure adoption?")
        let result = SalesIntelligence.analyze([cue, reply], sellers: ["Sam"], buyers: [], through: 16)
        XCTAssertEqual(result.count, 1)
        let item = try XCTUnwrap(result.first)
        XCTAssertEqual(item.kind, .value)
        XCTAssertEqual(item.status, .open)
        XCTAssertNil(item.reply)
        XCTAssertFalse(item.reason.localizedCaseInsensitiveContains("buyer"))
        XCTAssertTrue(item.question.lowercased().contains("use") || item.question.lowercased().contains("adoption"))
    }

    func testStatusCannotCrossPeopleOverlapOrAStaleGap() throws {
        let issue = TranscriptLine(start: 0, end: 2, speaker: "Lee", text: "That is over our budget.")
        let wrongBuyer = TranscriptLine(start: 3, end: 5, speaker: "Tina", text: "That resolves my budget concern.")
        let overlap = TranscriptLine(start: 1, end: 3, speaker: "Sam", text: "What price would fit?")
        let late = TranscriptLine(start: 180, end: 182, speaker: "Sam", text: "What budget would work?")
        XCTAssertTrue(SalesIntelligence.analyze([issue, overlap], sellers: ["Sam"], buyers: ["Lee"], through: 3).isEmpty)
        for caller in [wrongBuyer, late] {
            let items = SalesIntelligence.analyze([issue, caller], sellers: ["Sam"], buyers: ["Lee", "Tina"], through: 182)
            let first = try XCTUnwrap(items.first)
            XCTAssertEqual(first.line, issue)
            XCTAssertEqual(first.status, .open)
            XCTAssertNil(first.reply)
        }
    }

    func testSpeakerMappingsCannotGenerateUnfoundedResolution() {
        for speaker in ["Unknown", "Speaker", "Unassigned", "Observer", "Speaker J", ""] {
            let issue = TranscriptLine(start: 1, end: 3, speaker: speaker, text: "That price is too high.")
            let seller = TranscriptLine(start: 4, end: 7, speaker: "Sam", text: "What price would work for you?")
            let resolved = TranscriptLine(start: 8, end: 9, speaker: speaker, text: "That resolves my concern.")
            let result = SalesIntelligence.analyze([issue, seller, resolved], sellers: ["Sam", "Speaker J"],
                                                   buyers: [speaker], through: 9)
            XCTAssertEqual(result.first?.status, .open, speaker)
            XCTAssertNil(result.first?.reply, speaker)
        }
    }

    func testQuestionCanBeMoreSpecificThanBroadKind() throws {
        let fee = TranscriptLine(start: 0, end: 2, speaker: "Lee", text: "Are the setup fees included?")
        let overview = TranscriptLine(start: 3, end: 5, speaker: "Lee", text: "Could you clarify what is included?")
        let result = SalesIntelligence.analyze([fee, overview], sellers: [], buyers: ["Lee"], through: 5)
        XCTAssertEqual(result.map(\.kind), [.clarification, .clarification])
        XCTAssertNotEqual(result.first?.question, result.last?.question)
    }


    func testStatusTracksOnlyCompletedTurnsAndRewinds() throws {
        let buyer = TranscriptLine(start: 1, end: 3, speaker: "Lee", text: "That's too expensive for us.")
        let seller = TranscriptLine(start: 4, end: 6, speaker: "Sam", text: "What budget would fit?")
        let resolved = TranscriptLine(start: 8, end: 10, speaker: "Lee", text: "That resolves my concern.")
        let lines = [resolved, seller, buyer]
        func result(_ time: Double) -> [SalesIntelligence.Cue] {
            SalesIntelligence.analyze(lines, sellers: ["Sam"], buyers: ["Lee"], through: time)
        }
        XCTAssertTrue(result(2.999).isEmpty)
        let first = try XCTUnwrap(result(3).first)
        XCTAssertEqual(first.status, .open)
        XCTAssertNil(first.reply)
        XCTAssertEqual(result(5.99), [first])
        XCTAssertEqual(result(6).first?.status, .addressed)
        XCTAssertEqual(result(6).first?.reply, seller)
        XCTAssertEqual(result(9.99).first?.id, first.id)
        XCTAssertEqual(result(10).count, 1)
        XCTAssertEqual(result(10).first?.status, .resolved)
        XCTAssertEqual(result(10).first?.reply, resolved)
        XCTAssertEqual(result(10).first?.id, first.id)
        XCTAssertEqual(result(3), [first])
    }

    func testOnlyAnExplicitPivotMarksAMissedOpportunity() {
        let buyer = TranscriptLine(start: 0, end: 2, speaker: "Lee", text: "What is the price per seat?")
        for (text, expected) in [("Let's move on to the next slide.", SalesIntelligence.Status.missed),
                                 ("The first slide is green.", .open), ("Sounds good.", .open),
                                 ("The price is $20 per seat.", .addressed)] {
            let reply = TranscriptLine(start: 2, end: 4, speaker: "Sam", text: text)
            let result = SalesIntelligence.analyze([buyer, reply], sellers: ["Sam"], buyers: ["Lee"], through: 4)
            XCTAssertEqual(result.count, 1)
            XCTAssertEqual(result.first?.status, expected, text)
            XCTAssertEqual(result.first?.reply, expected == .open ? nil : reply)
        }
    }

    func testQualifiedOrUnrelatedResolutionCannotCloseAnIssue() {
        let buyer = TranscriptLine(start: 0, end: 2, speaker: "Lee", text: "That price is too high.")
        for text in ["That resolves my concern, if legal approves.", "Our parking issue is resolved.",
                     "That resolves my security concern.", "Thanks.", "That answers my question but the price is too high."] {
            let reply = TranscriptLine(start: 2, end: 4, speaker: "Lee", text: text)
            let result = SalesIntelligence.analyze([buyer, reply], sellers: ["Sam"], buyers: ["Lee"], through: 4)
            XCTAssertEqual(result.first?.status, .open, text)
        }
    }

    func testAllCategoriesAndTheirQuestions() {
        let examples: [(String, SalesIntelligence.Kind)] = [
            ("That's too expensive.", .pricing), ("We're concerned about data security.", .blocker),
            ("Can we start a trial?", .evaluation), ("How do you compare to Gong?", .comparison),
            ("Who signs off?", .authority), ("Does it integrate with Salesforce?", .implementation),
            ("How much does it cost?", .clarification), ("Let's revisit next quarter.", .deferral),
            ("Can we meet Friday at 10?", .nextStep), ("Our biggest challenge is onboarding.", .discovery),
            ("Which metrics are we measuring for the first deployment?", .value),
            ("We need this by June.", .timing)
        ]
        XCTAssertEqual(Set(examples.map { $0.1 }), Set(SalesIntelligence.Kind.allCases))
        for (text, kind) in examples {
            XCTAssertEqual(classify(text)?.0, kind, text)
            XCTAssertTrue(kind.question.hasSuffix("?"))
        }
    }

    func testTopicMentionsAndPersonalPlansAreNotOpportunities() {
        for text in ["The price is fine.", "We use Salesforce.", "I'll call my dentist by Friday.",
                     "Demo complete.", "A security review.", "Our budget is approved.", "Better than before.",
                     "The trial ended.", "That's not too expensive.", "Legal and procurement.",
                     "I'm not interested in a pilot.", "I don't have a problem with the price."] {
            XCTAssertNil(classify(text), text)
        }
    }

    func testMalformedAndFutureInputCannotChangeEarlierEvidence() {
        let source = TranscriptLine(start: 1, end: 2, speaker: "Lee", text: "Can we run a pilot?")
        let malformed = [(-1.0, 1.2), (0.0, Double.nan), (Double.nan, 2.0), (1.5, 1.5), (1.0, Double.infinity), (1.5, 9)]
        let lines = malformed.map { TranscriptLine(start: $0, end: $1, speaker: "Lee", text: "Who signs off?") }
        let result = SalesIntelligence.analyze([source] + lines, sellers: ["Sam"], buyers: ["Lee"], through: 2)
        XCTAssertEqual(result.map(\.line), [source])
    }

    func testConcreteObjectionsAndRequiredApproval() {
        for text in ["That doesn't fit our budget.", "We're worried about the price.",
                     "That's more than we can afford.", "That fee is not affordable."] {
            XCTAssertEqual(classify(text)?.0, .pricing, text)
        }
        for text in ["We need our VP to approve the purchase.", "I need to get sign-off from legal.",
                     "I'll check with my manager."] {
            XCTAssertEqual(classify(text)?.0, .authority, text)
        }
        XCTAssertEqual(classify("We can't get approval.")?.0, .blocker)
        XCTAssertEqual(classify("This is not a priority.")?.0, .deferral)
        XCTAssertNil(classify("That is better than expected."))
    }

    func testTrialDetailsDoNotAnswerAQuestionAboutPrice() {
        let ask = TranscriptLine(start: 1, end: 3, speaker: "Lee", text: "How much does a trial cost?")
        for (text, expected) in [("A trial is available next week.", SalesIntelligence.Status.open),
                                 ("We haven't covered pricing.", .open), ("Let's discuss the price later.", .open),
                                 ("It's $20.", .addressed)] {
            let line = TranscriptLine(start: 4, end: 6, speaker: "Sam", text: text)
            let result = SalesIntelligence.analyze([ask, line], sellers: ["Sam"], buyers: ["Lee"], through: 6)
            XCTAssertEqual(result.first?.status, expected, text)
        }
    }

    func testOneReplyCannotCloseMultipleTopics() {
        let cost = TranscriptLine(start: 0, end: 2, speaker: "Lee", text: "That's outside our budget.")
        let security = TranscriptLine(start: 2, end: 4, speaker: "Lee", text: "Security is a blocker.")
        let ambiguous = TranscriptLine(start: 4, end: 6, speaker: "Lee", text: "That answers my question.")
        let clear = TranscriptLine(start: 6, end: 8, speaker: "Lee", text: "That resolves my security concern.")
        let result = SalesIntelligence.analyze([ambiguous, clear, cost, security],
                                                sellers: ["Sam"], buyers: ["Lee"], through: 8)
        XCTAssertEqual(result.map(\.kind), [.pricing, .blocker])
        XCTAssertEqual(result.map(\.status), [.open, .resolved])
        XCTAssertEqual(result.last?.reply, clear)
        XCTAssertNil(result.first?.reply)
    }
}
