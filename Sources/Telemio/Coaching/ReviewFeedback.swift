import Foundation

enum SalesFollowUp: String, Codable, CaseIterable, Identifiable, Sendable {
    case unknown = "Unspecified", planned = "Planned", waiting = "Waiting for reply"
    case completed = "Completed", paused = "On hold"
    var id: String { rawValue }
}

/// Append-only reviewer decisions. No old field values, suggested words or caption text.
struct SalesFeedback: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case corrected = "Corrected", confirmed = "Confirmed", removed = "Removed"
        case outcome = "Outcome", followUp = "Follow-up", marker = "Goal marker"
    }
    let kind: Kind
    let at: Date
    var slot: Int? = nil
    var outcome: SalesOutcome? = nil
    var followUp: SalesFollowUp? = nil
    var correction: GoalCorrection.Choice? = nil

    var label: String {
        [kind.rawValue, slot.map { $0 == 0 ? "next step" : "action \($0)" },
         outcome?.rawValue, followUp?.rawValue, correction?.rawValue].compactMap { $0 }.joined(separator: " · ")
    }
}

extension Review {
    var followUpStatus: SalesFollowUp {
        get { followUp ?? .unknown }
        set { followUp = newValue == .unknown ? nil : newValue }
    }

    var otherSteps: [SalesCommitment] {
        get { additionalActions ?? [] }
        set { additionalActions = newValue.isEmpty ? nil : newValue }
    }

    var steps: [SalesCommitment] { [commitment].compactMap { $0 } + otherSteps }
    var hasConflicts: Bool {
        steps.contains { $0.conflictingEvidence == true } || goalFeedback?.contains { $0.choice == .unresolved } == true
    }
    var readyToSave: Bool {
        steps.allSatisfy { $0.verified && !$0.action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Compare with the last committed review inside the archive lock. Keep the first
    /// confirmation distinct from an eventual outcome, even when both are saved at once.
    mutating func recordFeedback(from previous: Review?) {
        var events = previous?.feedback ?? []
        let now = updatedAt
        func record(_ item: SalesCommitment?, replacing old: SalesCommitment?, slot: Int) {
            guard let item, item.verified, !item.action.isEmpty else {
                if old != nil { events.append(.init(kind: .removed, at: now, slot: slot)) }
                return
            }
            guard old != item else { return }
            let suggested = item.history?.last
            if old != nil || suggested.map({ $0.owner != item.owner || $0.deadline != item.deadline || $0.stage != item.stage }) == true {
                events.append(.init(kind: .corrected, at: now, slot: slot))
            }
            events.append(.init(kind: .confirmed, at: now, slot: slot))
        }
        record(commitment, replacing: previous?.commitment, slot: 0)
        // Reserve exact matches before matching changed actions. Removing one action
        // must not create false corrections for all of its following siblings.
        var prior = (previous?.otherSteps ?? []).enumerated().map { ($0.offset, $0.element) }
        var changed: [(Int, SalesCommitment)] = []
        for (i, item) in otherSteps.enumerated() where item.verified && !item.action.isEmpty {
            if let match = prior.firstIndex(where: { $0.1 == item }) { prior.remove(at: match) }
            else { changed.append((i, item)) }
        }
        for (i, item) in changed {
            let index = prior.firstIndex { item.anchorKey != nil && $0.1.anchorKey == item.anchorKey }
                ?? prior.firstIndex { $0.0 == i }
            record(item, replacing: index.map { prior.remove(at: $0).1 }, slot: i + 1)
        }
        for (i, old) in prior { record(nil, replacing: old, slot: i + 1) }
        if salesOutcome != (previous?.salesOutcome ?? .unknown) {
            events.append(.init(kind: .outcome, at: now, outcome: salesOutcome))
        }
        if followUpStatus != (previous?.followUpStatus ?? .unknown) {
            events.append(.init(kind: .followUp, at: now, followUp: followUpStatus))
        }
        goalFeedback = GoalCorrection.applicable(goalFeedback ?? [], to: milestones)
        let oldMarkers = previous?.goalFeedback ?? []
        for change in goalFeedback ?? [] where !oldMarkers.contains(change) {
            events.append(.init(kind: .marker, at: now, correction: change.choice))
        }
        for old in oldMarkers where !(goalFeedback ?? []).contains(where: { $0.key == old.key }) {
            events.append(.init(kind: .marker, at: now, correction: .unreviewed))
        }
        feedback = events.isEmpty ? nil : events
    }
}

/// Human annotation of one exact marker. The original words stay in the
/// source and these decisions never modify a deal outcome or an action.
struct GoalCorrection: Codable, Equatable, Sendable {
    struct Key: Hashable, Codable, Sendable {
        let turn: SalesAnchor
        let original: String

        init?(_ marker: Milestone) {
            guard let anchor = marker.turn, anchor.start.isFinite, anchor.start >= 0,
                  anchor.end == marker.time, anchor.end > anchor.start else { return nil }
            turn = anchor
            original = marker.label
        }

        var choices: [Choice] {
            let split = ["Buyer stated a need", "Buyer expressed interest", "Buyer need or interest"]
            var all: [Choice] = [.unreviewed, .confirmed]
            if split.contains(original) {
                if original != "Buyer stated a need" { all.append(.need) }
                if original != "Buyer expressed interest" { all.append(.interest) }
            }
            return all + [.irrelevant, .unresolved]
        }
    }
    enum Choice: String, Codable, Sendable {
        case unreviewed = "Unreviewed"
        case confirmed = "Confirmed"
        case need = "Stated need"
        case interest = "Stated interest"
        case irrelevant = "Exclude marker"
        case unresolved = "Disputed"
    }
    let key: Key
    let choice: Choice

    /// A changed caption or duplicate anchor cannot inherit a correction.
    /// One picker changing its mind replaces, rather than accumulates, votes.
    static func applicable(_ entries: [Self], to markers: [Milestone]) -> [Self]? {
        guard !entries.isEmpty else { return nil }
        let keys = markers.compactMap(Key.init)
        let counts = Dictionary(grouping: keys, by: { $0 })
        var valid: [Key: Choice] = [:]
        for entry in entries where counts[entry.key]?.count == 1 && entry.key.choices.contains(entry.choice) {
            valid[entry.key] = entry.choice
        }
        let changes = keys.compactMap { key -> Self? in
            guard let choice = valid[key], choice != .unreviewed else { return nil }
            return Self(key: key, choice: choice)
        }
        return changes.isEmpty ? nil : changes
    }

    /// Used only on the comparison copy. Keep observed milestones immutable
    /// so a reviewer can undo a correction or inspect the original proposal.
    static func reviewed(_ markers: [Milestone], with corrections: [Self]?) -> [Milestone] {
        guard let corrections = applicable(corrections ?? [], to: markers) else { return markers }
        let choices = Dictionary(uniqueKeysWithValues: corrections.map { ($0.key, $0.choice) })
        return markers.compactMap { original -> Milestone? in
            guard let key = Key(original), let choice = choices[key] else { return original }
            switch choice {
            case .irrelevant: return nil
            case .need, .interest:
                return Milestone(time: original.time,
                                 label: choice == .need ? "Buyer stated a need" : "Buyer expressed interest",
                                 evidence: "", level: 1, turn: original.turn)
            case .unreviewed, .confirmed, .unresolved: return original
            }
        }
    }
}
