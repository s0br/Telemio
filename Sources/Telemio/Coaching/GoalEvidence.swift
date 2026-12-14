import Foundation

/// The time stamp and digest identify the exact utterance without copying its text.
struct SalesRevision: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case proposal, acceptance, qualification, counteroffer, decline, withdrawal, correction
    }
    let kind: Kind
    let turn: SalesAnchor
    let stage: SalesStage
    let owner: String
    let deadline: String
}

/// The original deadline always stays in SalesCommitment.deadline. Only a reviewer
/// can supply a calendar origin. Ambiguous times carry no authoritative instant.
struct SalesCalendarDeadline: Codable, Equatable, Sendable {
    var instant: Date?
    var timeZoneID: String
    var ambiguous: Bool

    init(instant: Date?, timeZoneID: String, ambiguous: Bool) {
        self.timeZoneID = timeZoneID
        self.ambiguous = ambiguous || instant == nil || TimeZone(identifier: timeZoneID) == nil
        self.instant = self.ambiguous ? nil : instant
    }
}

enum GoalRule: String, CaseIterable, Sendable {
    case nextStep = "Agree a next step"
    case budget = "Qualify budget"
    case pilot = "Start a pilot"
    case decision = "Reach a decision"

    var explanation: String {
        switch self {
        case .nextStep: "Look for a specific action, an owner and a date. A proposal alone is still open."
        case .budget: "Look for a buyer stating a budget, allocation or approved funding."
        case .pilot: "Distinguish interest in a trial from a dated pilot action."
        case .decision: "Look for an explicit buyer decision, including later reversals."
        }
    }
}

/// A phrase match is a reason to review a turn. It never proves the goal was met.
struct GoalCriterion: Codable, Equatable, Sendable {
    enum Side: String, Codable, Sendable { case buyer, seller }
    var phrase: String
    var side: Side
    var needsAction: Bool

    init(phrase: String, side: Side = .buyer, needsAction: Bool = false) {
        self.phrase = String(phrase.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        self.side = side
        self.needsAction = needsAction
    }

    func matches(_ line: TranscriptLine, seller: Bool, accepted: Bool) -> Bool {
        guard seller == (side == .seller), !needsAction || accepted else { return false }
        func words(_ input: String) -> String {
            input.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        }
        let target = words(phrase)
        return !target.isEmpty && (" " + words(line.text) + " ").contains(" " + target + " ")
    }
}

/// Per-snapshot ledger. An action retains its original turn across date changes,
/// reminders and reversals. An unrelated turn must never merge two tasks.
struct ActionLedger {
    private struct State {
        var current: SalesCommitment
        var buyer: String?
        var seller: String?
    }
    private var order: [SalesCommitment.AnchorKey] = []
    private var states: [SalesCommitment.AnchorKey: State] = [:]
    var actions: [SalesCommitment] { order.compactMap { states[$0]?.current } }

    func current(_ item: SalesCommitment?) -> SalesCommitment? {
        guard let first = item?.anchorKey else { return item }
        return states[first]?.current ?? item
    }

    mutating func record(_ item: SalesCommitment, buyer: String?, seller: String?) {
        guard !item.action.isEmpty, let root = item.anchorKey, let last = item.evidence.last else { return }
        let old = states[root]
        guard old?.current.evidence.last != last else { return }
        let kind: SalesRevision.Kind
        switch item.stage {
        case .proposed: kind = old == nil ? .proposal : .counteroffer
        case .accepted: kind = old?.current.stage == .accepted ? .correction : .acceptance
        case .conditional: kind = .qualification
        case .declined: kind = old?.current.stage == .accepted ? .withdrawal : .decline
        case .open: return
        }
        let revision = SalesRevision(kind: kind, turn: last, stage: item.stage, owner: item.owner, deadline: item.deadline)
        var value = item
        value.history = (old?.current.history ?? []) + [revision]
        if old == nil { order.append(root) }
        states[root] = State(current: value, buyer: buyer ?? old?.buyer, seller: seller ?? old?.seller)
    }

    mutating func dispute(_ item: SalesCommitment?, at turn: SalesAnchor) {
        guard let key = item?.anchorKey, var value = states[key] else { return }
        var conflicts = value.current.disputedTurns ?? []
        if !conflicts.contains(turn) { conflicts.append(turn) }
        value.current.disputedTurns = conflicts
        value.current.conflictingEvidence = true
        states[key] = value
    }

    /// Multiple matches are ambiguous, even if the most recent one is nearby.
    func withdrawal(_ action: SalesAction, who: String, seller: Bool) -> SalesCommitment? {
        let matches = states.values.filter { state in
            let item = state.current
            guard item.stage != .declined, item.action == action.label,
                  (seller ? state.seller : state.buyer) == who else { return false }
            return item.owner.lowercased() == who || item.owner == "Both sides" ||
                item.owner == (seller ? "Seller team" : "Buyer team")
        }
        return matches.count == 1 ? matches.first?.current : nil
    }
}
