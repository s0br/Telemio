import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import QuartzCore

/// One explicitly enabled live session. The capture worker copies at most one
/// BGRA surface into private memory while the encoder is idle. It never holds a
/// ScreenCaptureKit surface across callbacks or builds a backlog on a busy Mac.
final class RollingReplay: @unchecked Sendable {
    static let duration = 15.0
    static let sampleRate = 16_000
    private static let frameLimit = 151
    private static let jpegBudget = 24 * 1024 * 1024
    private var appAudio: Bool
    private var microphone: Bool

    struct Frame: Sendable {
        let jpeg: Data
        let analysis: AnalysisFrame
        var time: Double { analysis.time }

        func image() -> CGImage? {
            guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
    }

    enum Sound: String, CaseIterable, Identifiable {
        case muted = "Muted", app = "App", mic = "Mic", both = "App + mic"
        var id: String { rawValue }
    }

    var channels: [Sound] { lock.withLock { enabledChannels } }

    /// A second sheet or a delayed view dismissal cannot start a second
    /// audio graph, or release a newer player's ownership.
    private struct Playback {
        let id: UUID
        let sound: Sound
        let cancel: @Sendable () -> Void
    }
    private var playback: Playback?

    func claimPlayback(_ id: UUID, sound: Sound, cancel: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            guard open, playback == nil, enabledChannels.contains(sound) else { return false }
            playback = Playback(id: id, sound: sound, cancel: cancel)
            return true
        }
    }

    func releasePlayback(_ id: UUID) {
        lock.withLock { if playback?.id == id { playback = nil } }
    }

    private var enabledChannels: [Sound] {
        [.muted] + (appAudio ? [.app] : []) + (microphone ? [.mic] : []) + (microphone && appAudio ? [.both] : [])
    }

    // A revoked or failed device cannot re-enter via an in-flight callback.
    func disable(_ input: LiveInput) {
        let revoked: Playback? = lock.withLock {
            switch input {
            case .app:
                appAudio = false
                app = RollingPCM()
            case .mic:
                microphone = false
                mic = RollingPCM()
            case .speech: break
            }
            guard let current = playback, !enabledChannels.contains(current.sound) else { return nil }
            playback = nil
            return current
        }
        revoked?.cancel()
    }

    private let lock = NSLock()
    private let worker = DispatchQueue(label: "Telemio.replay.compress", qos: .utility)
    private let expiry: DispatchSourceTimer
    private let clock: @Sendable () -> Double
    private var open = true
    private var encoding = false
    private var lastSubmission = -Double.infinity
    private var frames: [Frame] = []
    private var bytes = 0
    private var app = RollingPCM()
    private var mic = RollingPCM()
    private var latest: Double?
    private var lastHost = 0.0
    private var expiryEdge = 0.0
    private var cutoff = 0.0
    private var countDropped = 0

