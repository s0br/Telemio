import XCTest
@testable import LieToMe

final class CoachTests: XCTestCase {
    private func line(_ text: String, by speaker: String = "Buyer", end: Double = 1) -> TranscriptLine {
        TranscriptLine(start: end - 1, end: end, speaker: speaker, text: text)
    }

    private func snapshot(_ lines: [TranscriptLine], at time: Double = .infinity, goal: String = "") -> CoachSnapshot {
        MeetingCoach.snapshot(lines: lines, at: time, goal: goal, mySpeaker: "Me")
    }

    func testPlaybackBoundaryAndRewind() {
        let lines = [line("I’ll send the invite by Friday.", end: 4),
                     line("We need faster reviews.", end: 2),
                     line("What would that look like?", by: "Me", end: 3)]
        let before = snapshot(lines, at: 1.999)
        XCTAssertTrue(before.milestones.isEmpty)
        XCTAssertNil(before.talkShare)
        let full = snapshot(lines, at: 4)
        XCTAssertEqual(full.milestones.map(\.level), [1, 4])
        XCTAssertEqual(full.milestones.last?.time, 4)
        XCTAssertEqual(full.milestones.last?.evidence, "Buyer: “I’ll send the invite by Friday.”")
        let rewound = snapshot(lines, at: 3.999)
        XCTAssertEqual(rewound.milestones, Array(full.milestones.prefix(1)))
        XCTAssertEqual(rewound.talkShare, 0.5)
        XCTAssertFalse(rewound.prompt.contains("Friday"))
    }

    func testInvalidLinesExcluded() {
        let lines = [line("I will sign.", end: -1), line("I will sign.", end: .infinity),
                     TranscriptLine(start: 1, end: 1, speaker: "Buyer", text: "I will sign.")]
        XCTAssertTrue(snapshot(lines).milestones.isEmpty)
    }

    func testAttributionAndDuration() {
        let lines = [line("We will sign Friday.", by: "Me"),
                     line("We will sign Friday.", by: "Team", end: 2),
                     line("We will sign Friday.", by: "Unknown", end: 3),
                     line("We will sign Friday.", by: "Speaker", end: 4),
                     line("We will sign Friday.", by: "", end: 5),
                     TranscriptLine(start: 5, end: 7, speaker: "Buyer", text: "Hello.")]
        let mapped = MeetingCoach.snapshot(lines: lines, at: 7, goal: "", mySpeaker: "me", sellers: ["Team"])
        XCTAssertTrue(mapped.milestones.isEmpty)
        XCTAssertEqual(mapped.talkShare, 0.25)
        XCTAssertFalse(mapped.flags.isEmpty)
        let unmapped = MeetingCoach.snapshot(lines: lines, at: 7, goal: "", mySpeaker: nil)
        XCTAssertTrue(unmapped.milestones.isEmpty)
        XCTAssertNil(unmapped.talkShare)
        let teamOnly = MeetingCoach.snapshot(lines: [line("I will sign.")], at: 7, goal: "", mySpeaker: nil, sellers: ["Team"])
        XCTAssertEqual(teamOnly.milestones.first?.level, 3)
        XCTAssertNil(teamOnly.talkShare)
    }

    func testNothingInferredFromQuestionsConditionsOrNegativeLanguage() {
        for text in ["Will we sign by Friday?", "If we have budget we will sign tomorrow.",
                     "Maybe I'll send it Monday.", "We won't start a pilot.", "We will not sign by Friday.",
                     "I don't think we will sign.", "We are not interested.", "No, let's cancel.",
                     "We need legal approval before we will sign.", "You said I will sign Monday.",
                     "We will sign Friday, subject to board approval.", "I will send it if possible.",
                     "We cannot commit to a pilot.", "We don't have a budget.", "OK.", "Thanks."] {
            XCTAssertFalse(snapshot([line(text)]).milestones.contains { $0.level > 0 }, text)
        }
    }

    func testObjectionsAndBacktrackingKeepEvidence() {
        let lines = [line("Can we run a pilot?"), line("We decided to proceed.", end: 2),
                     line("I’ll sign by Tuesday.", end: 3), line("Actually, let's hold off.", end: 4)]
        let result = snapshot(lines)
        XCTAssertEqual(result.milestones.map(\.level), [2, 3, 4, 0])
        XCTAssertTrue(result.prompt.contains("stop"))
        XCTAssertFalse(result.flags.isEmpty)
        XCTAssertEqual(snapshot([line("We need security approval.")]).milestones.first?.level, 0)
        XCTAssertEqual(snapshot([line("It is too expensive.")]).milestones.first?.level, 0)
        XCTAssertEqual(snapshot([line("We will buy, but we have no budget.")]).milestones.first?.level, 0)
    }

    func testAQuestionCannotCancelAnAction() {
        let agreed = line("I will meet on Monday.")
        for question in ["Should we cancel?", "Are you concerned?", "Can we postpone?", "We have no funding?"] {
            XCTAssertEqual(snapshot([agreed, line(question, end: 2)]).milestones.map(\.level), [4], question)
        }
        let withdrawn = snapshot([agreed, line("Actually, I can't meet.", end: 2)])
        XCTAssertEqual(withdrawn.milestones.map(\.level), [4, 0])
        XCTAssertEqual(snapshot([line("We have budget concerns.")]).milestones.first?.level, 0)
    }

