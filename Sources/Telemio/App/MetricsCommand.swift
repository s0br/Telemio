import AVFoundation

/// A one-shot, offline test interface. The process accepts no other commands,
/// loads no review history and never touches the live picker or the assistant.
enum MetricsCommand {
    struct Options {
        let movie: URL
        var captions: URL?
        var audioTrack: Int?
        var posture = false, requireLandmarks = false, requireAudio = false
        var seeks: [Double] = []
        var timeout = 3600.0
        var detector = DetectorMode.reference
        var speed = ReviewOptions.Speed.balanced
        var device = FaceDetector.ComputePreference.automatic
        var nativeVideo = false

        init(_ args: [String]) throws {
            guard let first = args.first, !first.isEmpty, !first.hasPrefix("--") else { throw Failure.arguments }
            movie = URL(fileURLWithPath: first)
            var rest = args.dropFirst()
            var used: Set<String> = []
            while let flag = rest.popFirst() {
                guard used.insert(flag).inserted else { throw Failure.arguments }
                switch flag {
                case "--power":
                    guard let raw = rest.popFirst(), let power = ["light":ReviewOptions.Speed.light, "balanced":.balanced, "fast":.fast][raw] else { throw Failure.arguments }
                    speed = power
                case "--compute":
                    guard let raw = rest.popFirst(), let pref = FaceDetector.ComputePreference(rawValue:raw) else { throw Failure.arguments }
                    device = pref
                case "--posture": posture = true
                case "--native-video": nativeVideo = true
                case "--require-landmarks": requireLandmarks = true
                case "--audio-track":
                    guard let raw = rest.popFirst(), let n = Int(raw), n > 0 else { throw Failure.arguments }
                    audioTrack = n
                case "--require-audio": requireAudio = true
                case "--detector":
                    guard let raw = rest.popFirst(), let value = DetectorMode(rawValue: raw) else { throw Failure.arguments }
                    detector = value
                case "--captions":
                    guard let path = rest.popFirst(), !path.isEmpty, !path.hasPrefix("--") else { throw Failure.arguments }
                    captions = URL(fileURLWithPath: path)
                case "--timeout":
                    guard let raw = rest.popFirst(), let n = Double(raw), (1...86400).contains(n) else {
                        throw Failure.arguments
                    }
                    timeout = n
                case "--seek":
                    guard let raw = rest.popFirst() else { throw Failure.arguments }
                    let fields = raw.split(separator: ",", omittingEmptySubsequences: false)
                    guard (1...32).contains(fields.count) else { throw Failure.arguments }
                    seeks = try fields.map {
                        guard let t = Double($0), t.isFinite, t >= 0 else { throw Failure.arguments }
                        return t
                    }
                default: throw Failure.arguments
                }
            }
        }
    }

    enum Failure: String, Error {
        case arguments, input, captions, timeout, encoding
    }

    private enum ProbeFailure: String, Error {
        case playerUnavailable, seekPosition, frameUnavailable, comparisonDecode, comparisonTime
    }

    struct Result {
        let code: Int32
        let json: String

        init(_ failure: Failure) {
            code = failure == .arguments ? 2 : 1
            json = #"{"schemaVersion":1,"kind":"recording","error":"\#(failure.rawValue)"}"#
        }

        init(_ report: RecordingReport) throws {
            code = report.failedChecks.isEmpty ? 0 : 3
            json = String(decoding: try report.data(), as: UTF8.self)
        }
    }

    static func evaluate(_ report: RecordingReport, options: Options) -> [String] {
        var failures: [String] = []
        if report.video.state != .complete || report.video.frames == 0 { failures.append("video") }
        if report.audio.state == .failed || ((options.requireAudio || options.audioTrack != nil) && report.audio.state != .complete) {
            failures.append("audio")
        }
        if options.requireLandmarks && (report.video.boxesOnly || report.video.landmarkSamples == 0) {
            failures.append("landmarks")
        }
        if options.posture && (report.postureState != .complete || report.video.poseObservations == 0 ||
                               report.video.poseMatchedFrames != report.video.frames) {
            failures.append("posture")
        }
        if options.detector != .reference && (report.video.boxesOnly || report.video.optimizedFrames == 0) {
            failures.append("detectorUnavailable")
        }
        return failures
    }

    @MainActor
    static func run(_ args: [String]) async -> Result {
        do {
            let options = try Options(args)
            let deadline = CACurrentMediaTime() + options.timeout
            var file = Recording.local(options.movie)
            if let url = options.captions {
                do { file.transcript = try TranscriptParser.parse(url) }
                catch { throw Failure.captions }
            }
            let session = Session(readHistory: false)
            defer { session.shutdown() }
            session.detectorMode = options.detector
            session.options.speed = options.speed
            session.options.device = options.device
            session.benchmarkNativeVideo = options.nativeVideo
            session.player.isMuted = true
            session.load(file, includePosture: options.posture, audioTrackIndex: (options.audioTrack ?? 1) - 1)
            while !session.recordingMetrics.finished {
                if session.mode != .recording { throw Failure.input }
                try await wait(deadline)
            }
            var report = session.recordingReport()
            report.failedChecks = evaluate(report, options: options)
            if report.video.state == .complete {
                for target in options.seeks {
                    guard target < session.duration else {
                        report.failedChecks.append("seekRange")
                        break
                    }
                    do {
                        report.seeks.append(try await probe(session, at: target, deadline: deadline))
                    } catch let error as ProbeFailure {
                        report.failedChecks.append(error.rawValue)
                        break
                    }
                }
            }
            return try Result(report)
        } catch let failure as Failure { return Result(failure) }
        catch { return Result(.encoding) }
    }

    private static func wait(_ deadline: Double) async throws {
        guard CACurrentMediaTime() < deadline else { throw Failure.timeout }
        try await Task.sleep(for: .milliseconds(10))
    }

    @MainActor
    private static func probe(_ session: Session, at target: Double,
                              deadline: Double) async throws -> RecordingReport.Seek {
        guard let item = session.player.currentItem else { throw ProbeFailure.playerUnavailable }
        while item.status == .unknown { try await wait(deadline) }
        guard item.status == .readyToPlay else { throw ProbeFailure.playerUnavailable }
        let start = CACurrentMediaTime()
        session.seek(target)
        while session.seekPending {
            if item.status == .failed { throw ProbeFailure.playerUnavailable }
            try await wait(deadline)
        }
        let sought = CACurrentMediaTime()
        guard abs(session.time - target) <= 0.002 else { throw ProbeFailure.seekPosition }
        guard let current = session.currentFrame, current.time <= session.time,
              let earlier = session.comparisonFrame(max(0, session.time - 1)) else { throw ProbeFailure.frameUnavailable }
        session.compare()
        defer { session.dismiss() }
        while session.compareImages.count < 2 {
            guard session.compareError.isEmpty else { throw ProbeFailure.comparisonDecode }
            try await wait(deadline)
        }
        // Check the decoder's actual returned times against the indexed frames.
        let times = session.compareTimes
        guard times.count == 2, abs(times[0] - earlier.time) <= 0.002,
              abs(times[1] - current.time) <= 0.002 else { throw ProbeFailure.comparisonTime }
        return .init(target: target, playhead: session.time, framePTS: current.time,
                     seekMS: (sought - start) * 1_000, comparisonMS: (CACurrentMediaTime() - sought) * 1_000,
                     comparisonPTS: times, comparisonUsedReader: session.comparisonUsedReader)
    }
}
