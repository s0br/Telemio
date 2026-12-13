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
    let appAudio: Bool
    let microphone: Bool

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

    var channels: [Sound] {
        [.muted] + (appAudio ? [.app] : []) + (microphone ? [.mic] : []) + (microphone && appAudio ? [.both] : [])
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

    /// The buffer is never reused by a subsequent capture. In-flight callbacks
    /// must recheck the terminal flag before publishing their result.
    func stop() {
        lock.withLock {
            open = false
            frames = []
            bytes = 0
            app = RollingPCM()
            mic = RollingPCM()
            latest = nil
        }
        expiry.cancel()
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
        guard let image = Self.copyBGRA(buffer) else {
            lock.withLock { encoding = false; countDropped += 1 }
            return
        }
        worker.async { [weak self] in
            guard let self, self.isActive else { return }
            let data = autoreleasepool { Self.compress(image) }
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
        if appAudio { appendAudio(pcm, at: start, isMic: false) }
    }

    func appendMicrophone(_ pcm: [Float], at start: Double) {
        if microphone { appendAudio(pcm, at: start, isMic: true) }
    }

    private func appendAudio(_ pcm: [Float], at start: Double, isMic: Bool) {
        guard start.isFinite, start >= 0, start < 1e9, !pcm.isEmpty, pcm.count <= 2 * Self.sampleRate else { return }
        lock.withLock {
            guard open else { return }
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
        guard sound != .muted, channels.contains(sound), start.isFinite, start >= 0, start < 1e9,
              count > 0, count <= Self.sampleRate else { return nil }
        let index = Int((start * Double(Self.sampleRate)).rounded())
        return lock.withLock {
            guard open else { return nil }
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
            return frames.compactMap { time - 3 < $0.time && $0.time <= time ? $0.analysis : nil }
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
            latest = time
            lastHost = clock()
        }
        trim()
    }

    private func trim() {
        guard let latest else { return }
        let edge = latest + max(0, clock() - lastHost)
        cutoff = max(cutoff, edge - Self.duration)
        while let first = frames.first,
              first.time < cutoff || frames.count > Self.frameLimit || bytes > Self.jpegBudget {
            bytes -= frames.removeFirst().jpeg.count
        }
        let sample = Int((cutoff * Double(Self.sampleRate)).rounded(.up))
        app.trim(before: sample)
        mic.trim(before: sample)
    }

    private static func copyBGRA(_ buffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, width <= 2048, height > 0, height <= 2048, row >= width * 4, row <= 8192,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(buffer),
              let provider = CGDataProvider(data: Data(bytes: pixels, count: height * row) as CFData)
        else { return nil }
        let bits = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue).union(.byteOrder32Little)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: row, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bits,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func compress(_ image: CGImage) -> Data? {
        let scale = min(1, 960 / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let bytes = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let scaled = context.makeImage() else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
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
