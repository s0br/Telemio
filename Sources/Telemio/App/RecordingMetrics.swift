import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Aggregate counts only. Do not encode frames, captions, paths, IDs or free text.
struct RecordingMeasurements {
    enum State: String, Encodable {
        case pending, scanning, complete, noTrack, tooShort, failed
        var finished: Bool { self != .pending && self != .scanning }
    }

    struct Times: Encodable {
        let count: Int
        let mean, p50, p95, p99, max: Double

        init(count: Int, mean: Double, p50: Double, p95: Double, p99: Double, max: Double) {
            self.count = count
            self.mean = mean
            self.p50 = p50
            self.p95 = p95
            self.p99 = p99
            self.max = max
        }

        init?(_ samples: [Double]) {
            let sorted = samples.filter { $0.isFinite && $0 >= 0 }.sorted()
            guard let last = sorted.last else { return nil }
            count = sorted.count
            mean = sorted.reduce(0, +) / Double(count)
            p50 = sorted[(count - 1) / 2]
            p95 = sorted[Int(ceil(Double(count) * 0.95)) - 1]
            p99 = sorted[Int(ceil(Double(count) * 0.99)) - 1]
            max = last
        }
    }

    // Percentiles are exact through 4,096 observations. Longer streams use
    // 0.1 ms bins up to one second and an overflow bin. Mean and max stay exact.
    struct SampleTimes {
        private var initial: [Double] = []
        private var bins: [Int: Int] = [:]
        private var count = 0, total = 0.0, largest = 0.0

        mutating func append(contentsOf times: [Double]) { for t in times { append(t) } }
        mutating func append(_ t: Double) {
            guard t.isFinite && t >= 0 else { return }
            count += 1
            largest = max(largest, t)
            total += t
            if count <= 4096 { initial.append(t); return }
            if !initial.isEmpty {
                for n in initial { addBin(n) }
                initial = []
            }
            addBin(t)
        }
        private mutating func addBin(_ t: Double) {
            let key = t > 1000 ? 10_001 : Int((t * 10).rounded())
            bins[key, default: 0] += 1
        }
        var summary: Times? {
            guard count > 4096 else { return Times(initial) }
            let keys = bins.keys.sorted()
            func percentile(_ fraction: Double) -> Double {
                let target = Int(ceil(fraction * Double(count)))
                var seen = 0
                for key in keys {
                    seen += bins[key] ?? 0
                    if seen >= target { return key == 10_001 ? largest : min(largest, Double(key) / 10) }
                }
                return largest
            }
            return Times(count: count, mean: total / Double(count), p50: percentile(0.5), p95: percentile(0.95), p99: percentile(0.99), max: largest)
        }
    }

    struct Video: Encodable {
        var state = State.pending
        var frames = 0, peakFaces = 0, framesWithFaces = 0, framesWithLandmarks = 0
        var faceSamples = 0, landmarkSamples = 0, browReadings = 0, eyeReadings = 0, mouthReadings = 0
        var framesWithPose = 0, movements = 0
        var boxesOnly = false
        var eyeLineChanges = 0
        var firstPTS, lastPTS, largestGapSeconds: Double?
        var firstBatchMS, firstLandmarkBatchMS, wallSeconds, framesPerSecond, mediaSecondsPerSecond: Double?
        var analysisMS, detectorMS, batchDeliveryMS, readerWaitMS, conversionMS, trackingMS: Times?
        var globalResets: [String: Int] = [:], trackResets: [String: Int] = [:]
        var decoder: String?
        var detectorMode = DetectorMode.reference
        var optimizedFrames = 0
        var poseWallSeconds: Double?
        var poseQuality: SceneContext.Coverage?
        var poseRequests = 0, poseFailures = 0
        var matchedShoulders = 0, cropRequests = 0, cropMatches = 0
        var poseVisionError: Int?
        var poseInputFrames = 0, poseMatchedFrames = 0, poseObservations = 0
        var warmupThrough: Double?
        var warmupPeakBytes, peakGrowthBytes: Int?
    }

    private(set) var video = Video()
    var audio = State.pending
    var posture: State?
    var finished: Bool { video.state.finished && audio.finished && (posture?.finished ?? true) }
    private var started = 0.0, poseStart: Double?
    private var poseEvents = 0
    private var costs = SampleTimes(), detector = SampleTimes(), delivery = SampleTimes()
    private var read = SampleTimes(), conversion = SampleTimes(), tracking = SampleTimes()

