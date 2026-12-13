import AVFoundation
import CryptoKit
import ImageIO

/// One ordered stream per source. No CVPixelBuffer is retained after a callback.
final class Analyzer {
    private let detector = FaceDetector()
    private let cuts = SceneCuts()
    private let motion = MotionEngine()
    private var bodyDynamics = BodyDynamics()
    private let captions = CaptionReader()
    private let posture: PostureDetector?
    private var lastCaption = -Double.infinity
    private var previous = -1.0
    private var readCaptions: Bool

    init(readCaptions: Bool = false, includePosture: Bool = false) {
        self.readCaptions = readCaptions
        posture = includePosture ? PostureDetector() : nil
    }

    struct Packet {
        let frame: AnalysisFrame
        let events: [MotionEvent]
        let suggestion: String?
        let costMS: Double
        var captionError: String? = nil
        var boxesOnly = false
    }

    func consume(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, at time: Double) throws -> Packet? {
        guard time.isFinite, time >= 0, time > previous else { return nil }
        previous = time
        let start = CACurrentMediaTime()
        let detections = try detector.detect(buffer, orientation: orientation)
        if cuts.detect(buffer, orientation: orientation, faces: detections) {
            motion.resetTracks()
            posture?.reset()
            bodyDynamics.reset()
        }
        let data = motion.process(detections, at: time)
        var frame = data.frame
        if let posture {
            frame.poses = posture.detect(buffer, orientation: orientation, at: time, faces: frame.faces)
        }
        let posturalEvents = posture == nil ? [] : bodyDynamics.process(frame)
        var suggestion: String?
        var captionError: String?
        if readCaptions, time - lastCaption >= 1 {
            lastCaption = time
            do { suggestion = try captions.read(buffer) }
            catch {
                readCaptions = false
                captionError = "Caption suggestions unavailable. You can enter a quote manually."
            }
        }
        return Packet(frame: frame, events: data.events + posturalEvents, suggestion: suggestion,
                      costMS: (CACurrentMediaTime() - start) * 1_000, captionError: captionError,
                      boxesOnly: detector.boxesOnly)
    }

    struct Batch {
        var frames: [AnalysisFrame] = []
        var events: [MotionEvent] = []
        var through = 0.0
        var duration = 0.0
        var count = 0
        var maxFaces = 0
        var boxesOnly = false
        var costMS = 0.0
    }

    private enum Limit: Error { case reached }

    static func scan(_ url: URL, includePosture: Bool = false, through limit: Double? = nil, deliver: @escaping (Batch) -> Void) async throws {
        let analyzer = Analyzer(includePosture: includePosture)
        var output = Batch()
        var decoded = false
        var lastSent = CACurrentMediaTime()
        do {
            try await VideoReader.read(url) { image, orientation, time, duration in
                if let limit, time > limit { throw Limit.reached }
                guard let packet = try analyzer.consume(image, orientation: orientation, at: time) else { return }
                // A one-frame change matters when stepping or comparing. Keep the
                // timestamp of every sample including frames without visible faces.
                decoded = true
                output.frames.append(packet.frame)
                output.events.append(contentsOf: packet.events)
                output.through = time
                output.boxesOnly = packet.boxesOnly
                output.duration = duration
                output.count += 1
                output.maxFaces = max(output.maxFaces, packet.frame.faces.count)
                output.costMS += packet.costMS
                if CACurrentMediaTime() - lastSent > 0.2 || output.count >= 300 {
                    deliver(output)
                    output = Batch()
                    lastSent = CACurrentMediaTime()
                }
            }
        } catch Limit.reached {}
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
        let identity = url.standardizedFileURL.path
        let hash = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return Recording(title: url.deletingPathExtension().lastPathComponent, url: url, sourceID: "file:" + hash)
    }
}
