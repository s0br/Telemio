import Foundation
import XCTest
@testable import Telemio

final class CoachRoutingTests: XCTestCase {
    private func line(_ text: String, at start: Double = 1) -> TranscriptLine {
        TranscriptLine(start: start, end: start + 2, speaker: "Lee", text: text)
    }

    private func route(_ question: String, _ lines: [TranscriptLine], wording: Bool = false,
                       standalone: Bool = false, signals: Bool = false,
                       local: Bool = true, jev: Bool = true) -> CoachRouting.Route {
        CoachRouting.advise(question: question, lines: lines, wording: wording,
                            standalone: standalone, includesSignals: signals,
                            deviceAvailable: local, jevAllowed: jev).route
    }

    func testLocalFirstUnlessOneAmbiguousSalesTurnNeedsClassification() {
        let lines = [line("Could we lower the price?")]
        let ask = CoachRouting.classify
        XCTAssertEqual(route(ask, lines), .jev)
        XCTAssertEqual(route(ask, [line("That’s outside our budget.")]), .onMac)
        XCTAssertEqual(route(ask, [line("What is the price?")]), .onMac)
        XCTAssertEqual(route(ask, [line("Maybe I can call my dentist tomorrow.")]), .onMac)
        XCTAssertEqual(route(CoachRouting.followUp, lines), .onMac)
        XCTAssertEqual(route(ask, lines + [line("We should talk.", at: 4)]), .onMac)
        XCTAssertEqual(route(ask + " Keep local.", lines), .onMac)
        XCTAssertEqual(route(ask, lines, wording: true), .onMac)
        XCTAssertEqual(route(ask, lines, standalone: true), .onMac)
        XCTAssertEqual(route(ask, lines, signals: true), .onMac)
        XCTAssertEqual(route(ask, lines, jev: false), .onMac)
        XCTAssertEqual(route(ask, lines, local: false, jev: false), .none)
        XCTAssertEqual(route(ask, []), .none)
        XCTAssertEqual(route("  ", lines), .none)
    }

    func testReasoningRequiresEnoughDistinctEvidenceAndAComplexTask() {
        let lines = [
            line("I can offer a trial starting this week with ten seats."),
            line("That is helpful but we only have six people on staff.", at: 4),
            line("Then I suggest a six-seat plan for the first month.", at: 8)
        ]
        let ask = "What changed between the first and last proposals?"
        XCTAssertEqual(route(ask, lines), .reasoning)
        XCTAssertEqual(route(ask + " No cloud.", lines), .onMac)
        XCTAssertEqual(route(ask, Array(repeating: lines[0], count: 4)), .onMac)
        XCTAssertEqual(route(ask, [line("One"), line("Two"), line("Three")]), .onMac)
        XCTAssertEqual(route(ask, lines, wording: true), .onMac)
        XCTAssertEqual(route(CoachRouting.followUp, lines), .onMac)
        XCTAssertEqual(route("Draft a follow-up", lines, local: false), .none)
    }

    func testLiveCoachAnchorNeedsCompletedRecentUniqueEvidence() {
        let target = TranscriptLine(start: 0, end: 3, speaker: "", text: "Maybe a pilot.")
        func anchor(_ target: TranscriptLine, through: Double) -> TranscriptLine? {
            CoachRouting.anchor(target, in: [target], through: through, live: true)
        }
        XCTAssertEqual(anchor(target, through: 33), target)
        XCTAssertNil(anchor(target, through: 33.01))
        XCTAssertNil(anchor(target, through: .infinity))
        XCTAssertNil(anchor(line("Negative", at: -1), through: 3))
        XCTAssertNil(anchor(line("   "), through: 3))
        XCTAssertNil(anchor(line("Invalid", at: .nan), through: 3))
    }
}

extension CoachRoutingTests {
    func testJevNeedsLocalEnablementAndRoomForThisRequest() throws {
        let target = TranscriptLine(start: 1, end: 3, speaker: "Sam", text: "Could we lower the price, or is that the full budget?")
        var usage = JevUsage()
        func recommendation(_ time: Double = 3) -> CoachRouting.Route {
            CoachRouting.recommend(question: CoachRouting.classify, lines: [target], wording: false,
                                   standalone: false, includesSignals: false, deviceAvailable: true,
                                   live: true, through: time, usage: usage).route
        }
        XCTAssertEqual(recommendation(), .onMac)
        usage.enabled = true
        usage.configured = true
        XCTAssertEqual(recommendation(), .jev)
        XCTAssertEqual(recommendation(34), .onMac)
        XCTAssertEqual(recommendation(2.99), .onMac)
        usage.attempts = usage.daily
        XCTAssertEqual(recommendation(), .onMac)
        usage.attempts = 0
        let request = try JevReview(lines: [target], index: 0, context: false, reaction: false)
        usage.held = usage.monthly - request.reserve
        XCTAssertEqual(recommendation(), .jev)
        usage.tokens = 1
        XCTAssertEqual(recommendation(), .onMac)
    }

    func testFocusedWindowMatchesExactLineAndNeverReplacesMissingTarget() {
        let target = TranscriptLine(start: 1, end: 5, speaker: "Sam", text: "What will this cost?")
        let overlapping = TranscriptLine(start: 1, end: 5, speaker: "Lee", text: "What will this cost?")
        let correction = TranscriptLine(start: 1, end: 5, speaker: "Sam", text: "What about adoption?")
        let live = AssistantWindow(time: 6, duration: 90, live: true, focus: target)
        XCTAssertEqual(live.initial, AssistantWindow.focused)
        XCTAssertEqual(live.excerpt([overlapping, target], range: live.initial).lines, [target])
        XCTAssertTrue(live.excerpt([overlapping, correction], range: live.initial).lines.isEmpty)
        XCTAssertTrue(live.excerpt([target, target], range: live.initial).lines.isEmpty)
        let future = AssistantWindow(time: 4, duration: 90, live: true, focus: target)
        XCTAssertTrue(future.excerpt([target], range: future.initial).lines.isEmpty)
        let file = AssistantWindow(time: 0, duration: 90, live: false, focus: target)
        XCTAssertEqual(file.excerpt([overlapping, target], range: file.initial).lines, [target])
        XCTAssertEqual(file.end(file.initial), 5)
    }
}

extension CoachRoutingTests {
    @MainActor
    func testOnMacCapacityUsesCheckedLinesAndSerializedSize() {
        let rows = [line("An opening question."), line(String(repeating: "a", count: 9_999), at: 5)]
        let excerpt = AssistantExcerpt(rows, through: 7, seconds: 0)
        func oversize(_ excluded: Set<Int>) -> Bool {
            let selection = AssistantPanel.Selection(excerpt: excerpt, excluded: excluded, cutoff: 7,
                                                     signals: nil, question: CoachRouting.followUp, destination: nil)
            return selection.tooLongForDevice
        }
        XCTAssertTrue(oversize([0]))
        XCTAssertFalse(oversize([1]))
    }
}