    func testNoOwnerOrDateBorrowedFromAnotherTurn() {
        let result = snapshot([line("Let’s meet Friday."), line("I’ll send details.", end: 2)])
        XCTAssertEqual(result.milestones.map(\.level), [2, 3])
        XCTAssertTrue(result.prompt.contains("When"))
        for date in ["Wednesday", "March 2", "12/18", "tomorrow"] {
            XCTAssertEqual(snapshot([line("I will send it by \(date).")]).milestones.first?.level, 4, date)
        }
    }

    func testUnrelatedDatesAndResolvedConcerns() {
        XCTAssertEqual(snapshot([line("We spoke Monday. I will send a quote.")]).milestones.first?.level, 3)
        for text in ["The price is not too high.", "Security is no longer a concern.", "That's not too expensive."] {
            XCTAssertTrue(snapshot([line(text)]).milestones.isEmpty, text)
        }
    }

    func testGoalsUseAvailableEvidence() {
        let neutral = [line("Thanks.")]
        let prompts = MeetingCoach.goals.map { snapshot(neutral, goal: $0).prompt }
        XCTAssertEqual(Set(prompts).count, MeetingCoach.goals.count)
        XCTAssertTrue(snapshot(neutral, goal: "align the teams").prompt.contains("align the teams"))
        for text in ["Our budget is $30,000.", "Our budget is 100k.", "We have an approved budget."] {
            let budget = snapshot([line(text)], goal: "Qualify budget")
            XCTAssertEqual(budget.milestones.first?.level, 2, text)
            XCTAssertTrue(budget.prompt.contains("within that budget"), text)
        }
        XCTAssertTrue(snapshot([line("How much does it cost?")]).prompt.contains("price"))
        XCTAssertTrue(snapshot([line("Could we try a pilot?")]).prompt.contains("schedule the pilot"))
    }

    func testDatedEmailDoesNotMeetUnrelatedGoals() {
        let lines = [line("I'll email you Monday.")]
        let results = MeetingCoach.goals.map { snapshot(lines, goal: $0) }
        XCTAssertEqual(results.map(\.status), ["Owner and date set", "Budget unknown", "Pilot unconfirmed", "Decision open"])
        XCTAssertTrue(results.allSatisfy { $0.milestones.last?.level == 4 })
        XCTAssertTrue(results[1].prompt.contains("budget range"))
        XCTAssertEqual(snapshot(lines, goal: "align the teams").status, "Goal unconfirmed")
    }

    func testRehearsalProgressBeforeAndAfterKickoffCommitment() {
        let lines = [line("That's over our budget.", end: 25),
                     line("Our budget is $2,500 this quarter.", end: 28),
                     line("Can we pilot this with one team first?", end: 31),
                     line("That works. Who will coordinate the kickoff?", by: "Me", end: 35.5),
                     line("I'll schedule the pilot kickoff on Monday.", end: 41.2)]
        let initial = MeetingCoach.goals.map { snapshot(lines, at: 31.1, goal: $0) }
        XCTAssertEqual(initial.map(\.status), ["Next step open", "Budget stated", "Pilot requested", "Decision open"])
        XCTAssertEqual(initial[0].prompt, "Who will schedule the pilot kickoff, and for what date?")
        XCTAssertTrue(initial.allSatisfy { $0.milestones.last?.label == "Pilot requested" })
        let final = MeetingCoach.goals.map { snapshot(lines, at: 41.2, goal: $0) }
        XCTAssertEqual(final.map(\.status), ["Owner and date set", "Budget stated", "Pilot action dated", "Decision open"])
        XCTAssertTrue(final.allSatisfy { $0.milestones.last?.level == 4 })
    }

    func testGoalEvidencePersistsUntilWithdrawn() {
        var lines = [line("We decided to proceed."), line("I will share the details.", end: 2)]
        XCTAssertEqual(snapshot(lines, goal: "Reach a decision").status, "Decision stated")
        XCTAssertEqual(snapshot(lines).status, "No date set")
        lines.append(line("Actually, let's hold off.", end: 3))
        lines.append(line("We need more time.", end: 4))
        XCTAssertEqual(snapshot(lines, goal: "Reach a decision").status, "Decision open")
        XCTAssertEqual(snapshot(lines).status, "Next step open")
    }

    func testLearningUsesOneBudgetObservationPerMeetingBeforeAnyCommitment() {
        let early = snapshot([line("Our budget is approved."), line("We have budget.", end: 2),
                              line("I will sign.", end: 3)]).milestones
        let late = snapshot([line("I will sign."), line("We have budget.", end: 2)]).milestones
        let yes = Array(repeating: (milestones: early, agreed: true), count: 3)
        let no = Array(repeating: (milestones: late, agreed: false), count: 3)
        XCTAssertTrue(MeetingCoach.learning(samples: yes + no.dropLast()).contains("at least"))
        let result = MeetingCoach.learning(samples: yes + no)
        XCTAssertTrue(result.contains("3/3"))
        XCTAssertTrue(result.contains("0/3"))
        XCTAssertFalse(result.contains("Buyer:"))
    }
}
