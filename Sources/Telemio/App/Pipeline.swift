import AVFoundation
import ImageIO

/// One ordered stream per source. The recorded detector bounds queued frames by byte size and count.
final class Analyzer {
    private lazy var detector = FaceDetector()
    private let cuts = SceneCuts()
    private var zoom: ZoomContinuity?
    private let motion = MotionEngine()
    private var tiltWindow = TiltWindow()
    private var bodyDynamics = BodyDynamics()
    private let captions = CaptionReader()
    private let posture: PostureDetector?
    private let asyncPosture: LivePostureLane?
    private var lastCaption = -Double.infinity
    private var previous = -1.0
    private var readCaptions: Bool

    init(readCaptions: Bool = false, includePosture: Bool = false, asyncPosture: Bool = false) {
        self.readCaptions = readCaptions
        if includePosture && asyncPosture {
            self.posture = nil
            self.asyncPosture = LivePostureLane()
        } else {
            self.posture = includePosture ? PostureDetector() : nil
            self.asyncPosture = nil
        }
    }

    func submitPostureIfDue(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                            at time: Double, faces: [FaceSample]) {
        asyncPosture?.submitIfDue(buffer, orientation: orientation, at: time, faces: faces)
    }

    func stopLiveHelpers() {
        asyncPosture?.stop()
    }

    struct Packet {
        let frame: AnalysisFrame
        let events: [MotionEvent]
        let suggestion: String?
        let costMS: Double
        var tilts: [ReplayMoment] = []
        var captionError: String? = nil
        var clearCaption = false
        var boxesOnly = false
        var detectionMS = 0.0
        var motionMS = 0.0
        var cut = false
        var globalResets: [SceneCuts.Reason: Int] = [:]
        var trackResets: [SceneCuts.Reason: Int] = [:]

        mutating func record(_ change: SceneCuts.Change) {
            if let reason = change.global {
                cut = true
                globalResets[reason] = 1
            } else {
                for reason in change.retired.values { trackResets[reason, default: 0] += 1 }
            }
        }
    }

    func consume(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, at time: Double,
                 prepared: DetectorOutput? = nil) throws -> Packet? {
        guard time.isFinite, time >= 0, time > previous else { return nil }
        previous = time
        let start = CACurrentMediaTime()
        let detections: [Detection]
        let boxesOnly: Bool
        if let prepared {
            detections = prepared.faces
            boxesOnly = prepared.software || !FaceDetector.supportsSurfaces
        } else {
            detections = try detector.detect(buffer, orientation: orientation)
            boxesOnly = detector.boxesOnly
        }
        let detectionMS = prepared?.detectorMS ?? ((CACurrentMediaTime() - start) * 1_000)
        let motionStart = CACurrentMediaTime()
        let sharedSampler = (!detections.isEmpty || zoom != nil) ? PixelBufferSampler(buffer) : nil
        let change = cuts.inspect(sharedSampler, orientation: orientation, faces: detections, at: time)
        if change.global != nil {
            posture?.reset()
            asyncPosture?.reset()
            bodyDynamics.reset()
        }
        let data = motion.process(detections, at: time, change: change)
        cuts.remember(data.frame)
        var frame = data.frame
        if let zoom {
            let orientedSize = FaceDetector.orientedSize(of: buffer, orientation: orientation)
            frame.zoomRegions = zoom.update(sharedSampler, orientedSize: orientedSize,
                                            orientation: orientation, frame: data.frame, change: change)
        }
        let motionMS = (CACurrentMediaTime() - motionStart) * 1000
        if let asyncPosture {
            frame.poses = asyncPosture.latest(at: time, faces: frame.faces)
        } else if let posture {
            frame.poses = posture.detect(buffer, orientation: orientation, at: time, faces: frame.faces)
        }
        let posturalEvents = (posture == nil && asyncPosture == nil) ? [] : bodyDynamics.process(frame)
        var suggestion: String?
        var captionError: String?
        var clearCaption = false
        if readCaptions, time - lastCaption >= 1 {
            lastCaption = time
            do {
                suggestion = try captions.read(buffer)
                clearCaption = captions.cleared
            } catch {
                clearCaption = true
                readCaptions = false
                captionError = "Caption suggestions unavailable. You can enter a quote manually."
            }
        }
        var packet = Packet(frame: frame, events: data.events + posturalEvents, suggestion: suggestion,
                      costMS: (CACurrentMediaTime() - start) * 1_000 + (prepared?.detectorMS ?? 0) + (prepared?.conversionMS ?? 0), captionError: captionError,
                      boxesOnly: boxesOnly, detectionMS: detectionMS)
        packet.tilts = tiltWindow.consume(frame, lines: motion.eyeLines)
        packet.clearCaption = clearCaption
        packet.motionMS = motionMS
        packet.record(change)
        return packet
    }

    struct Batch {
        var frames: [AnalysisFrame] = []
        var events: [MotionEvent] = []
        var tilts: [ReplayMoment] = []
        var through = 0.0
        var duration = 0.0
        var count = 0
        var maxFaces = 0
        var boxesOnly = false
        var costMS = 0.0
        var frameCostsMS: [Double] = []
        var detectorCostsMS: [Double] = []
        var readCostsMS: [Double] = []
        var motionCostsMS: [Double] = []
        var conversionCostsMS: [Double] = []
        var requestedDetector = DetectorMode.reference
        var optimizedFrames = 0
        var decoder: String?
        var cuts: [Double] = []
        var globalResets: [SceneCuts.Reason: Int] = [:]
        var trackResets: [SceneCuts.Reason: Int] = [:]

