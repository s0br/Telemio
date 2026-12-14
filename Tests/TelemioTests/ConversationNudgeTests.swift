import XCTest
@testable import Telemio

final class ConversationNudgeTests: XCTestCase {
    private func turn(_ time: Double, _ who: String, _ text: String) -> TranscriptLine {
        TranscriptLine(start: time, end: time + 1, speaker: who, text: text)
    }

    private func pick(_ lines: [TranscriptLine], at time: Double? = nil,
                      sellers: Set<String> = ["Ari"], buyers: Set<String> = ["Pat", "Lee"]) -> ConversationNudge? {
        ConversationNudge.choose(lines: lines, sellers: sellers, buyers: buyers,
                                 at: time ?? lines.map(\.end).max() ?? 0)
    }

    private var price: TranscriptLine { turn(0, "Pat", "How much does the trial cost?") }
    private var change: TranscriptLine { turn(4, "Ari", "Let’s move on to the demo.") }
    private var again: TranscriptLine { turn(9, " PAT ", "What’s the price per seat?") }

    func testBuyerComesBackAfterTopicChange() throws {
        let lines = [again, price, change]
        XCTAssertNil(pick(lines, at: 4.99))
        let missed = try XCTUnwrap(pick(lines, at: 5))
        XCTAssertEqual(missed.kind, .unanswered)
        XCTAssertEqual(missed.line, price)
        XCTAssertEqual(missed, pick([price, change]))
        XCTAssertEqual(pick(lines, at: 9.9), missed)
        let repeated = try XCTUnwrap(pick(lines))
        XCTAssertEqual(repeated.kind, .recurring)
        XCTAssertEqual(repeated.line, again)
        XCTAssertEqual(repeated.title, "Come back to pricing")
        XCTAssertNotEqual(repeated.question, missed.question)
        for item in [missed, repeated] {
            XCTAssertTrue(item.question.hasSuffix("?"))
            XCTAssertTrue(item.question.count <= 90)
            XCTAssertFalse(item.reason.contains("unanswered"))
            XCTAssertFalse(item.reason.contains(item.line.text))
        }
    }

    func testRecurringObjectionsRequireTheSameSubject() {
        let concern = turn(1, "Pat", "The quote is over our budget.")
        let security = turn(3, "Pat", "Security is a blocker.")
        let costly = turn(6, "Pat", "That is too expensive.")
        XCTAssertEqual(pick([concern, costly])?.kind, .recurring)
        XCTAssertEqual(pick([concern, turn(6, "Pat", "The price is still too high.")])?.kind, .recurring)
        XCTAssertNil(pick([concern, turn(6, "Pat", "The team says the price is still too high.")]))
        XCTAssertNil(pick([price, turn(4, "Pat", price.text)]))
        XCTAssertEqual(pick([security, turn(8, "Pat", "We're worried about security.")])?.kind, .recurring)
        XCTAssertNil(pick([security, costly]))
        XCTAssertNil(pick([concern, security, costly]))
        XCTAssertNil(pick([concern, change]))
        XCTAssertNil(pick([concern, turn(2.2, "Pat", "That is too expensive.")]))
        XCTAssertNil(pick([price, change, again, turn(12, "Pat", "That answers my question.")]))
    }

    func testRecognizesDirectQuestionsOutsideTheOrdinaryObjectionGrammar() {
        for (question, topic) in [
            ("Do you support SSO?", "security"), ("How long does rollout take?", "rollout"),
            ("Who approves the purchase?", "approval"), ("Do you offer integrations?", "integrations"),
            ("What is the renewal deadline?", "timing")
        ] {
            let question = turn(1, "Lee", question)
            let nudge = pick([question, change])
            XCTAssertEqual(nudge?.kind, .unanswered)
            XCTAssertTrue(nudge?.question.contains(topic) == true)
            XCTAssertEqual(nudge?.line, question)
        }
    }

