import Foundation
import CryptoKit

/// Expression labels describe wording or a reviewer's annotation, never a sensor result.
enum ReactionLabel: String, CaseIterable, Codable, Sendable, Identifiable {
    case frustrated, bored, interested, annoyed, happy, curious, enthusiastic, hesitant, confused
    case concerned, skeptical, surprised, disappointed, overwhelmed, reassured
    case relieved, hopeful, confident, impatient, satisfied
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}
enum ReactionEvidence: String, Codable, Sendable {
    case expressed, tentative, reviewer
}
enum ReactionDecision: String, Codable, Sendable {
    case suggested, accepted, dismissed
}
struct ReactionEvent: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var start: Double
    var end: Double
    var label: ReactionLabel
    var topic: String
    var evidence: ReactionEvidence
    var anchor: SalesAnchor?
    var resolved: Bool = false
    var decision: ReactionDecision = .suggested
    var track: Int? = nil
    var sampleTime: Double? = nil
    var box: CGRect? = nil
    var revision: Int = 1

    static func key(_ anchor: SalesAnchor, label: ReactionLabel, topic: String, resolved: Bool) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var data = (try? encoder.encode(anchor)) ?? Data()
        data.append(Data("\(label.rawValue)|\(topic)|\(resolved)".utf8))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    var valid: Bool {
        start.isFinite && end.isFinite && end > start && start >= 0 &&
        !id.isEmpty && id.utf8.count <= 128 && topic.count <= 80 &&
        (track.map { $0 > 0 } ?? true) && (sampleTime.map { $0.isFinite && $0 >= 0 } ?? true)
    }
}

/// Only the turn digest persists. Recycled track numbers alone never reattach evidence.
struct TurnLink: Codable, Equatable, Sendable {
    let anchor: SalesAnchor
    let track: Int
    let sampleTime: Double
    let box: CGRect
}
struct ReactionReview: Codable, Equatable, Sendable {
    var edits: [ReactionEvent] = []
    var links: [TurnLink] = []
    var isEmpty: Bool { edits.isEmpty && links.isEmpty }
}
