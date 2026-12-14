import XCTest
@testable import Telemio

final class PlanA1Tests: XCTestCase {
    private func turn(_ start: Double, _ words: String, speaker: String = "Pat") -> TranscriptLine {
        TranscriptLine(start: start, end: start + 2, speaker: speaker, text: words)
    }

    private func visible(_ turns: [TranscriptLine], at time: Double = .infinity,
                         edits: [ReactionEvent] = []) -> [ReactionEvent] {
        ReactionTimeline.visible(suggestions: ReactionExtractor.events(in: turns),
            review: ReactionReview(edits: edits), lines: turns, through: time)
    }

    func testIndependentTopicsAndResolutionAtTheEndOfTheTurn() throws {
        let lines = [
            turn(3, "Setup has been frustrating, but I’m interested in a pilot."),
            turn(9, "I’m not frustrated with setup anymore."),
            turn(15, ""), turn(22, "Alex said the demo was boring."),
            turn(30, "I’m bored with this demo."),
            turn(45, "Can we meet Friday at 10?", speaker: "Sam"),
            turn(48, "Yes, that works for us."),
            turn(52, "Actually, let's hold off.")
        ]
        XCTAssertTrue(visible(lines, at: 4.999).isEmpty)
        let early = visible(lines, at: 5)
        XCTAssertEqual(early.map(\.label), [.frustrated, .interested])
        XCTAssertEqual(early.map(\.topic), ["setup", "pilot"])
        XCTAssertEqual(early.map(\.evidence), [.expressed, .expressed])
        XCTAssertTrue(early.allSatisfy { $0.start == 3 && $0.end == 5 && $0.track == nil })
        XCTAssertEqual(visible(lines, at: 10.99), early)
        let events = visible(lines)
        XCTAssertEqual(events.map(\.start), [3,3,9,30])
        XCTAssertEqual(events.map(\.end), [5,5,11,32])
        XCTAssertEqual(events.map(\.resolved), [false,false,true,false])
        XCTAssertEqual(events.map(\.topic), ["setup", "pilot", "setup", "demo"])
        XCTAssertEqual(events.map(\.label), [.frustrated,.interested,.frustrated,.bored])
        XCTAssertEqual(events.compactMap { $0.anchor?.resolve(in: lines) }, [lines[0],lines[0],lines[1],lines[4]])
        let transitions = ReactionTimeline.transitions(in: events, lines: lines)
        XCTAssertEqual(transitions.map { $0.from.id }, [events[0].id])
        XCTAssertEqual(transitions.map { $0.to.id }, [events[2].id])
        XCTAssertEqual(visible(lines, at: 5), early)
        XCTAssertEqual(ReactionTimeline.current(in: events, lines: lines, at: 11).map(\.label), [.interested])
        XCTAssertTrue(ReactionTimeline.current(in: events, lines: lines, at: 24).isEmpty)
        let coach = MeetingCoach.snapshot(lines: lines, at: 5, goal: "Start a pilot", mySpeaker: "Sam", buyers: ["Pat"])
        XCTAssertFalse(coach.commitment?.verified ?? false)
    }

    func testSalesExpressionsStayBoundToWordsAndTime() {
        let turns = [turn(1,"My concern is migration."), turn(5,"I'm not convinced about the ROI."),
                     turn(9,"That's outside our budget."), turn(13,"That puts my mind at ease."),
                     turn(17,"I'm no longer worried about migration.")]
        let events = visible(turns)
        XCTAssertEqual(events.map(\.label), [.concerned, .skeptical, .concerned, .reassured, .concerned])
        XCTAssertEqual(events.map(\.topic), ["migration", "ROI", "budget", "", "migration"])
        XCTAssertEqual(events.map(\.evidence), [.expressed, .tentative, .tentative, .tentative, .expressed])
        XCTAssertEqual(events.map(\.resolved), [false,false,false,false,true])
        XCTAssertEqual(visible(turns, at: 6).count, 1)
        XCTAssertTrue(events.allSatisfy { $0.track == nil && $0.anchor != nil })
        for phrase in ["I'm not satisfied.", "If I am concerned, I will call.", "He said I'm skeptical.",
                       "Is that outside our budget?", "That is not outside our budget.", "Our customer is frustrated.",
                       "We have doubts about it.", "I am surprised if it works.", "I am confident that you are worried."] {
            XCTAssertTrue(visible([turn(1, phrase)]).isEmpty, phrase)
        }
        for label in ReactionLabel.allCases { XCTAssertTrue(ConversationCoach.prompt(label).hasSuffix("?")) }
    }

