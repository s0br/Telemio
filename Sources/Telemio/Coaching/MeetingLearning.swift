import Foundation

/// Utility is explicitly rated, even on calls without a final sales outcome.
/// One meeting gets at most one vote per kind. Opposing votes stay mixed.
extension MeetingLearning {
    struct Sample: Identifiable, Sendable {
        let row: Review
        let ratings: [CoachFeedback]
        var id: String { row.id }
    }

    struct Feedback: Identifiable, Sendable {
        let kind: SalesIntelligence.Kind
        let samples: [Sample]
        var id: String { kind.rawValue }
        var helpful: Int { samples.filter { $0.ratings.allSatisfy(\.helpful) }.count }
        var unhelpful: Int { samples.filter { $0.ratings.allSatisfy { !$0.helpful } }.count }
        var mixed: Int { samples.count - helpful - unhelpful }
    }

    static func utility(_ rows: [Review]) -> [Feedback] {
        var groups: [SalesIntelligence.Kind: [Sample]] = [:]
        for row in rows {
            let valid = (row.coachingFeedback ?? []).filter { vote in
                guard vote.time.isFinite && vote.time >= 0 else { return false }
                guard let anchor = vote.anchor else { return true }
                return anchor.start.isFinite && anchor.start >= 0 &&
                    anchor.start < anchor.end && anchor.end == vote.time
            }
            for (kind, values) in Dictionary(grouping: valid, by: \.kind) {
                let votes = values.sorted { $0.time < $1.time }
                groups[kind, default: []].append(Sample(row: row, ratings: votes))
            }
        }
        return groups.map { Feedback(kind: $0, samples: $1) }.sorted {
            if $0.samples.count != $1.samples.count { return $0.samples.count > $1.samples.count }
            return $0.id < $1.id
        }
    }
}

extension MeetingLearning.Topic {
    var title: String {
        switch self {
        case .objection: "Any objection"
        case .budget: "Budget objection"
        case .concern: "Other concern"
        case .pricingQuestion: "Pricing question"
        case .pilot: "Pilot request"
        case .need: "Stated need"
        case .interest: "Stated interest"
        }
    }
}

/// Compare only saved choices. Absence of a confirmed marker is missing evidence.
/// Grouping by media is for counting only. Examples retain the original source ID.
struct MeetingLearning: Sendable {
    enum Topic: String, CaseIterable, Sendable {
        case objection, budget, concern, pricingQuestion, pilot, need, interest

        func includes(_ label: String) -> Bool {
            switch self {
            case .objection: label == "Budget objection" || label == "Buyer raised a concern"
            case .budget: label == "Budget objection"
            case .concern: label == "Buyer raised a concern"
            case .pricingQuestion: label == "Pricing question"
            case .pilot: label == "Pilot requested"
            case .need: label == "Buyer stated a need"
            case .interest: label == "Buyer expressed interest"
            }
        }
    }
    struct Example: Identifiable, Sendable {
        let row: Review
        let cue: Milestone
        let response: Milestone?
        let corrections: Int
        var id: String { row.id }
    }
    struct Count {
        let wins: Int
        let losses: Int
    }
    private(set) var examples: [Example] = []
    private(set) var goals: [String] = []
    private(set) var feedback: [Feedback] = []
    private(set) var closed = 0, conflicts = 0, unlinked = 0, duplicates = 0
    private(set) var disputed = 0, unknown = 0, unreviewed = 0

    private static func equivalent(_ a: Review, _ b: Review) -> Bool {
        a.goal == b.goal && a.criterion == b.criterion && a.salesOutcome == b.salesOutcome &&
        a.agreed == b.agreed && a.followUpStatus == b.followUpStatus &&
        a.milestones == b.milestones && a.goalFeedback == b.goalFeedback &&
        a.feedback == b.feedback && a.hasConflicts == b.hasConflicts &&
        a.coachingFeedback == b.coachingFeedback && a.evidenceTrack == b.evidenceTrack
    }

