import Foundation

/// Aggregate only. A shared content digest does not authorize opening a different source.
struct OutcomeComparison {
    let rows: [Review]
    let closed: [Review]
    let excluded: Int
    let duplicates: Int
    let disputed: Int

    static func key(_ row: Review) -> String? {
        let id = row.sourceID
        if id.hasPrefix("file:") || id.hasPrefix("meetings:") {
            guard (id.hasPrefix("file:v2:") && id.count == 72) || SourceIdentity.remoteID(id) != nil,
                  id.suffix(64).allSatisfy(\.isHexDigit) else { return nil }
            return "media:" + id.suffix(64).lowercased()
        }
        guard id.hasPrefix("live:"), UUID(uuidString: String(id.dropFirst(5))) != nil else { return nil }
        return id
    }

    init(_ reviews: [Review]) {
        let relevant = reviews.filter {
            !$0.goal.isEmpty || $0.salesOutcome != .unknown || $0.agreed != nil ||
                $0.followUpStatus != .unknown || !$0.steps.isEmpty
        }
        let groups = Dictionary(grouping: relevant, by: Self.key)
        excluded = groups[nil]?.count ?? 0
        var selected: [Review] = []
        var disputes = 0
        for (key, group) in groups where key != nil {
            guard var row = group.max(by: { $0.updatedAt < $1.updatedAt }) else { continue }
            row.firstSavedAt = group.map { $0.firstSavedAt ?? $0.updatedAt }.min()
            let latest = group.filter { $0.updatedAt == row.updatedAt }
            if latest.contains(where: {
                $0.salesOutcome != row.salesOutcome || $0.hasConflicts != row.hasConflicts ||
                    $0.milestones != row.milestones || $0.goalFeedback != row.goalFeedback
            }) {
                row.salesOutcome = .unknown
                row.agreed = nil
                disputes += 1
            }
            if latest.contains(where: { $0.agreed != row.agreed }) { row.agreed = nil }
            row.milestones = GoalCorrection.reviewed(row.milestones, with: row.goalFeedback)
                .filter { $0.time.isFinite && $0.time >= 0 && (0...4).contains($0.level) }
            selected.append(row)
        }
        rows = selected
        duplicates = relevant.count - excluded - selected.count
        disputed = disputes
        closed = selected.filter {
            ($0.salesOutcome == .won || $0.salesOutcome == .lost) && !$0.milestones.isEmpty && !$0.hasConflicts
        }.sorted { Self.date($0) < Self.date($1) }
    }

    private static func date(_ row: Review) -> Date { row.firstSavedAt ?? row.updatedAt }

    private static func counts(_ sample: ArraySlice<Review>) -> (won: Int, lost: Int) {
        let won = sample.filter { $0.salesOutcome == .won }.count
        return (won, sample.count - won)
    }

    private static func window(_ sample: ArraySlice<Review>) -> String {
        guard let first = sample.first, let last = sample.last else { return "No eligible meetings" }
        let c = counts(sample)
        return "\(date(first).formatted()) – \(date(last).formatted()) · \(c.won) wins / \(c.lost) losses"
    }

    private static func block(_ sample: ArraySlice<Review>) -> String? {
        let totals = counts(sample)
        guard totals.won >= 3, totals.lost >= 3 else { return nil }
        let indicators: [(String, Set<String>)] = [
            ("Budget", ["Buyer stated a budget"]), ("Pilot request", ["Pilot requested"]),
            ("Objection", ["Budget objection", "Buyer raised a concern"]),
            ("Stated need", ["Buyer stated a need"]), ("Stated interest", ["Buyer expressed interest"])
        ]
        return indicators.map { title, labels in
            // Earlier releases grouped these two observations together.
            // Their absence of a split label is unknown, never a negative.
            let eligible = sample.filter { row in
                !title.hasPrefix("Stated ") || !row.milestones.contains { $0.label == "Buyer need or interest" }
            }
            let denominator = counts(eligible[...])
            guard denominator.won >= 3, denominator.lost >= 3 else {
                return "\(title)  insufficient split labels · \(denominator.won) won · \(denominator.lost) lost"
            }
            let matches = eligible.filter { row in
                let cutoff = row.milestones.filter { $0.level >= 3 }.map(\.time).min() ?? .infinity
                return row.milestones.prefix { $0.level < 3 }.contains {
                    $0.time >= 0 && $0.time < cutoff && labels.contains($0.label)
                }
            }
            let hit = counts(matches[...])
            return "\(title)  \(hit.won)/\(denominator.won) won · \(hit.lost)/\(denominator.lost) lost"
        }.joined(separator: "\n") + "\n" + window(sample)
    }

    var summary: String {
        let grouped = Dictionary(grouping: rows, by: \.salesOutcome)
        let counts = SalesOutcome.allCases.map { "\($0.rawValue) \(grouped[$0]?.count ?? 0)" }
        let resolved = (grouped[.won]?.count ?? 0) + (grouped[.lost]?.count ?? 0)
        var text = counts.joined(separator: "  ·  ")
        text += "\n\(rows.count) distinct · \(duplicates) duplicates · \(excluded) unlinked · \(disputed) disputed"
        text += "\n\(closed.count)/\(resolved) closed meetings with markers and no flagged conflicts."
        let resolvedRows = rows.filter { $0.salesOutcome == .won || $0.salesOutcome == .lost }
        let conflicts = resolvedRows.filter(\.hasConflicts).count
        let missing = resolvedRows.filter { !$0.hasConflicts && $0.milestones.isEmpty }.count
        let ignored = rows.reduce(0) { $0 + ($1.goalFeedback?.filter { $0.choice == .irrelevant }.count ?? 0) }
        text += "\nExcluded from closed comparison · \(conflicts) conflicts · \(missing) without markers · \(rows.count - resolved) still open or unknown."
        text += "\nReviewer exclusions · \(ignored) marker\(ignored == 1 ? "" : "s"). Legacy combined labels stay out of need and interest comparisons."
        text += "\nDescriptive only · before a decision or action · grouped by first save."
        let split = closed.count * 2 / 3
        let earlier = closed[..<split], later = closed[split...]
        if let first = Self.block(earlier), let last = Self.block(later),
           Self.date(closed[split - 1]) < Self.date(closed[split]) {
            text += "\nEarlier\n\(first)\nLatest third\n\(last)"
        } else {
            text += "\nHoldout unavailable. Each non-overlapping window needs at least 3 wins and 3 losses."
            if let pooled = Self.block(closed[...]) {
                text += "\nAll eligible meetings (pooled)\n\(pooled)\nLatest third · " + Self.window(later)
            } else { text += "\n" + Self.window(closed[...]) }
        }
        return text
    }
}
