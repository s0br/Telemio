import XCTest
@testable import Telemio

final class PlanC3Tests: XCTestCase {
    private func line(_ end: Int, _ speaker: String, _ text: String) -> TranscriptLine {
        TranscriptLine(start: Double(end) - 1, end: Double(end), speaker: speaker, text: text)
    }

    private func read(_ lines: [TranscriptLine], at time: Double = .infinity) -> CoachSnapshot {
        MeetingCoach.snapshot(lines: lines, at: time, goal: "Agree a next step", mySpeaker: "Lee",
                              buyers: ["Ari", "Mo"])
    }

    private func row(_ snapshot: CoachSnapshot) -> Review {
        Review(sourceID: "file:v2:" + SourceIdentity.digest("source"), title: "Private meeting",
               goal: "Agree a next step", notes: "Private notes", milestones: snapshot.milestones)
    }

    func testExactNeedAndInterestRequireDirectBuyerWords() throws {
        let lines = [
            line(1, "Lee", "We need simpler routing."),
            line(2, "Ari", "We need faster reviews."),
            line(3, "Ari", "I'm interested in the integration."),
            line(4, "Mo", "Maybe we're interested."),
            line(5, "Ari", "Are we interested in that?"),
            line(6, "Observer", "I need the quote."),
            line(7, "Mo", "We need a faster process and we're interested in the API.")
        ]
        let reading = read(lines)
        XCTAssertEqual(reading.milestones.map(\.label), [
            "Buyer stated a need", "Buyer expressed interest", "Buyer stated a need", "Buyer expressed interest"
        ])
        XCTAssertEqual(reading.milestones.compactMap { $0.turn?.resolve(in: lines) },
                       [lines[1], lines[2], lines[6], lines[6]])
        XCTAssertEqual(reading.status, "Next step open")
        XCTAssertNil(reading.commitment)
        XCTAssertTrue(reading.actions.isEmpty)
        XCTAssertTrue(read(lines, at: 1.99).milestones.isEmpty)
        XCTAssertEqual(read(lines, at: 2.99).milestones.count, 1)
        XCTAssertFalse(read([line(1, "Mo", "We are not interested.")]).milestones.contains { $0.level > 0 })
    }

    func testEveryTurnReplaysInBothDirectionsWithConflictingBuyersAndMultipleActions() throws {
        let lines = [
            line(1, "Lee", "Can we meet Friday at 10?"),
            line(2, "Ari", "Yes, that works for us."),
            line(3, "Ari", "Actually, make that Monday at 11."),
            line(4, "Lee", "Yes, that works."),
            line(5, "Mo", "No."),
            line(6, "Observer", "I'll send the invite on Friday."),
            line(7, "Ari", "I'll call my dentist tomorrow."),
            line(8, "Ari", "I'll schedule the pilot when I return from a Monday trip."),
            line(9, "Mo", "I'll send the quote by Tuesday and I'll review the NDA on Thursday."),
            line(10, "Mo", "I can't send the quote.")
        ]
        let counts = [0, 1, 1, 1, 1, 1, 1, 1, 2, 4, 4]
        for i in Array(counts.indices) + Array(counts.indices.reversed()) {
            let result = read(lines, at: Double(i))
            let prefix = read(Array(lines.prefix(i)))
            XCTAssertEqual(result.actions.count, counts[i], "At turn \(i)")
            XCTAssertEqual(result.actions, prefix.actions)
            XCTAssertEqual(result.milestones, prefix.milestones)
            XCTAssertTrue(result.actions.flatMap(\.evidence).allSatisfy { $0.end <= Double(i) })
            XCTAssertTrue(result.milestones.allSatisfy { $0.turn?.end == $0.time && $0.time <= Double(i) })
        }
        XCTAssertEqual(read(lines, at: 1).commitment?.stage, .proposed)
        XCTAssertEqual(read(lines, at: 2).commitment?.stage, .accepted)
        XCTAssertEqual(read(lines, at: 3).commitment?.stage, .proposed)
        XCTAssertEqual(read(lines, at: 4).commitment?.deadline, "Monday at 11")
        let steps = read(lines).actions
        XCTAssertEqual(steps.map(\.stage), [.accepted, .accepted, .declined, .accepted])
        XCTAssertEqual(steps.map(\.owner), ["Both sides", "Ari", "", "Mo"])
        XCTAssertEqual(steps.map(\.deadline), ["Monday at 11", "", "", "Thursday"])
        guard steps.count == 4 else { return }
        XCTAssertEqual(steps[0].conflictingEvidence, true)
        XCTAssertEqual(steps[0].disputedTurns, [SalesAnchor(lines[4])])
        XCTAssertEqual(steps[0].evidence.compactMap { $0.resolve(in: lines) }, Array(lines.prefix(4)))
        XCTAssertTrue(steps[1].missingStep?.contains("deadline") == true)
        XCTAssertNotEqual(steps[2].anchorKey, steps[3].anchorKey)
        XCTAssertEqual(steps[2].history?.map(\.kind), [.acceptance, .withdrawal])
        XCTAssertEqual(steps[3].evidence, [SalesAnchor(lines[8])])
    }

