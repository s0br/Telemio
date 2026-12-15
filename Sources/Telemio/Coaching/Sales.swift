import Foundation
import CryptoKit

/// Seller-reviewed facts stay separate from the automatic transcript interpretation.
enum SalesOutcome: String, Codable, CaseIterable, Identifiable, Sendable {
    case unknown = "Unknown"
    case proposal = "Proposal sent"
    case followUp = "Follow-up"
    case won = "Won"
    case lost = "Lost"
    var id: String { rawValue }
}

enum SalesStage: String, Codable, CaseIterable, Identifiable, Sendable {
    case open = "Open"
    case proposed = "Proposed"
    case accepted = "Accepted"
    case conditional = "Conditional"
    case declined = "Declined"
    var id: String { rawValue }
}

/// The parent Review carries the source ID. Check the time, speaker and text before
/// attaching any words on replay. The review never needs a copy of the transcript.
struct SalesAnchor: Codable, Hashable, Sendable {
    let start: Double
    let end: Double
    private let digest: Data

    init(_ line: TranscriptLine) {
        start = line.start
        end = line.end
        var hasher = SHA256()
        var n = line.speaker.utf8.count
        var lenBuf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
        withUnsafeMutableBytes(of: &lenBuf) { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var idx = 20
            p[idx] = 0x3A // ':'
            repeat {
                idx &-= 1
                p[idx] = UInt8(48 &+ (n % 10))
                n /= 10
            } while n > 0
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: p + idx, count: 21 &- idx))
        }
        var spk = line.speaker
        spk.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        var txt = line.text
        txt.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        let d = hasher.finalize()
        digest = d.withUnsafeBytes { Data($0) }
    }

    enum Match: Equatable {
        case unavailable, ambiguous, stale, found(TranscriptLine)
    }

    func match(in lines: [TranscriptLine]) -> Match {
        guard !lines.isEmpty else { return .unavailable }
        var found: TranscriptLine?
        for line in lines where abs(line.start - start) < 0.001 && abs(line.end - end) < 0.001 {
            guard SalesAnchor(line).digest == digest else { continue }
            if found != nil { return .ambiguous }
            found = line
        }
        return found.map(Match.found) ?? .stale
    }

    func resolve(in lines: [TranscriptLine]) -> TranscriptLine? {
        guard case .found(let line) = match(in: lines) else { return nil }
        return line
    }
}

struct SalesCommitment: Codable, Equatable, Sendable {
    var stage: SalesStage = .open
    var action = ""
    var owner = ""
    /// Literal phrase such as "Friday at 10". A recording need not have a calendar origin.
    var deadline = ""
    var evidence: [SalesAnchor] = []
    var verified = false
    var history: [SalesRevision]? = nil
    var calendarDeadline: SalesCalendarDeadline? = nil
    var conflictingEvidence: Bool? = nil
    /// Disagreement can come from a different buyer. Keep it independently
    /// replayable without making that person an owner or signatory.
    var disputedTurns: [SalesAnchor]? = nil
    /// Additional promises can share an exact caption. Nil is the original
    /// first promise, retaining old archive and exported identities.
    var segment: Int? = nil

    struct AnchorKey: Hashable, Sendable {
        let turn: SalesAnchor
        let index: Int
    }
    var anchorKey: AnchorKey? {
        evidence.first.map { AnchorKey(turn: $0, index: segment ?? 0) }
    }

    var missingStep: String? {
        let named = !action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if conflictingEvidence == true { return "Resolve conflicting replies with the people involved." }
        if stage == .declined { return "The step was declined or withdrawn. Check for a replacement." }
        if stage == .conditional { return "Confirm the outstanding condition before treating this step as agreed." }
        if !named || stage == .open { return "Name a specific next action and check that both sides agree." }
        if stage == .proposed { return "A proposal still needs an explicit reply from the other side." }
        let noOwner = owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let noDate = deadline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && calendarDeadline?.instant == nil
        if noOwner && noDate { return "Confirm who owns this action and when it is due." }
        if noOwner { return "Confirm who owns this action." }
        if noDate { return "Ask the owner for a deadline." }
        if calendarDeadline?.ambiguous == true { return "Resolve the ambiguous date and meeting time zone." }
        return nil
    }
}

extension MeetingCoach {
    /// A review is a local snapshot, so the same source contributes at most once.
    /// Compare fixed observations, never statistical predictions or biometrics.
    static func learning(reviews: [Review]) -> String {
        OutcomeComparison(reviews).summary
    }
}

extension SalesAnchor {
    /// Only the composite action digest leaves the app. Preserve identity
    /// across owner edits, deadline corrections and independent replays.
    fileprivate var exportID: String {
        "\(start.bitPattern):\(end.bitPattern):" + digest.base64EncodedString()
    }
}

/// A strictly local file projection of already verified follow-ups. There is
/// no network transport, automatic send, transcript or participant data here.
struct FollowUpExport: Equatable, Sendable {
    struct Item: Encodable, Equatable, Sendable {
        let deduplicationKey: String
        let action: String
        let owner: String
        let deadline: String
        let dueUnixSeconds: Double?
        let timeZone: String?
    }
    private struct Document: Encodable {
        let format = "telemio.follow-up.v1"
        let items: [Item]
    }
    let items: [Item]
    let excluded: Int

    init(review: Review, lines: [TranscriptLine]) {
        let steps = review.steps
        guard let source = OutcomeComparison.key(review), source.hasPrefix("media:"),
              !review.hasConflicts, review.agreed != false,
              (review.audioTrackIndex ?? 0) >= 0 else {
            items = []
            excluded = steps.count
            return
        }
        let scope = "\(source)/audio/\(review.audioTrackIndex ?? 0)"
        var unique: [String: Item] = [:]
        var disputed = Set<String>()
        for step in steps {
            guard step.verified, step.stage == .accepted, step.missingStep == nil,
                  (step.segment ?? 0) >= 0, step.evidence.allSatisfy({ turn in
                      turn.start >= 0 && turn.end > turn.start && turn.resolve(in: lines) != nil
                  }) else { continue }
            if let calendar = step.calendarDeadline {
                guard !calendar.ambiguous, calendar.instant?.timeIntervalSince1970.isFinite == true,
                      TimeZone(identifier: calendar.timeZoneID) != nil else { continue }
            }
            let action = step.action.trimmingCharacters(in: .whitespacesAndNewlines)
            let owner = step.owner.trimmingCharacters(in: .whitespacesAndNewlines)
            let anchor: String
            if let root = step.anchorKey {
                anchor = "turn/\(root.turn.exportID)/\(root.index)"
            } else {
                // Manual entries have no source turn. Changing their action or
                // owner identifies a new task. A date-only change updates it.
                let title = action.lowercased()
                anchor = "manual/\(title.utf8.count):\(title)\(owner.lowercased())"
            }
            let key = SourceIdentity.digest("telemio.follow-up.v1/\(scope)/\(anchor)")
            let item = Item(deduplicationKey: key, action: action, owner: owner, deadline: step.deadline,
                            dueUnixSeconds: step.calendarDeadline?.instant?.timeIntervalSince1970,
                            timeZone: step.calendarDeadline?.timeZoneID)
            if let previous = unique[key], previous != item { disputed.insert(key) }
            unique[key] = item
        }
        items = unique.values.filter { !disputed.contains($0.deduplicationKey) }
            .sorted { $0.deduplicationKey < $1.deduplicationKey }
        excluded = steps.count - items.count
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Document(items: items))
    }
}
