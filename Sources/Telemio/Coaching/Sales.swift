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
struct SalesAnchor: Codable, Equatable, Sendable {
    let start: Double
    let end: Double
    private let digest: Data

    init(_ line: TranscriptLine) {
        start = line.start
        end = line.end
        let payload = "\(line.speaker.utf8.count):" + line.speaker + line.text
        digest = Data(SHA256.hash(data: Data(payload.utf8)))
    }

    func resolve(in lines: [TranscriptLine]) -> TranscriptLine? {
        lines.first { abs($0.start - start) < 0.001 && abs($0.end - end) < 0.001
            && SalesAnchor($0).digest == digest }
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
}

extension MeetingCoach {
    /// A review is a local snapshot, so the same source contributes at most once.
    /// Compare fixed observations, never statistical predictions or biometrics.
    static func learning(reviews: [Review]) -> String {
        var latest: [String: Review] = [:]
        for review in reviews where !review.sourceID.isEmpty {
            if let prior = latest[review.sourceID], prior.updatedAt >= review.updatedAt { continue }
            latest[review.sourceID] = review
        }
        let rows = latest.values.filter {
            !$0.goal.isEmpty || $0.salesOutcome != .unknown || $0.agreed != nil
        }
        let grouped = Dictionary(grouping: rows, by: \.salesOutcome)
        let counts = SalesOutcome.allCases.map { "\($0.rawValue) \(grouped[$0]?.count ?? 0)" }
        let closed = rows.filter {
            ($0.salesOutcome == .won || $0.salesOutcome == .lost) && !$0.milestones.isEmpty
        }.sorted { a, b in
            let left = a.firstSavedAt ?? a.updatedAt, right = b.firstSavedAt ?? b.updatedAt
            return left == right ? a.sourceID < b.sourceID : left < right
        }
        var text = counts.joined(separator: "  ·  ")
        func comparison(_ sample: ArraySlice<Review>) -> String? {
            let won = sample.filter { $0.salesOutcome == .won }
            let lost = sample.filter { $0.salesOutcome == .lost }
            guard won.count >= 3, lost.count >= 3 else { return nil }
            let indicators: [(String, Set<String>)] = [
                ("Budget", ["Buyer stated a budget"]),
                ("Pilot request", ["Pilot requested"]),
                ("Objection", ["Budget objection", "Buyer raised a concern"])
            ]
            return indicators.map { title, labels in
                func withSignal(_ group: [Review]) -> Int {
                    group.filter { review in
                        review.milestones.prefix { $0.level < 3 }.contains { labels.contains($0.label) }
                    }.count
                }
                return "\(title)  \(withSignal(won))/\(won.count) won · \(withSignal(lost))/\(lost.count) lost"
            }.joined(separator: "\n")
        }
        let split = closed.count * 2 / 3
        if let earlier = comparison(closed[..<split]), let recent = comparison(closed[split...]),
           (closed[split - 1].firstSavedAt ?? closed[split - 1].updatedAt) < (closed[split].firstSavedAt ?? closed[split].updatedAt) {
            text += "\nBefore a decision or action, by first save\nEarlier\n\(earlier)\nLatest third\n\(recent)"
        } else if let all = comparison(closed[...]) {
            text += "\nBefore a decision or action\n\(all)"
        } else {
            let won = closed.filter { $0.salesOutcome == .won }.count
            text += "\nTo compare calls, save transcript markers on at least 3 wins and 3 losses (\(won) and \(closed.count - won) so far)."
        }
        return text
    }
}