    func testCorrectionPersistsWithoutWordsAndOnlyAffectsComparison() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ReviewStore(directory: dir)
        let lines = [line(1, "Ari", "We need faster reviews."), line(2, "Ari", "I'm interested in the API.")]
        let initial = read(lines)
        var review = row(initial)
        XCTAssertEqual(initial.milestones.count, 2)
        guard initial.milestones.count == 2 else { return }
        let first = try XCTUnwrap(GoalCorrection.Key(initial.milestones[0]))
        let second = try XCTUnwrap(GoalCorrection.Key(initial.milestones[1]))
        review.goalFeedback = [.init(key: first, choice: .irrelevant), .init(key: second, choice: .need)]
        review.salesOutcome = .won
        try store.save(review)
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.feedback?.compactMap(\.correction), [.irrelevant, .need])
        XCTAssertEqual(saved.milestones.last?.turn?.resolve(in: lines), lines.last)
        XCTAssertTrue(saved.milestones.allSatisfy { $0.evidence.isEmpty })
        XCTAssertEqual(saved.milestones.map(\.label), initial.milestones.map(\.label))
        XCTAssertEqual(saved.salesOutcome, .won)
        XCTAssertNil(saved.agreed)
        let report = OutcomeComparison([saved])
        XCTAssertEqual(report.closed.first?.milestones.map(\.label), ["Buyer stated a need"])
        XCTAssertTrue(report.summary.contains("1 marker"))
        var disputed = saved
        disputed.goalFeedback = [.init(key: first, choice: .unresolved)]
        XCTAssertTrue(OutcomeComparison([disputed]).closed.isEmpty)
        XCTAssertEqual(OutcomeComparison([disputed]).rows.first?.salesOutcome, .won)
        let changed = read([line(1, "Ari", "We need secure reviews.")])
        XCTAssertNil(GoalCorrection.applicable(saved.goalFeedback ?? [], to: changed.milestones))
        let json = try String(contentsOf: dir.appendingPathComponent("reviews.json"), encoding: .utf8)
        for line in lines { XCTAssertFalse(json.contains(line.text)) }
    }

    func testReviewedExportHasStableKeysAndNeverContainsUnconfirmedActionsOrTranscript() throws {
        let lines = [line(1, "Ari", "I'll send the quote by Tuesday and review the NDA on Thursday.")]
        let snapshot = read(lines)
        var review = row(snapshot)
        let steps = snapshot.actions
        XCTAssertEqual(steps.count, 2)
        guard steps.count == 2 else { return }
        review.otherSteps = steps
        XCTAssertTrue(FollowUpExport(review: review, lines: lines).items.isEmpty)
        var a = steps[0], b = steps[1]
        a.verified = true
        b.verified = true
        review.commitment = a
        review.otherSteps = [a, b, SalesCommitment(stage: .proposed, action: "Draft", verified: true)]
        let export = FollowUpExport(review: review, lines: lines)
        XCTAssertEqual(export.items.count, 2)
        XCTAssertEqual(Set(export.items.map(\.deduplicationKey)).count, 2)
        XCTAssertEqual(export.excluded, 2)
        let json = String(decoding: try export.json(), as: UTF8.self)
        for forbidden in [review.sourceID, review.title, review.notes, lines[0].text, "Draft", "evidence", "history"] {
            XCTAssertFalse(json.contains(forbidden))
        }
        XCTAssertTrue(FollowUpExport(review: review, lines: []).items.isEmpty)
        XCTAssertTrue(FollowUpExport(review: review, lines: lines + lines).items.isEmpty)
        review.sourceID = "meetings:v2:" + SourceIdentity.digest("local") + ":call:" + review.sourceID.suffix(64)
        review.otherSteps = [b]
        review.commitment?.deadline = "Wednesday"
        let corrected = FollowUpExport(review: review, lines: lines)
        XCTAssertEqual(corrected.items.map(\.deduplicationKey), export.items.map(\.deduplicationKey))
        review.otherSteps.append(a)
        XCTAssertEqual(FollowUpExport(review: review, lines: lines).items.map(\.action), [b.action])
        review.commitment?.conflictingEvidence = true
        XCTAssertTrue(FollowUpExport(review: review, lines: lines).items.isEmpty)
    }

    func testManualAcceptedStepRequiresOwnerAndUnambiguousDate() throws {
        var review = row(CoachSnapshot())
        review.commitment = SalesCommitment(stage: .accepted, action: "Review architecture", owner: "",
                                            deadline: "Friday", verified: true)
        XCTAssertTrue(FollowUpExport(review: review, lines: []).items.isEmpty)
        review.commitment?.owner = "Lee"
        let first = try XCTUnwrap(FollowUpExport(review: review, lines: []).items.first)
        review.commitment?.deadline = "Monday"
        XCTAssertEqual(FollowUpExport(review: review, lines: []).items.first?.deduplicationKey, first.deduplicationKey)
        review.commitment?.calendarDeadline = .init(instant: nil, timeZoneID: "America/Chicago", ambiguous: true)
        XCTAssertTrue(FollowUpExport(review: review, lines: []).items.isEmpty)
    }

    @MainActor
    func testReactionEditsCannotChangeGoalsIntentOrOutcomeAndGoalsCanBeDisabled() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Example")
        session.appendLiveTranscript([line(3, "", "Latest speech")])
        session.lines = [line(1, "Buyer", "We need faster reviews."), line(2, "Buyer", "I'll send the quote on Monday.")]
        session.goal = "Review next season"
        let original = session.coach
        XCTAssertEqual(original.status, "Goal unconfirmed")
        XCTAssertEqual(original.actions.count, 1)
        session.annotateReaction(.interested, topic: "unrelated", track: nil)
        XCTAssertTrue(session.hasParticipantChanges)
        session.annotateReaction(.frustrated, topic: "unrelated", track: nil)
        XCTAssertEqual(session.coach.milestones, original.milestones)
        XCTAssertEqual(session.coach.actions, original.actions)
        XCTAssertEqual(session.coach.status, original.status)
        XCTAssertEqual(session.salesOutcome, .unknown)
        XCTAssertNil(session.agreed)
        session.goalsEnabled = false
        XCTAssertTrue(session.coach.milestones.isEmpty)
        XCTAssertTrue(session.coach.actions.isEmpty)
        session.goalsEnabled = true
        XCTAssertEqual(session.coach.actions, original.actions)
    }
}