        mutating func collectResets(_ packet: Packet) {
            if packet.cut { cuts.append(packet.frame.time) }
            globalResets.merge(packet.globalResets, uniquingKeysWith: +)
            trackResets.merge(packet.trackResets, uniquingKeysWith: +)
        }
    }

    private enum Limit: Error { case reached }

    static func scan(_ url: URL, includePosture: Bool = false, detector requested: DetectorMode = .reference,
                     through limit: Double? = nil, serialReference: Bool = false,
                     pipelineConfiguration: RecordedDetectorPipeline.Configuration = .standard,
                     deliver: @escaping (Batch) -> Void) async throws {
        let analyzer = Analyzer(includePosture: includePosture)
        analyzer.zoom = ZoomContinuity()
        var output = Batch()
        var decoded = false
        var sentFirstBatch = false
        var sentFirstLandmarkBatch = false
        var lastSent = CACurrentMediaTime()
        let mode = requested.effective
        let fallback = pipelineConfiguration.softwareOnly || !FaceDetector.supportsSurfaces
        let usePipeline = !serialReference && !fallback && (mode == .reference || mode == .parallel)
        let software = !serialReference && fallback && (pipelineConfiguration.softwareWorkers > 1 || pipelineConfiguration.softwareOnly)
            ? OrderedSoftwareDetector(workers: pipelineConfiguration.softwareWorkers) : nil
        let working = WorkingImage()
        var decoder = "unknown"
        var nextRead = CACurrentMediaTime()
        func emit(_ input: DetectorInput, _ prepared: DetectorOutput?) throws {
            let time = input.time, duration = input.duration
            guard let packet = try analyzer.consume(input.image, orientation: input.orientation, at: time,
                                                     prepared: prepared) else { return }
            if packet.cut { working.reset() }
            output.requestedDetector = requested
            output.decoder = input.decoder
            output.readCostsMS.append(input.readMS)
            output.motionCostsMS.append(packet.motionMS)
            if let prepared {
                if prepared.optimized { output.optimizedFrames += 1 }
                if prepared.conversionMS > 0 { output.conversionCostsMS.append(prepared.conversionMS) }
            }
            // A one-frame change matters when stepping or comparing. Keep the
            // timestamp of every sample including frames without visible faces.
            decoded = true
            output.frames.append(packet.frame)
            output.collectResets(packet)
            output.events.append(contentsOf: packet.events)
            output.tilts += packet.tilts
            output.through = time
            output.boxesOnly = packet.boxesOnly
            output.duration = duration
            output.count += 1
            output.maxFaces = max(output.maxFaces, packet.frame.faces.count)
            output.costMS += packet.costMS
            output.frameCostsMS.append(packet.costMS)
            output.detectorCostsMS.append(packet.detectionMS)
            let hasLandmarks = packet.frame.faces.contains(where: \.hasLandmarks)
            let emitEarly = !sentFirstBatch || (!sentFirstLandmarkBatch && hasLandmarks)
            if emitEarly || CACurrentMediaTime() - lastSent > 0.2 || output.count >= 300 {
                sentFirstBatch = true
                if hasLandmarks || output.frames.contains(where: { $0.faces.contains(where: \.hasLandmarks) }) {
                    sentFirstLandmarkBatch = true
                }
                deliver(output)
                output = Batch()
                lastSent = CACurrentMediaTime()
            }
        }
        let pipeline = usePipeline ? RecordedDetectorPipeline(configuration: pipelineConfiguration, accept: emit) : nil
        let pixelFormat: OSType = fallback ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let benchmarkNative = usePipeline && pipelineConfiguration.nativeVideo
        do {
            try await VideoReader.read(url, pixelFormat: pixelFormat, preferNativeVideo: benchmarkNative,
                                       decoder: { decoder = $0 }) { image, orientation, time, duration in
                if let limit, time > limit { throw Limit.reached }
                let input = DetectorInput(image: image, orientation: orientation, time: time, duration: duration,
                                          readMS: (CACurrentMediaTime() - nextRead) * 1000, decoder: decoder)
                if let pipeline {
                    try pipeline.push(input)
                } else if let software {
                    try software.push(input, accept: emit)
                } else if mode == .regions || mode == .scaled {
                    try emit(input, working.detect(input, mode: mode, detector: analyzer.detector))
                } else {
                    try emit(input, nil)
                }
                nextRead = CACurrentMediaTime()
            }
        } catch Limit.reached {
        } catch {
            pipeline?.cancel(error: error)
            throw error
        }
        try pipeline?.finish()
        try software?.finish(accept: emit)
        guard decoded else { throw CocoaError(.fileReadCorruptFile) }
        if output.count > 0 { deliver(output) }
    }
}

extension Array where Element == AnalysisFrame {
    /// Index just after the last sample at this instant, including across a backwards seek.
    func pastEnd(at time: Double) -> Int {
        var l = 0
        var r = count
        while l < r {
            let m = l + (r - l)/2
            if self[m].time <= time { l = m + 1 } else { r = m }
        }
        return l
    }

    func nearby(at time: Double) -> [AnalysisFrame] {
        let end = pastEnd(at: time)
        guard end > 0, time - self[end - 1].time < 0.35 else { return [] }
        return Array(self[pastEnd(at: time - 3)..<end])
    }
}

extension Recording {
    static func local(_ url: URL) -> Recording {
        // Session resolves the content digest away from the UI actor before attaching history.
        Recording(title: url.deletingPathExtension().lastPathComponent, url: url, sourceID: "file:v2")
    }
}
