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

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hexDigest(_ digest: SHA256.Digest) -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        var i = 0
        for b in digest {
            bytes[i] = hexDigits[Int(b >> 4)]
            bytes[i &+ 1] = hexDigits[Int(b & 0x0F)]
            i &+= 2
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func key(_ anchor: SalesAnchor, label: ReactionLabel, topic: String, resolved: Bool) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hasher = SHA256()
        if let encoded = try? encoder.encode(anchor) {
            hasher.update(data: encoded)
        }
        let suffix = "\(label.rawValue)|\(topic)|\(resolved)"
        suffix.utf8.withContiguousStorageIfAvailable { buf in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
        } ?? hasher.update(data: Data(suffix.utf8))
        return hexDigest(hasher.finalize())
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
