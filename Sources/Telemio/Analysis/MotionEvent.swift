import Foundation

/// Time is in source seconds. For a held change, peakTime is the strongest
/// measured sample through confirmation. Only observed returns have a recovery.
struct MotionEvent: Codable, Sendable {
    enum Modality: String, Codable, Sendable { case face, posture, unknown }
    enum Category: String, Codable, Sendable {
        case brow, eye, mouth, sustainedOpening, blink, headNod, headShake
        case headTurn, smileShape, pupilShift, eyeAsymmetry, browAsymmetry, lipWidth, lipThinning, mouthOpeningCycle
        case lean, shoulderSlope, handNearFace, wristMovement, unknown

        var modality: Modality {
            switch self {
            case .lean, .shoulderSlope, .handNearFace, .wristMovement: .posture
            case .unknown: .unknown
            default: .face
            }
        }

        // Migration for older JSON and callers that only supplied a display label.
        static func legacy(_ label: String) -> Self {
            switch label {
            case "Brow raised", "Brow lowered": .brow
            case "Eyes widened", "Eyes narrowed": .eye
            case "Mouth opened", "Mouth narrowed": .mouth
            case "Sustained opening": .sustainedOpening
            case "Blink": .blink
            case "Head nod", "Head nod cue · % of 90°": .headNod
            case "Head shake", "Head shake cue · % of 90°": .headShake
            case "Pupil shift", "Pupil shift · % eye width": .pupilShift
            case "Eye asymmetry", "Eye asymmetry · % larger side": .eyeAsymmetry
            case "Brow asymmetry", "Brow asymmetry · % larger side": .browAsymmetry
            case "Lip widening", "Lip narrowing": .lipWidth
            case "Lip thinning": .lipThinning
            case "Mouth opening cycle": .mouthOpeningCycle
            case "Lean forward", "Lean back", "Lean cue · face larger vs shoulders", "Lean cue · face smaller vs shoulders": .lean
            case "Shoulder tilt", "Shoulder shift", "Shoulder slope increased · % span", "Shoulder slope decreased · % span": .shoulderSlope
            case "Hand near face", "Left wrist near face", "Right wrist near face": .handNearFace
            case "Left wrist repeated movement · % face height", "Right wrist repeated movement · % face height",
                 "Left wrist repeated movement · % shoulder span", "Right wrist repeated movement · % shoulder span": .wristMovement
            default: .unknown
            }
        }
    }

    var sourceEpoch: UInt64
    let category: Category
    let modality: Modality
    let track: Int
    let start: Double
    var onset: Double { start }
    let end: Double
    let label: String
    let change: Double
    var peakTime: Double?
    var confirmation: Double
    let recovery: Double?

    init(track: Int, start: Double, end: Double, label: String, change: Double, peakTime: Double? = nil,
         category: Category? = nil, sourceEpoch: UInt64 = 0, confirmation: Double? = nil, recovery: Double? = nil) {
        self.track = track
        self.start = start
        self.end = end
        self.label = label
        self.change = change
        self.peakTime = peakTime
        self.category = category ?? Category.legacy(label)
        self.modality = self.category.modality
        self.sourceEpoch = sourceEpoch
        self.confirmation = confirmation ?? end
        self.recovery = recovery
    }

    func isConfirmed(through cutoff: Double) -> Bool {
        track > 0 && start.isFinite && start >= 0 && end.isFinite && end >= start &&
        change.isFinite && confirmation.isFinite && confirmation >= start && confirmation <= cutoff
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(track: try c.decode(Int.self, forKey: .track), start: try c.decode(Double.self, forKey: .start),
                  end: try c.decode(Double.self, forKey: .end), label: try c.decode(String.self, forKey: .label),
                  change: try c.decode(Double.self, forKey: .change), peakTime: try c.decodeIfPresent(Double.self, forKey: .peakTime),
                  category: try c.decodeIfPresent(Category.self, forKey: .category),
                  sourceEpoch: try c.decodeIfPresent(UInt64.self, forKey: .sourceEpoch) ?? 0,
                  confirmation: try c.decodeIfPresent(Double.self, forKey: .confirmation),
                  recovery: try c.decodeIfPresent(Double.self, forKey: .recovery))
    }
}