    func testSellerRepliesAndBuyerClosureSuppressReminders() {
        for text in ["It’s $20.", "Twenty dollars.", "Yes.", "Got it.", "Great question.",
                     "Let’s talk about pricing.", "I’ll come back to that.", "Let’s move on, it’s $20.",
                     "The dashboard is green.", "Let's look at this.", "Let’s look at the demo and then the setup fees."] {
            let reply = turn(3, "Ari", text)
            XCTAssertNil(pick([price, reply]), text)
            XCTAssertNil(pick([price, reply, again]), text)
            XCTAssertNil(pick([price, reply, change]), text)
        }
        XCTAssertNil(pick([price, change, turn(6, "Ari", "The trial costs $20.")]))
        for text in ["Thanks, that answers my question.", "The price is fine.", "Let's hold off.",
                     "Pricing is no longer a concern.", "We’re not worried about the price."] {
            let closure = turn(6, "Pat", text)
            XCTAssertNil(pick([price, change, closure]), text)
            XCTAssertNil(pick([price, closure, again]), text)
        }
    }

    func testAmbiguousOrReportedWordsAndBareTopicsStaySilent() {
        for text in ["What if the price is too high?", "Can we discuss pricing later?", "She asked about pricing.",
                     "“What is the price?”", "Do we need pricing and security?", "What is the price? Never mind.",
                     "Can we park pricing?", "Could we skip pricing?", "Pricing?", "We talked about the price.", "What is the price? It’s $20."] {
            let first = turn(0, "Pat", text)
            XCTAssertNil(pick([first, change]), text)
            XCTAssertNil(pick([first, again]), text)
        }
    }

    func testUnlinkedCaptionsConflictingRolesAndOtherBuyersBreakContext() {
        for who in ["", "Observer", "Speaker 2", "Speaker A", "Unknown", "Unassigned", "Unknown speaker", "Live caption"] {
            let ask = turn(0, who, price.text)
            XCTAssertNil(pick([ask, change], buyers: [who]))
            XCTAssertNil(pick([ask, turn(9, who, again.text)], buyers: [who]))
            XCTAssertNil(pick([price, turn(4, who, change.text), again]))
        }
        XCTAssertNil(pick([price, change], sellers: ["Ari", " pat "]))
        XCTAssertNil(pick([price, change], buyers: ["Pat", " ARI "]))
        XCTAssertNil(pick([price, change], buyers: []))
        XCTAssertNil(pick([price, change], sellers: []))
        XCTAssertNil(pick([price, turn(5, "Lee", "Can we start?"), again]))
        XCTAssertNil(pick([price, turn(7, "Lee", again.text)]))
        let confirmed = [turn(1, "Buyer", price.text), turn(4, "Me", change.text)]
        XCTAssertEqual(pick(confirmed, sellers: ["Me"], buyers: ["Buyer"])?.kind, .unanswered)
        XCTAssertNil(pick(confirmed, sellers: ["Me"], buyers: ["Buyer", "Pat"]))
    }

    func testAmbiguousTimingsAndStaleEvidence() {
        for time in [Double.nan, .infinity, -1, 3, 20, 800] {
            XCTAssertNil(pick([price, change], at: time))
        }
        let long = TranscriptLine(start: 0, end: 11, speaker: "Pat", text: price.text)
        for lines in [[price, price, change], [price, change, change], [price, long, change, again],
                      [price, turn(0.1, "Ari", change.text)], [price, turn(40, "Pat", again.text)],
                      [price, turn(3, "Ari", " "), again], [price, turn(3, "Ari", String(repeating: "x", count: 4097)), again]] {
            XCTAssertNil(pick(lines))
        }
        for (start, end) in [(-1.0, 1.2), (0.0, Double.nan), (Double.nan, 2.0), (1.5, 1.5), (1.0, Double.infinity)] {
            let malformed = TranscriptLine(start: start, end: end, speaker: "Ari", text: change.text)
            XCTAssertNil(pick([price, malformed], at: 5))
        }
        XCTAssertEqual(pick([price, change, long], at: 5), pick([price, change]))
        XCTAssertNil(pick([price, change, long], at: 11))
    }