extension PlanC3Tests {
    @MainActor
    func testSaveReopenAndNotesOnlySavePreserveExactMarkerFeedback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ReviewStore(directory: directory)
        let lines = [line(1, "Ari", "We need a quicker handoff.")]
        let clip = Recording(title: "Call", url: directory.appendingPathComponent("example.mov"),
                             transcript: lines, sourceID: "example")
        let desk = Session(store: store)
        defer { desk.shutdown() }
        desk.load(clip)
        desk.duration = 2
        desk.me = "Lee"
        desk.buyers = ["Ari"]
        let marker = try XCTUnwrap(desk.reviewedSnapshot.milestones.first)
        let key = try XCTUnwrap(GoalCorrection.Key(marker))
        let feedback = [GoalCorrection(key: key, choice: .irrelevant)]
        desk.goalFeedback = feedback
        desk.save()
        let next = Session(store: store)
        defer { next.shutdown() }
        next.load(clip)
        XCTAssertEqual(next.goalFeedback, feedback)
        next.goalsEnabled = false
        next.note = "Listen again"
        next.save()
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.goalFeedback, feedback)
        XCTAssertEqual(saved.milestones.first?.turn?.resolve(in: lines), lines.first)
        XCTAssertEqual(saved.notes, "Listen again")
        XCTAssertEqual(saved.feedback?.compactMap(\.correction), [.irrelevant])
        next.closeSource()
        XCTAssertTrue(next.goalFeedback.isEmpty)
    }

    @MainActor
    func testDeleteOpenReviewThenSaveCannotResurrectAnnotations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ReviewStore(directory: directory)
        let clip = Recording(title: "Call", url: directory.appendingPathComponent("example.mov"),
                             transcript: [line(1, "Ari", "We need a quicker handoff.")], sourceID: "example")
        let desk = Session(store: store)
        defer { desk.shutdown() }
        desk.load(clip)
        desk.duration = 2
        desk.goalsEnabled = true
        desk.me = "Lee"
        desk.buyers = ["Ari"]
        let marker = try XCTUnwrap(desk.reviewedSnapshot.milestones.first)
        desk.goalFeedback = [.init(key: try XCTUnwrap(GoalCorrection.Key(marker)), choice: .irrelevant)]
        desk.note = "Do not keep"
        desk.salesOutcome = .won
        desk.agreed = true
        desk.bookmark()
        desk.save()
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.bookmarks?.count, 1)
        XCTAssertEqual(saved.goalFeedback?.count, 1)
        desk.addDecision()
        desk.reviewToEdit = saved
        let other = Review(sourceID: "other", title: "Another")
        try store.save(other)
        desk.deleteReview(other.id)
        XCTAssertEqual(desk.note, "Do not keep")
        XCTAssertEqual(desk.additionalDecisions.count, 1)
        XCTAssertNotNil(desk.reviewToEdit)
        desk.deleteReview(saved.id)
        XCTAssertNil(desk.reviewToEdit)
        XCTAssertTrue(try store.history().isEmpty)
        desk.choose(.notebook)
        XCTAssertTrue(desk.note.isEmpty)
        XCTAssertTrue(desk.marks.isEmpty)
        XCTAssertTrue(desk.goalFeedback.isEmpty)
        XCTAssertTrue(desk.additionalDecisions.isEmpty)
        XCTAssertEqual(desk.lines.count, 1)
        desk.save()
        let fresh = try XCTUnwrap(store.history().first)
        XCTAssertTrue(fresh.notes.isEmpty)
        XCTAssertNil(fresh.agreed)
        XCTAssertEqual(fresh.salesOutcome, .unknown)
        XCTAssertNil(fresh.bookmarks)
        XCTAssertTrue(fresh.goalFeedback?.isEmpty ?? true)
        XCTAssertTrue(fresh.additionalActions?.isEmpty ?? true)
        XCTAssertNil(fresh.commitment)
    }
}
