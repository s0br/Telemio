import XCTest
@testable import Telemio

final class ReviewFeedbackTests: XCTestCase {
    private func row(_ index: Int, _ outcome: SalesOutcome) -> Review {
        let when = Date(timeIntervalSince1970: Double(index * 86400))
        var item = Review(sourceID: "file:v2:" + SourceIdentity.digest("media\(index)"), title: "Call",
                          goal: "Budget", updatedAt: when, milestones: [
                            Milestone(time: 1, label: "Buyer stated a budget", evidence: "private quote", level: 2),
                            Milestone(time: 2, label: "Buyer decision", evidence: "private reply", level: 3)
                          ], firstSavedAt: when)
        item.salesOutcome = outcome
        return item
    }

    func testCorrectionsAreSeparateFromConfirmationFollowUpAndResult() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ReviewStore(directory: dir)
        var item = row(1, .unknown)
        item.agreed = false
        item.commitment = SalesCommitment(action: "Schedule meeting", verified: true)
        item.otherSteps = [SalesCommitment(action: "Send report", verified: true),
                           SalesCommitment(action: "Email timeline", verified: true)]
        item.followUpStatus = .waiting
        try store.save(item)
        var saved = try XCTUnwrap(store.history().first)
        let firstDate = saved.firstSavedAt
        XCTAssertEqual(saved.feedback?.map(\.kind), [.confirmed, .confirmed, .confirmed, .followUp])
        XCTAssertEqual(saved.feedback?.map(\.label), [
            "Confirmed · next step", "Confirmed · action 1", "Confirmed · action 2", "Follow-up · Waiting for reply"
        ])
        XCTAssertEqual(saved.salesOutcome, .unknown)
        saved.otherSteps[0].verified = false
        XCTAssertFalse(saved.readyToSave)
        saved.otherSteps[0].owner = "Ari"
        saved.otherSteps[0].conflictingEvidence = true
        saved.otherSteps[0].verified = true
        XCTAssertTrue(saved.readyToSave)
        saved.salesOutcome = .won
        try store.save(saved)
        try store.save(saved)
        saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.feedback?.suffix(3).map(\.kind), [.corrected, .confirmed, .outcome])
        XCTAssertEqual(saved.feedback?.count, 7)
        XCTAssertEqual(saved.agreed, false)
        XCTAssertEqual(saved.followUpStatus, .waiting)
        XCTAssertTrue(saved.hasConflicts)
        XCTAssertTrue(OutcomeComparison([saved]).closed.isEmpty)
        saved.otherSteps.removeFirst()
        saved.salesOutcome = .lost
        saved.followUpStatus = .completed
        try store.save(saved)
        saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.feedback?.compactMap(\.outcome), [.won, .lost])
        XCTAssertEqual(saved.feedback?.suffix(3).map(\.kind), [.removed, .outcome, .followUp])
        XCTAssertEqual(saved.firstSavedAt, firstDate)
        XCTAssertFalse(saved.hasConflicts)
        let raw = try String(contentsOf: dir.appendingPathComponent("reviews.json"), encoding: .utf8)
        XCTAssertFalse(raw.contains("private quote"))
        XCTAssertFalse(raw.contains("private reply"))
    }

    func testVerifiedDigestDeduplicationPreservesFirstWindowAndUnknowns() {
        let original = row(1, .won)
        var alias = row(2, .lost)
        alias.sourceID = "meetings:v2:" + SourceIdentity.digest("service") + ":A:" + original.id.suffix(64)
        var old = row(3, .won)
        old.sourceID = "file:" + SourceIdentity.digest("old path")
        var missing = row(4, .lost)
        missing.milestones = []
        let report = OutcomeComparison([original, alias, alias, old, missing, row(5, .unknown)])
        XCTAssertEqual(report.duplicates, 2)
        XCTAssertEqual(report.excluded, 1)
        XCTAssertEqual(report.closed.count, 1)
        XCTAssertEqual(report.closed.first?.firstSavedAt, original.firstSavedAt)
        XCTAssertEqual(report.closed.first?.salesOutcome, .lost)
        XCTAssertTrue(report.summary.contains("Unknown 1"))
        XCTAssertTrue(report.summary.contains("1/2 closed"))
        alias.updatedAt = original.updatedAt
        let conflicting = OutcomeComparison([alias, original])
        XCTAssertEqual(conflicting.disputed, 1)
        XCTAssertTrue(conflicting.closed.isEmpty)
        XCTAssertEqual(conflicting.rows.first?.salesOutcome, .unknown)
    }

    func testHoldoutUsesFirstSaveNotEditsAndNoSameTurnLeakage() {
        var reviews = (0..<18).map { row($0, $0.isMultiple(of: 2) ? .won : .lost) }
        for i in reviews.indices {
            reviews[i].updatedAt = Date(timeIntervalSince1970: Double(1000 - i))
            if i >= 12 {
                reviews[i].milestones[0] = Milestone(time: 2, label: "Buyer stated a budget", evidence: "", level: 2)
            }
        }
        let report = OutcomeComparison(reviews.reversed()).summary
        XCTAssertTrue(report.contains("Earlier\nBudget  6/6 won · 6/6 lost"))
        XCTAssertTrue(report.contains("Latest third\nBudget  0/3 won · 0/3 lost"))
        XCTAssertTrue(report.contains(reviews[12].firstSavedAt!.formatted()))
        XCTAssertTrue(report.contains("Descriptive only"))
    }

    func testSparseBiasedAndTiedWindowsCannotBeReportedAsHoldout() {
        let sparse = OutcomeComparison([row(0, .won), row(1, .lost)]).summary
        XCTAssertTrue(sparse.contains("at least 3 wins"))
        XCTAssertFalse(sparse.contains("Budget  "))
        var rows = (0..<18).map { row($0, $0 < 6 ? .won : .lost) }
        let biased = OutcomeComparison(rows).summary
        XCTAssertTrue(biased.contains("Holdout unavailable"))
        XCTAssertTrue(biased.contains("0 wins / 6 losses"))
        XCTAssertTrue(biased.contains("(pooled)"))
        for i in rows.indices {
            rows[i].salesOutcome = i.isMultiple(of: 2) ? .won : .lost
            rows[i].firstSavedAt = Date(timeIntervalSince1970: 1)
        }
        XCTAssertTrue(OutcomeComparison(rows).summary.contains("Holdout unavailable"))
    }
}
