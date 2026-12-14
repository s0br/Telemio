import Foundation
import Vision
import CoreML
import Metal
import ImageIO

struct ReviewOptions: Codable, Equatable, Sendable {
    static let key = "telemio.review.options.v1"
    enum Timeline: String, Codable, CaseIterable, Sendable { case coach = "Sales coach", observations = "Observations" }
    enum Speed: String, Codable, CaseIterable, Sendable { case light = "Low power", balanced = "Balanced", fast = "Performance" }
    var timeline = Timeline.coach
    var frames = true
    var labels = true
    var visualContext = true
    var audioContext = true
    var showReactions = true
    // Optional backing keeps existing 0.6 settings decodable.
    private var matchPreference: Bool? = nil
    var suggestSpeakers: Bool {
        get { matchPreference ?? true }
        set { matchPreference = newValue }
    }
    var posture = false
    var speed = Speed.balanced
    private var preferNativeVideo: Bool?
    var nativeVideo: Bool {
        get { preferNativeVideo ?? false }
        set { preferNativeVideo = newValue }
    }
    var device = FaceDetector.ComputePreference.automatic
    var goals = true
    // Optional storage keeps settings saved before live coaching readable.
    private var speechWindow: LiveTranscriber.Mode?
    private var onDeviceQuestions: Bool?
    private var learnFromRatings: Bool?
    var speechMode: LiveTranscriber.Mode {
        get { speechWindow ?? .balanced }
        set { speechWindow = newValue }
    }
    var localCoaching: Bool {
        get { onDeviceQuestions ?? false }
        set { onDeviceQuestions = newValue }
    }
    var personalCoaching: Bool {
        get { learnFromRatings ?? true }
        set { learnFromRatings = newValue }
    }
    private var coachingEnabled: Bool?
    private var coachingFrequency: CoachPolicy.Frequency?
    private var coachingOverlay: Bool?
    var coachNow: Bool {
        get { coachingEnabled ?? true }
        set { coachingEnabled = newValue }
    }
    var coachFrequency: CoachPolicy.Frequency {
        get { coachingFrequency ?? .balanced }
        set { coachingFrequency = newValue }
    }
    var coachOnCall: Bool {
        get { coachingOverlay ?? false }
        set { coachingOverlay = newValue }
    }

    static func read(_ defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key), let value = try? JSONDecoder().decode(Self.self, from: data)
        else { return Self() }
        return value
    }
    func save(_ defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }

    func configuration(cores: Int = ProcessInfo.processInfo.activeProcessorCount) -> RecordedDetectorPipeline.Configuration {
        var cfg = RecordedDetectorPipeline.Configuration.standard
        let available = max(1, cores-1)
        switch speed {
        case .light: cfg.rectWorkers = 1; cfg.landmarkWorkers = 1; cfg.softwareWorkers = 1
        case .balanced: cfg.rectWorkers = 1; cfg.landmarkWorkers = min(3,available); cfg.softwareWorkers = min(4,available)
        case .fast: cfg.rectWorkers = min(2,available); cfg.landmarkWorkers = min(4,available); cfg.softwareWorkers = min(6,available)
        }
        cfg.nativeVideo = nativeVideo
        cfg.stage1ComputePreference = device
        cfg.landmarkComputePreference = device
        return cfg
    }
}

extension FaceDetector.ComputePreference {
    var name: String {
        switch self {
        case .automatic: return "Automatic"
        case .gpu: return "GPU"
        case .neuralEngine: return "Neural Engine"
        case .cpu: return "CPU"
        }
    }
}

/// The probe runs on a fixed local fixture. It never opens a user's microphone,
/// recording or camera. A device list is a capability, not a utilization reading.
struct MacCheck: Encodable, Sendable {
    struct Stage: Encodable, Sendable {
        var supported: [String] = []
        var requested = "Automatic"
        var result = "No test image"
        var count: Int?
        var error: Int?
    }
    var surfaces = FaceDetector.supportsSurfaces
    var processors = ProcessInfo.processInfo.activeProcessorCount
    var metal = MTLCreateSystemDefaultDevice()?.name
    var rectangles = Stage(), landmarks = Stage(), shoulders = Stage()

    /// A zero observation count is a valid inference. Only initialization
    /// failures trigger a change of backend.
    static func route(_ preference: FaceDetector.ComputePreference, report: MacCheck,
                      retry: () -> MacCheck) -> (FaceDetector.ComputePreference, Bool) {
        guard report.surfaces else { return (.automatic,true) }
        guard report.rectangles.error != nil || report.landmarks.error != nil else { return (preference,false) }
        guard preference != .automatic else { return (.automatic,true) }
        let automatic = retry()
        return (.automatic,automatic.rectangles.error != nil || automatic.landmarks.error != nil)
    }

    static func run(preference: FaceDetector.ComputePreference,
                    fixture: URL? = Bundle.main.url(forResource: "DeviceCheck", withExtension: "png")) -> Self {
        var report = Self()
        let image = fixture.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
            .flatMap { CGImageSourceCreateImageAtIndex($0,0,nil) }
        func check(_ request: VNRequest, label: String, count: () -> Int) -> Stage {
            var stage = Stage()
            let available = (try? request.supportedComputeStageDevices[.main]) ?? []
            stage.supported = available.compactMap {
                switch $0 {
                case .cpu: return "CPU"
                case .gpu: return "GPU"
                case .neuralEngine: return "Neural Engine"
                @unknown default: return nil
                }
            }
            if let device = FaceDetector.preferredComputeDevice(preference, for: request) {
                request.setComputeDevice(device, for: .main)
                stage.requested = preference.name
            }
            guard let image else { return stage }
            do {
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                let n = count()
                stage.count = n
                stage.result = n > 0 ? "\(label) verified" : "No usable \(label.lowercased())"
            } catch {
                stage.error = (error as NSError).code
                stage.result = "Unavailable · error \((error as NSError).code)"
            }
            return stage
        }
        let r = VNDetectFaceRectanglesRequest()
        r.revision = VNDetectFaceRectanglesRequestRevision2
        report.rectangles = check(r,label:"Face") { r.results?.count ?? 0 }
        let f = VNDetectFaceLandmarksRequest()
        f.revision = VNDetectFaceLandmarksRequestRevision3
        f.constellation = .constellation76Points
        report.landmarks = check(f,label:"Landmarks") {
            f.results?.filter { ($0.landmarks?.allPoints?.pointCount ?? 0) >= 76 }.count ?? 0
        }
        let p = VNDetectHumanBodyPoseRequest()
        report.shoulders = check(p,label:"Shoulders") {
            p.results?.filter { body in
                guard let points = try? body.recognizedPoints(.all) else { return false }
                return (points[.leftShoulder]?.confidence ?? 0) >= 0.5 && (points[.rightShoulder]?.confidence ?? 0) >= 0.5
            }.count ?? 0
        }
        if report.shoulders.count == 0, let image, report.surfaces,
           ShoulderFraming.control(image, preference: preference) {
            report.shoulders.count = 1
            report.shoulders.result = "Shoulders verified with native crop and border"
        }
        return report
    }
}