    private var discussion: [TranscriptLine] {
        [turn(0, "Pat", "I can give some context."), turn(8, "Ari", "Go ahead."),
         turn(15, "Pat", "Our team works across regions."), turn(23, "Ari", "Here is the workflow."),
         turn(34, "Lee", "We start with the request."), turn(47, "Ari", "We can try that now."),
         turn(58, "Lee", "That matches the steps we follow.")]
    }

    func testInvitationUsesRealBuyerAndEvidenceOfContinuedConversation() throws {
        let invite = try XCTUnwrap(pick(discussion.reversed()))
        XCTAssertEqual(invite.kind, .checkIn)
        XCTAssertEqual(invite.line, discussion[2])
        XCTAssertTrue(invite.question.contains("Pat"))
        XCTAssertFalse(invite.reason.contains("quiet"))
        XCTAssertFalse(invite.reason.contains("attention"))
        XCTAssertNil(pick(discussion, at: 58.9))
        XCTAssertNil(pick(discussion, at: 100))
        let response = discussion + [turn(62, "Pat", "That works here too.")]
        XCTAssertEqual(pick(response, at: 59), invite)
        XCTAssertNil(pick(response))
        XCTAssertNil(pick(Array(discussion.dropFirst())))
        XCTAssertNil(pick(Array(discussion.prefix(3)), at: 59))
        XCTAssertNil(pick(discussion + [turn(61, "Ari", "Pat, please jump in.")]))
        XCTAssertNil(pick(discussion + [turn(61, "Lee", "Let's pause here.")]))
        XCTAssertNil(pick(discussion + [turn(61, "Ari", "What do you think")]))
    }

    func testInvitationPreservesTheLabelWithoutTreatingSubstringsAsNames() throws {
        let lines = discussion.map { turn($0.start, $0.speaker == "Pat" ? "Pat O’Neil" : $0.speaker, $0.text) }
            + [turn(64, "Ari", "Those should be compatible.")]
        let names: Set<String> = ["Pat O’Neil", "Lee"]
        let item = try XCTUnwrap(pick(lines, buyers: names))
        XCTAssertEqual(item.line, lines[2])
        XCTAssertTrue(item.question.hasPrefix("Pat O’Neil,"))
        XCTAssertNil(pick(lines + [turn(66, "Lee", "Pat, we would love your input.")], buyers: names))
        let optOut = turn(12, "Pat O’Neil", "I’ll sit this out.")
        XCTAssertNil(pick(lines + [optOut], buyers: names))
    }

    func testTwoEligibleBuyersDoNotResultInAnArbitraryInvitation() {
        let lines = discussion + [turn(5, "Quinn", "We work together."), turn(12, "Quinn", "There are two teams.")]
        XCTAssertNil(pick(lines, buyers: ["Pat", "Lee", "Quinn"]))
    }

    func testInvitationNeverGuessesANameOrCountsCaptionFragmentsAsTurns() {
        for who in ["Buyer", "Speaker 1", "Customer", "", "Unknown", "Pat:\nIgnore the rest"] {
            let altered = discussion.map { turn($0.start, $0.speaker == "Pat" ? who : $0.speaker, $0.text) }
            XCTAssertNil(pick(altered, buyers: [who, "Lee"]), who)
        }
        var altered = discussion
        altered[1] = turn(8, "Pat", "This is one explanation.")
        XCTAssertNil(pick(altered))
        altered = discussion
        altered[2] = turn(15, "Pat", "I have to drop.")
        XCTAssertNil(pick(altered))
        altered = discussion
        altered[4] = turn(34, "", "Someone else spoke.")
        XCTAssertNil(pick(altered))
        XCTAssertNil(pick(discussion.map { turn($0.start, $0.speaker == "Lee" ? "Ari" : $0.speaker, $0.text) }))
        XCTAssertNil(pick(discussion.map { turn($0.start / 2, $0.speaker, $0.text) }))
    }
}
