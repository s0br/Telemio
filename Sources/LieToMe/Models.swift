import CoreGraphics
import Foundation

// All positions are upright, normalized to the video, top left origin. All times are seconds.
struct Detection: Sendable {
    let box: CGRect
    let points: [CGPoint]
    let quality: Double
    let brow: Double
    let eye: Double
    let mouth: Double
}

struct FaceSample: Codable, Sendable, Identifiable {
    let id: Int
    let box: CGRect
    let points: [CGPoint]
    let quality: Double
    // Signed change in percent since calibration. Nil means unavailable.
    let brow: Double?
    let eye: Double?
    let mouth: Double?
}

struct AnalysisFrame: Codable, Sendable {
    let time: Double
    let faces: [FaceSample]
    var poses: [PostureSample] = []
}

struct MotionEvent: Codable, Sendable {
    let track: Int
    let start: Double
    let end: Double
    let label: String
    let change: Double
}

struct TranscriptLine: Codable, Sendable, Equatable {
    let start: Double
    let end: Double
    let speaker: String
    let text: String
}

struct Milestone: Codable, Sendable, Equatable {
    let time: Double
    let label: String
    let evidence: String
    let level: Int
}

struct CoachSnapshot: Sendable {
    var status = "Awaiting transcript"
    var prompt = ""
    var milestones: [Milestone] = []
    var flags: [String] = []
    var hasCounterparty = false
    var talkShare: Double? = nil  // fraction spoken by selected speaker
}

struct Recording: Sendable {
    let title: String
    let url: URL
    var transcript: [TranscriptLine] = []
    var sourceID: String? = nil
}