    init(_ history: [Review], topic: Topic, goal: String? = nil) {
        var selected: [Review] = []
        var goalsSeen = Set<String>()
        for (key, group) in Dictionary(grouping: history, by: OutcomeComparison.key) {
            guard !Task.isCancelled else { return }
            guard key != nil else { unlinked += group.count; continue }
            duplicates += group.count - 1
            guard let latest = group.map(\.updatedAt).max() else { continue }
            let last = group.filter { $0.updatedAt == latest }
            guard let row = last.min(by: { $0.id < $1.id }),
                  last.allSatisfy({ Self.equivalent($0, row) }) else {
                disputed += 1
                continue
            }
            if !row.goal.isEmpty { goalsSeen.insert(row.goal) }
            guard goal == nil || row.goal == goal else { continue }
            guard !row.hasConflicts else { conflicts += 1; continue }
            selected.append(row)
        }
        goals = goalsSeen.sorted()
        selected.sort { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
        feedback = Self.utility(selected)
        for row in selected {
            guard !Task.isCancelled else { return }
            guard row.salesOutcome == .won || row.salesOutcome == .lost else { unknown += 1; continue }
            closed += 1
            let marks = row.milestones
            guard !marks.isEmpty, marks.allSatisfy({ $0.time.isFinite && $0.time >= 0 && (0...4).contains($0.level) })
            else { continue }
            let valid = GoalCorrection.applicable(row.goalFeedback ?? [], to: marks) ?? []
            let approved = Dictionary(uniqueKeysWithValues: valid.map { ($0.key, $0.choice) })
            let cutoff = marks.lazy.filter { $0.level >= 3 }.map(\.time).min() ?? .infinity
            var first: Milestone?
            var pending = false
            for marker in marks where marker.time < cutoff {
                guard let key = GoalCorrection.Key(marker) else { continue }
                let label: String
                switch approved[key] {
                case .need: label = "Buyer stated a need"
                case .interest: label = "Buyer expressed interest"
                case .confirmed: label = marker.label
                case .irrelevant, .unresolved: continue
                case nil, .unreviewed:
                    if topic.includes(marker.label) { pending = true }
                    continue
                }
                guard topic.includes(label), marker.time < (first?.time ?? .infinity) else { continue }
                first = Milestone(time: marker.time, label: label, evidence: "", level: marker.level, turn: marker.turn)
            }
            guard let cue = first else {
                if pending { unreviewed += 1 }
                continue
            }
            let edits = valid.filter { [.need, .interest, .irrelevant].contains($0.choice) }.count
            let actions = row.feedback?.filter { $0.kind == .corrected }.count ?? 0
            let reply = Self.nextProposal(after: cue, markers: marks, approved: approved)
            examples.append(Example(row: row, cue: cue, response: reply, corrections: edits + actions))
        }
    }

    func count(where predicate: (Example) -> Bool) -> Count {
        let matches = examples.filter(predicate)
        let wins = matches.filter { $0.row.salesOutcome == .won }.count
        return Count(wins: wins, losses: matches.count - wins)
    }

    /// Markers are unsorted and timed to caption ends. Link only the next unique marker,
    /// never a later proposal past an intervening observation or overlapping speech.
    private static func nextProposal(after cue: Milestone, markers: [Milestone],
                                     approved: [GoalCorrection.Key: GoalCorrection.Choice]) -> Milestone? {
        guard let source = cue.turn, cue.time.isFinite, source.end == cue.time else { return nil }
        var next: Milestone?, sawCue = false, tied = false
        for marker in markers {
            guard marker.time.isFinite, marker.time >= 0 else { return nil }
            if marker.turn != nil, GoalCorrection.Key(marker) == nil { return nil }
            if marker.time < cue.time {
                if marker.level >= 3 { return nil }
            } else if marker.time == cue.time {
                // A reviewer can correct the label without changing the original anchor.
                guard !sawCue, marker.level == cue.level, marker.turn == source else { return nil }
                sawCue = true
            } else if let best = next {
                if marker.time < best.time {
                    next = marker
                    tied = false
                } else if marker.time == best.time { tied = true }
            } else { next = marker }
        }
        guard sawCue, !tied, let proposal = next, proposal.time - cue.time <= 60,
              proposal.level == 2, proposal.label == "Seller proposed a step",
              let key = GoalCorrection.Key(proposal), key.turn.start >= cue.time,
              approved[key] == .confirmed else { return nil }
        func overlaps(_ a: SalesAnchor, _ b: SalesAnchor) -> Bool {
            a != b && a.start < b.end && b.start < a.end
        }
        for marker in markers {
            guard let turn = marker.turn else { continue }
            if overlaps(turn, source) || overlaps(turn, key.turn) { return nil }
        }
        return proposal
    }
}