    mutating func setPosture(_ state: State?, framesWithPose: Int = 0, movements: Int = 0,
                             pass: RecordedPosePass.Result? = nil) {
        video.poseQuality = pass?.quality
        video.matchedShoulders = pass?.shoulderPairs ?? 0
        video.cropRequests = pass?.cropRequests ?? 0
        video.cropMatches = pass?.cropMatches ?? 0
        video.poseRequests = pass?.requests ?? 0
        video.poseFailures = pass?.failures ?? 0
        video.poseVisionError = pass?.lastVisionCode
        video.poseInputFrames = pass?.inputFrames ?? 0
        video.poseMatchedFrames = pass?.matchedFrames ?? 0
        video.poseObservations = pass?.observations ?? 0
        if state == .scanning { poseStart = CACurrentMediaTime() }
        if let poseStart, state?.finished == true { video.poseWallSeconds = CACurrentMediaTime() - poseStart }
        if state == nil || state == .pending || state == .scanning { video.poseWallSeconds = nil }
        if state != .scanning { poseStart = nil }
        posture = state
        video.movements += movements - poseEvents
        poseEvents = movements
        video.framesWithPose = framesWithPose
    }

    private mutating func resetCosts() {
        costs = SampleTimes()
        detector = SampleTimes()
        delivery = SampleTimes()
        read = SampleTimes()
        conversion = SampleTimes()
        tracking = SampleTimes()
    }

    mutating func startVideo(at instant: Double) {
        video = Video()
        poseEvents = 0
        video.state = .scanning
        started = instant
        resetCosts()
    }

    mutating func receive(_ batch: Analyzer.Batch, sent: Double, at now: Double) {
        guard video.state == .scanning, !batch.frames.isEmpty else { return }
        video.detectorMode = batch.requestedDetector
        video.decoder = batch.decoder
        video.optimizedFrames += batch.optimizedFrames
        for (key, value) in batch.globalResets { video.globalResets[key.rawValue, default: 0] += value }
        for (key, value) in batch.trackResets { video.trackResets[key.rawValue, default: 0] += value }
        read.append(contentsOf: batch.readCostsMS)
        conversion.append(contentsOf: batch.conversionCostsMS)
        tracking.append(contentsOf: batch.motionCostsMS)
        costs.append(contentsOf: batch.frameCostsMS)
        detector.append(contentsOf: batch.detectorCostsMS)
        delivery.append((now - sent) * 1_000)
        if video.warmupPeakBytes == nil, batch.duration > 0, batch.through >= min(300, batch.duration * 0.1) {
            if let bytes = Self.peakBytes {
                video.warmupThrough = batch.through
                video.warmupPeakBytes = bytes
            }
        }
        if video.firstBatchMS == nil { video.firstBatchMS = (now - started) * 1_000 }
        video.boxesOnly = video.boxesOnly || batch.boxesOnly
        video.movements += batch.events.count
        video.eyeLineChanges += batch.tilts.count
        for frame in batch.frames {
            video.frames += 1
            if let last = video.lastPTS {
                video.largestGapSeconds = max(video.largestGapSeconds ?? 0, frame.time - last)
            } else { video.firstPTS = frame.time }
            video.lastPTS = frame.time
            if !frame.poses.isEmpty { video.framesWithPose += 1 }
            guard !frame.faces.isEmpty else { continue }
            video.framesWithFaces += 1
            video.peakFaces = max(video.peakFaces, frame.faces.count)
            video.faceSamples += frame.faces.count
            var available = false
            for face in frame.faces {
                if face.hasLandmarks { available = true; video.landmarkSamples += 1 }
                if face.brow?.isFinite == true { video.browReadings += 1 }
                if face.eye?.isFinite == true { video.eyeReadings += 1 }
                if face.mouth?.isFinite == true { video.mouthReadings += 1 }
            }
            if available {
                video.framesWithLandmarks += 1
                if video.firstLandmarkBatchMS == nil { video.firstLandmarkBatchMS = (now - started) * 1_000 }
            }
        }
    }

