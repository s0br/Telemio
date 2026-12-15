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
    var geometry: FaceGeometry? = nil
    var coarseTilt: TiltWindow.EyeLine? = nil
}

extension CodingUserInfoKey {
    static let replayGeometry = CodingUserInfoKey(rawValue: "Telemio.replayGeometry")!
}

struct FaceSample: Codable, Sendable, Identifiable {
    // The replay mesh is for display only. The detector computes all measurements
    // before packing. Round to the nearest 1/65535 of the frame on each axis.
    @propertyWrapper
    struct PackedLandmarks: Codable, Sendable {
        private static let scale = CGFloat(UInt16.max)
        let pairs: [SIMD2<UInt16>]

        init(wrappedValue points: [CGPoint]) {
            var pairs: [SIMD2<UInt16>] = []
            pairs.reserveCapacity(points.count)
            for point in points where (0...1).contains(point.x) && (0...1).contains(point.y) {
                pairs.append(SIMD2(UInt16((point.x * Self.scale).rounded()),
                                   UInt16((point.y * Self.scale).rounded())))
            }
            self.pairs = pairs
        }

        var wrappedValue: [CGPoint] {
            pairs.map { CGPoint(x: CGFloat($0.x) / Self.scale, y: CGFloat($0.y) / Self.scale) }
        }

        // Keep the original points array on disk, including for older readers.
        init(from decoder: Decoder) throws {
            if decoder.userInfo[.replayGeometry] as? Bool == true {
                let bytes = try decoder.singleValueContainer().decode(Data.self)
                let stride = MemoryLayout<SIMD2<UInt16>>.stride
                guard bytes.count % stride == 0 else { throw CocoaError(.fileReadCorruptFile) }
                var buffer = [SIMD2<UInt16>](repeating: .zero, count: bytes.count / stride)
                _ = buffer.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
                self.init(pairs: buffer)
            } else {
                self.init(wrappedValue: try [CGPoint](from: decoder))
            }
        }

        init(pairs: [SIMD2<UInt16>]) {
            self.pairs = pairs
        }

        func encode(to encoder: Encoder) throws {
            if encoder.userInfo[.replayGeometry] as? Bool == true {
                var container = encoder.singleValueContainer()
                try container.encode(pairs.withUnsafeBytes { Data($0) })
            } else {
                try wrappedValue.encode(to: encoder)
            }
        }
    }

    let id: Int
    let box: CGRect
    @PackedLandmarks var points: [CGPoint]
    var packedLandmarkPairs: [SIMD2<UInt16>] { _points.pairs }
    var hasLandmarks: Bool { !_points.pairs.isEmpty }
    let quality: Double
    // Signed change in percent since calibration. Nil means unavailable.
    let brow: Double?
    let eye: Double?
    let mouth: Double?
    var dynamics: FaceDynamics? = nil
}

extension FaceSample {
    init(id: Int, box: CGRect, packedPoints: PackedLandmarks, quality: Double,
         brow: Double?, eye: Double?, mouth: Double?, dynamics: FaceDynamics?) {
        self.id = id
        self.box = box
        self._points = packedPoints
        self.quality = quality
        self.brow = brow
        self.eye = eye
        self.mouth = mouth
        self.dynamics = dynamics
    }
}

struct AnalysisFrame: Codable, Sendable {
    let time: Double
    let faces: [FaceSample]
    var poses: [PostureSample] = []
    var sourceEpoch: UInt64? = nil
    var zoomRegions: [ZoomRegion]? = nil
}

struct TranscriptLine: Codable, Sendable, Equatable, Hashable {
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
    var turn: SalesAnchor? = nil
}

struct CoachSnapshot: Sendable {
    var commitment: SalesCommitment? = nil
    var actions: [SalesCommitment] = []
    var criterionEvidence: [SalesAnchor] = []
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
    var workspace: PrivateWorkspace? = nil
}