    func testNarrowVocabularyWithDistinctTentativeCues() {
        let lines = ["I'm frustrated.", "I feel bored.", "I am interested in the trial.",
                     "I'm annoyed about the delays.", "I’m happy with support.", "I’m curious about the price.",
                     "We’re really excited about the product!", "I'm hesitant about the timeline.",
                     "I’m confused by the contract.", "I’m worried about the cost.", "I’m skeptical of the ROI.",
                     "I'm surprised by the fees.", "I'm disappointed with support.", "I feel overwhelmed.",
                     "I'm reassured by the demo.", "I'm relieved.", "I'm hopeful about renewal.",
                     "We are confident in the plan.", "I'm impatient.", "I'm satisfied."].enumerated().map { turn(Double($0.offset * 3), $0.element) }
        XCTAssertEqual(visible(lines).map(\.label), ReactionLabel.allCases)
        let tentative = visible([turn(3,"I might be interested in the demo."),turn(7,"I'm not sure about the pricing.")])
        XCTAssertEqual(tentative.map(\.label), [.interested,.hesitant])
        XCTAssertEqual(tentative.map(\.evidence), [.tentative,.tentative])
        XCTAssertEqual(tentative.map(\.topic), ["demo","pricing"])
        let anonymous = turn(4, "I'm interested in a pilot.", speaker: "")
        XCTAssertEqual(visible([anonymous]).count, 1)
        XCTAssertNil(visible([anonymous]).first?.track)
    }

    func testAbstainsRatherThanAssigningAReactionToTheWrongPerson() {
        for words in [
            "I’m not interested in a pilot.", "I’m never bored.", "I’m not unhappy.",
            "He said, “I'm bored with this demo.”", "She said I am interested.", "‘I’m angry’ is the title.",
            "If I’m interested, I'll let you know.", "I’m interested if the pilot is free.",
            "I would be interested in a pilot.", "You're curious about this, right?", "Is she happy?",
            "Alex said the demo was boring.", "The customer is frustrated with support.", "Sam thinks I’m confused.",
            "I heard that you're interested.", "We wonder whether they’re happy.",
            "I’m happy to help.", "Yeah right, I'm so happy.", "I'm excited. Just kidding!",
            "I’m interested in the pilot? /s", "It might be interesting.", "Bored?", "The yawn was loud.",
            "Estoy aburrido.", "Je suis intéressée.", "I'm bored avec le prix.", "I’m interested… or maybe not."
        ] {
            XCTAssertTrue(visible([turn(0, words)]).isEmpty, words)
        }
        XCTAssertTrue(visible([TranscriptLine(start: -.infinity, end: 10, speaker: "P", text: "I'm happy.")]).isEmpty)
        XCTAssertTrue(visible([turn(0, "I'm happy." + String(repeating: "x",count: 10000))]).isEmpty)
    }

    func testCorrectionWinsAndStaleOrAmbiguousEvidenceDoesNotReattach() throws {
        let line = turn(2,"I'm interested in a pilot.")
        let cue = try XCTUnwrap(visible([line]).first)
        XCTAssertEqual(ReactionExtractor.events(in: [line]).map(\.id), [cue.id])
        XCTAssertTrue(visible([line,line]).isEmpty)
        var edit = cue
        edit.label = .curious
        edit.decision = .accepted
        edit.evidence = .reviewer
        XCTAssertEqual(visible([line], edits: [edit]), [edit])
        XCTAssertTrue(visible([line], at: 3.99, edits: [edit]).isEmpty)
        XCTAssertTrue(visible([turn(2, "Never mind.")], edits: [edit]).isEmpty)
        XCTAssertTrue(visible([line,line], edits: [edit]).isEmpty)
        var dismissal = edit
        dismissal.decision = .dismissed
        XCTAssertTrue(visible([line], edits: [edit,dismissal]).isEmpty)
        XCTAssertEqual(visible([line], edits: [dismissal,edit]), [edit])
        let manual = ReactionEvent(id:"note",start:8,end:9,label:.happy,topic:"demo",
                                   evidence:.reviewer,anchor:nil,decision:.accepted)
        XCTAssertEqual(visible([], edits:[manual]),[manual])
        XCTAssertTrue(visible([], at: 8.99, edits:[manual]).isEmpty)
        XCTAssertTrue(visible([line], at: .nan).isEmpty)
    }

    func testTransitionsRespectScopeAndDiscontinuities() {
        let p = turn(1,"I'm frustrated with pricing.")
        let c = turn(8,"I'm curious about pricing.")
        func changes(_ lines:[TranscriptLine]) -> Int {
            ReactionTimeline.transitions(in:visible(lines),lines:lines).count
        }
        XCTAssertEqual(changes([c,p]),1)
        XCTAssertEqual(changes([p,turn(8,"I'm interested in a pilot.")]),0)
        XCTAssertEqual(changes([p,turn(8,c.text,speaker:"Lee")]),0)
        XCTAssertEqual(changes([turn(1,p.text,speaker:""),turn(8,c.text,speaker:"")]),0)
        XCTAssertEqual(changes([p,turn(80,c.text)]),0)
        XCTAssertEqual(changes([p,turn(2,c.text)]),0)
        XCTAssertEqual(changes([p,turn(8,p.text)]),0)
        let lines = [p,c]
        XCTAssertTrue(ReactionTimeline.transitions(in:visible(lines),lines:lines,breaks:[5]).isEmpty)
        var tracked = visible(lines)
        guard tracked.count == 2 else { return XCTFail("missing cues") }
        tracked[0].track = 1
        tracked[1].track = 2
        XCTAssertTrue(ReactionTimeline.transitions(in:tracked,lines:lines).isEmpty)
    }
}