    init(appAudio: Bool, microphone: Bool, clock: @escaping @Sendable () -> Double = { CACurrentMediaTime() }) {
        self.appAudio = appAudio
        self.microphone = microphone
        self.clock = clock
        expiry = DispatchSource.makeTimerSource(queue: worker)
        // Advance the privacy window even if a source is frozen or minimized.
        expiry.schedule(deadline: .now() + 0.25, repeating: 0.25)
        expiry.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.trim() }
        }
        expiry.resume()
    }

    deinit { expiry.cancel() }

    var isActive: Bool { lock.withLock { open } }
    var retainedByteCount: Int { lock.withLock { bytes + app.byteCount + mic.byteCount } }

    /// The buffer is never reused by a subsequent capture. In-flight callbacks
    /// must recheck the terminal flag before publishing their result.
    func stop() {
        let revoked: Playback? = lock.withLock {
            open = false
            appAudio = false
            microphone = false
            frames = []
            bytes = 0
            app = RollingPCM()
            mic = RollingPCM()
            latest = nil
            expiryEdge = 0
            defer { playback = nil }
            return playback
        }
        expiry.cancel()
        revoked?.cancel()
    }

    func append(_ buffer: CVPixelBuffer, analysis: AnalysisFrame) {
        let time = analysis.time
        guard time.isFinite, time >= 0, time < 1e9 else { return }
        let admitted = lock.withLock {
            guard open, time - lastSubmission >= 0.1 - 0.000001 else { return false }
            advance(to: time)
            guard !encoding, time >= cutoff else { countDropped += 1; return false }
            encoding = true
            lastSubmission = time
            return true
        }
        guard admitted else { return }
        guard let scaled = Self.copyScaledBGRA(buffer) else {
            lock.withLock { encoding = false; countDropped += 1 }
            return
        }
        worker.async { [weak self] in
            guard let self, self.isActive else { return }
            let data = autoreleasepool { Self.compress(scaled) }
            self.lock.withLock {
                self.encoding = false
                guard self.open else { return }
                self.trim()
                guard time >= self.cutoff, let data, data.count <= Self.jpegBudget else {
                    self.countDropped += 1
                    return
                }
                self.frames.append(Frame(jpeg: data, analysis: analysis))
                self.bytes += data.count
                self.trim()
            }
        }
    }

    func appendAppAudio(_ pcm: [Float], at start: Double) {
        appendAudio(pcm, at: start, isMic: false)
    }

    func appendMicrophone(_ pcm: [Float], at start: Double) {
        appendAudio(pcm, at: start, isMic: true)
    }

    private func appendAudio(_ pcm: [Float], at start: Double, isMic: Bool) {
        guard start.isFinite, start >= 0, start < 1e9, !pcm.isEmpty, pcm.count <= 2 * Self.sampleRate else { return }
        lock.withLock {
            guard open, isMic ? microphone : appAudio else { return }
            advance(to: start + Double(pcm.count) / Double(Self.sampleRate))
            let index = Int((start * Double(Self.sampleRate)).rounded())
            let lowerBound = Int((cutoff * Double(Self.sampleRate)).rounded(.up))
            if isMic { mic.insert(pcm, at: index, lowerBound: lowerBound) }
            else { app.insert(pcm, at: index, lowerBound: lowerBound) }
        }
    }

    /// Render only one short output block. Preserve silence in dropped packets,
    /// offsets between inputs and the exact timeline of the first sample.
    func audio(_ sound: Sound, at start: Double, count: Int) -> [Float]? {
        guard sound != .muted, start.isFinite, start >= 0, start < 1e9,
              count > 0, count <= Self.sampleRate else { return nil }
        let index = Int((start * Double(Self.sampleRate)).rounded())
        return lock.withLock {
            guard open, enabledChannels.contains(sound) else { return nil }
            trim()
            var samples = [Float](repeating: 0, count: count)
            let gain: Float = sound == .both ? 0.5 : 1
            if sound != .mic { app.mix(into: &samples, at: index, gain: gain) }
            if sound != .app { mic.mix(into: &samples, at: index, gain: gain) }
            return samples
        }
    }

    struct Window {
        let range: ClosedRange<Double>
        let count: Int
        let dropped: Int
    }

    func window() -> Window? {
        lock.withLock {
            trim()
            guard open, let first = frames.first, let latest else { return nil }
            return Window(range: first.time...max(first.time, latest), count: frames.count, dropped: countDropped)
        }
    }

    /// No lookahead. When capture stalls, drop the picture and its HUD together.
    func frame(at time: Double) -> Frame? {
        lock.withLock {
            trim()
            guard open, time.isFinite, let frame = frames.last(where: { $0.time <= time }),
                  time - frame.time < 0.35 else { return nil }
            return frame
        }
    }

    func history(at time: Double) -> [AnalysisFrame] {
        lock.withLock {
            trim()
            guard open, let current = frames.last(where: { $0.time <= time }) else { return [] }
            return frames.compactMap {
                time - 3 < $0.time && $0.time <= time && $0.analysis.sourceEpoch == current.analysis.sourceEpoch
                    ? $0.analysis : nil
            }
        }
    }

    /// Ordered checkpoint for tests and shutdown diagnostics. No captured media leaves the queue.
    func drain() async {
        await withCheckedContinuation { continuation in
            worker.async { continuation.resume() }
        }
    }

    // The following two methods run under the same lock for all input clocks.
    private func advance(to time: Double) {
        if time > (latest ?? -.infinity) {
            let now = clock()
            // A delayed callback can advance raw PTS without making old media new.
            let previous = latest == nil ? time : expiryEdge + max(0, now - lastHost)
            expiryEdge = max(previous, time)
            latest = time
            lastHost = now
        }
        trim()
    }

    private func trim() {
        guard latest != nil else { return }
        let edge = expiryEdge + max(0, clock() - lastHost)
        cutoff = max(cutoff, edge - Self.duration)
        while let first = frames.first,
              first.time < cutoff || frames.count > Self.frameLimit || bytes > Self.jpegBudget {
            bytes -= frames.removeFirst().jpeg.count
        }
        let sample = Int((cutoff * Double(Self.sampleRate)).rounded(.up))
        app.trim(before: sample)
        mic.trim(before: sample)
    }

    private static func copyScaledBGRA(_ buffer: CVPixelBuffer) -> LiveImageScaler.ScaledBGRA? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, width <= 2048, height > 0, height <= 2048, row >= width * 4, row <= 16384 else { return nil }
        let scale = min(1.0, 960.0 / Double(max(width, height)))
        let w = max(1, Int((Double(width) * scale).rounded()))
        let h = max(1, Int((Double(height) * scale).rounded()))
        return LiveImageScaler.scaledBGRA(from: buffer, targetWidth: w, targetHeight: h, maxDimension: 2048)
    }

    private static func compress(_ scaled: LiveImageScaler.ScaledBGRA) -> Data? {
        guard let image = scaled.makeCGImage(),
              let bytes = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return bytes as Data
    }
}

/// Sparse, forward-only PCM packets. Reject overlapping samples so the same
/// microphone packet can never double the level. No inferred speaker identity.
private struct RollingPCM {
    private struct Packet {
        var start: Int
        var samples: [Float]
        var end: Int { start + samples.count }
    }
    private var packets: [Packet] = []

    var byteCount: Int {
        packets.reduce(0) { $0 + $1.samples.count * MemoryLayout<Float>.stride }
    }

    mutating func insert(_ samples: [Float], at start: Int, lowerBound: Int) {
        let first = max(start, lowerBound, packets.last?.end ?? 0)
        guard first < start + samples.count else { return }
        packets.append(Packet(start: first, samples: Array(samples.dropFirst(first - start))))
        if packets.count > 3200 { packets.removeFirst(packets.count - 3200) }
    }

    mutating func trim(before sample: Int) {
        let expired = packets.prefix { $0.end <= sample }.count
        if expired > 0 { packets.removeFirst(expired) }
        if let first = packets.first, first.start < sample {
            packets[0] = Packet(start: sample, samples: Array(first.samples.dropFirst(sample - first.start)))
        }
    }

    func mix(into output: inout [Float], at start: Int, gain: Float) {
        let end = start + output.count
        for packet in packets where packet.end > start {
            guard packet.start < end else { break }
            for i in max(start, packet.start)..<min(end, packet.end) {
                let x = packet.samples[i - packet.start]
                if x.isFinite { output[i - start] += max(-1, min(1, x)) * gain }
            }
        }
    }
}