    static var peakBytes: Int? {
        var usage = rusage()
        return getrusage(RUSAGE_SELF, &usage) == 0 && usage.ru_maxrss > 0 ? usage.ru_maxrss : nil
    }

    mutating func finishVideo(at now: Double, success: Bool) {
        guard video.state == .scanning else { return }
        video.state = success && video.frames > 0 ? .complete : .failed
        let elapsed = now - started
        if elapsed > 0 {
            video.wallSeconds = elapsed
            video.framesPerSecond = Double(video.frames) / elapsed
            if let start = video.firstPTS, let end = video.lastPTS, end > start {
                video.mediaSecondsPerSecond = (end - start) / elapsed
            }
        }
        if let warm = video.warmupPeakBytes, let peak = Self.peakBytes {
            video.peakGrowthBytes = max(0, peak - warm)
        }
        video.analysisMS = costs.summary
        video.detectorMS = detector.summary
        video.batchDeliveryMS = delivery.summary
        video.readerWaitMS = read.summary
        video.conversionMS = conversion.summary
        video.trackingMS = tracking.summary
        resetCosts()
    }
}

struct RecordingReport: Encodable {
    struct Audio: Encodable {
        let state: RecordingMeasurements.State
        let trackCount: Int
        let selectedTrack: Int?
        let usablePitchWindows, digitalSilenceWindows, clippedWindows, invalidWindows: Int
        let jitterWindows, shimmerWindows, harmonicityWindows: Int
        let windows, pitchedWindows, levelWindows: Int
        let firstWindowEnd, lastWindowEnd: Double?
    }

    struct Seek: Encodable {
        let target, playhead, framePTS, seekMS, comparisonMS: Double
        let comparisonPTS: [Double]
        let comparisonUsedReader: Bool
    }

    let schemaVersion = 1
    let kind = "recording"
    let thermal: String = {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }()
    let durationSeconds: Double
    let postureState: RecordingMeasurements.State?
    let replayCacheBytes: Int
    let replayCacheLimited: Bool
    let postureEnabled: Bool
    let video: RecordingMeasurements.Video
    let audio: Audio
    let captions, labelledCaptions: Int
    let processPeakResidentBytes: Int?
    var seeks: [Seek] = []
    var failedChecks: [String] = []

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

extension Session {
    func recordingReport() -> RecordingReport {
        let peak = RecordingMeasurements.peakBytes
        let points = voice.points
        return RecordingReport(
            durationSeconds: duration, postureState: recordingMetrics.posture, replayCacheBytes: replayCacheBytes,
            replayCacheLimited: replayCacheLimited, postureEnabled: postureEnabled, video: recordingMetrics.video,
            audio: .init(state: recordingMetrics.audio, trackCount: audioTrackCount,
                         selectedTrack: audioTrackCount > 0 ? audioTrackIndex + 1 : nil,
                         usablePitchWindows: points.lazy.filter { $0.usablePitch != nil }.count,
                         digitalSilenceWindows: points.lazy.filter { $0.flags.contains(.digitalSilence) }.count,
                         clippedWindows: points.lazy.filter { $0.flags.contains(.clipped) }.count,
                         invalidWindows: points.lazy.filter { $0.flags.contains(.invalid) }.count,
                         jitterWindows: points.lazy.filter { $0.jitterPercent?.isFinite == true }.count,
                         shimmerWindows: points.lazy.filter { $0.shimmerPercent?.isFinite == true }.count,
                         harmonicityWindows: points.lazy.filter { $0.harmonicityDB?.isFinite == true }.count,
                         windows: points.count,
                         pitchedWindows: points.lazy.filter { $0.pitchHz?.isFinite == true }.count,
                         levelWindows: points.lazy.filter { $0.levelDB?.isFinite == true }.count,
                         firstWindowEnd: points.first?.time, lastWindowEnd: points.last?.time),
            captions: lines.count, labelledCaptions: lines.lazy.filter { !$0.speaker.isEmpty }.count,
            processPeakResidentBytes: peak)
    }

    func exportRecordingMetrics() {
        guard mode == .recording, recordingMetrics.finished else { return }
        let report = recordingReport()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Telemio-recording-metrics.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try report.data().write(to: url, options: .atomic) }
        catch { message = "Could not save recording metrics." }
    }
}
