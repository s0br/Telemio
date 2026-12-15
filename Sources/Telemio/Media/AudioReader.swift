import Accelerate
import AVFoundation

/// One 16 kHz mono stream per input. Timestamps match the video's presentation
/// timeline. Keep real gaps (including an initial edit) rather than inventing silence.
enum AudioReader {
    enum Failure: String, LocalizedError {
        case noAudio = "No readable audio track in this recording."
        case missingTrack = "The selected audio track is unavailable."
        case unsupported = "Could not decode this audio format."
        var errorDescription: String? { rawValue }
    }

    static func read(_ url: URL, trackIndex: Int = 0, audit: AudioAudit? = nil, deliver: @escaping ([Float], Double) -> Void) async throws {
        try await readPCM(url, trackIndex: trackIndex, audit: audit) { samples, start in deliver(samples, start) }
    }

    static func readPCM(_ url: URL, trackIndex: Int = 0, audit: AudioAudit? = nil, deliver: @escaping ([Float], Double) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard url.isFileURL else { throw Failure.unsupported }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw Failure.noAudio }
        guard tracks.indices.contains(trackIndex) else { throw Failure.missingTrack }
        let track = tracks[trackIndex]
        try Task.checkCancellation()
        let formats = try await track.load(.formatDescriptions)
        let rawPCM = !formats.isEmpty && formats.allSatisfy { $0.audioStreamBasicDescription?.mFormatID == kAudioFormatLinearPCM }
        var started = false
        do {
            try await native(asset, track: track, rawPCM: rawPCM, audit: audit) { samples, start in
                started = true
                try await deliver(samples, start)
            }
        } catch {
            // Never duplicate a partial stream or retry a consumer error.
            try Task.checkCancellation()
            guard !rawPCM, !started, !(error is CancellationError), FFmpegAudio.installed != nil else { throw error }
            audit?.resetBeforeRetry()
            // A fallback PCM MOV may expose full AAC codec packets or fill
            // empty edits. Keep the source's playable intervals as an outer
            // limit rather than accepting extra lead-in or tail samples.
            let sourceEdits = (try? await track.load(.segments)) ?? []
            try Task.checkCancellation()
            let limits: [Range<Double>]? = sourceEdits.isEmpty ? nil : nonEmptyTargetRanges(sourceEdits)
            try await FFmpegAudio.decode(url, trackID: track.trackID) { pcm in
                let decoded = AVURLAsset(url: pcm)
                guard let stream = try await decoded.loadTracks(withMediaType: .audio).first else {
                    throw Failure.noAudio
                }
                try await native(decoded, track: stream, rawPCM: true, audit: audit,
                                 sourceLimits: limits, deliver: deliver)
            }
        }
    }

    private static func native(_ asset: AVURLAsset, track: AVAssetTrack, rawPCM: Bool, audit: AudioAudit?,
                               sourceLimits: [Range<Double>]? = nil,
                               deliver: @escaping ([Float], Double) async throws -> Void) async throws {
        let segments = (try? await track.load(.segments)) ?? []
        let edits: [Range<Double>]? = segments.contains(where: \.isEmpty)
            ? nonEmptyTargetRanges(segments)
            : nil
        let mediaRanges = intersectEdits(edits, sourceLimits)

        let reader = try AVAssetReader(asset: asset)
        // Decode compressed tracks at their native sample rate and channel count.
        // Requesting AVSampleRateKey inside AVAssetReader triggers CoreMedia's
        // asynchronous internal SRC, whose buffer boundaries and final sample
        // counts vary non-deterministically across identical runs (319 vs 320).
        // A native PCM track needs no decoder and works even when the
        // AVFoundation decode service is unavailable.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: rawPCM ? nil : settings)
        let converter = LivePCMConverter(discontinuityTolerance: LivePCMConverter.recordedDiscontinuityTolerance)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.unsupported }
        reader.add(output)
        try Task.checkCancellation()
        guard reader.startReading() else { throw Failure.unsupported }
        defer { if reader.status == .reading { reader.cancelReading() } }

        var delivered = false
        func deliverBounded(_ samples: [Float], at time: Double) async throws {
            guard !samples.isEmpty else { return }
            for offset in stride(from: 0, to: samples.count, by: 4096) {
                try Task.checkCancellation()
                let end = min(samples.count, offset + 4096)
                let slice = (offset == 0 && end == samples.count) ? samples : Array(samples[offset..<end])
                let start = time + Double(offset) / 16_000
                audit?.observeOutput(slice, at: start)
                try await deliver(slice, start)
                delivered = true
            }
        }

        while true {
            try Task.checkCancellation()
            guard let sample = autoreleasepool(invoking: output.copyNextSampleBuffer) else { break }
            // Output PTS includes movie edit lists, e.g. audio starting later
            // than video. A raw source PTS would move that audio back to zero.
            let pts = sample.outputPresentationTimeStamp.seconds
            guard sample.numSamples > 0, pts.isFinite else { continue }
            guard let asbd = sample.formatDescription?.audioStreamBasicDescription,
                  (8_000...384_000).contains(asbd.mSampleRate) else { throw Failure.unsupported }
            let rate = asbd.mSampleRate
            let frameRanges = clipFrameRanges(pts: pts, count: sample.numSamples, rate: rate, to: mediaRanges)
            for activeRange in frameRanges {
                // Bound the input while accepting native PCM packets of any length.
                // The consumer completes before we decode another chunk.
                for offset in stride(from: activeRange.lowerBound, to: activeRange.upperBound, by: 4096) {
                    try Task.checkCancellation()
                    let range = offset..<min(activeRange.upperBound, offset + 4096)
                    let chunkPTS = pts + Double(offset) / rate
                    audit?.observeInput(count: range.count, rate: rate, at: chunkPTS)
                    let chunks = try autoreleasepool {
                        try converter.convertSegments(sample, at: chunkPTS, frames: range)
                    }
                    for valid in chunks {
                        try await deliverBounded(valid.samples, at: valid.time)
                    }
                }
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? Failure.unsupported }
        if let tail = converter.flush() {
            try await deliverBounded(tail.samples, at: tail.time)
        }
        guard delivered else { throw Failure.noAudio }
    }

    static func nonEmptyTargetRanges(_ segments: [AVAssetTrackSegment]) -> [Range<Double>] {
        let raw = segments.compactMap { segment -> Range<Double>? in
            guard !segment.isEmpty else { return nil }
            let target = segment.timeMapping.target
            let start = target.start.seconds
            let end = target.end.seconds
            guard start.isFinite, end.isFinite, end > start else { return nil }
            return start..<end
        }.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Double>] = []
        for range in raw {
            if let last = merged.last, range.lowerBound <= last.upperBound + 1e-5 {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// Inputs are sorted, disjoint half-open target ranges. Nil means no
    /// extra restriction, whereas [] is an explicitly empty track.
    static func intersectEdits(_ a: [Range<Double>]?, _ b: [Range<Double>]?) -> [Range<Double>]? {
        guard let a else { return b }
        guard let b else { return a }
        var i = 0, j = 0
        var result: [Range<Double>] = []
        while i < a.count && j < b.count {
            let lo = max(a[i].lowerBound, b[j].lowerBound)
            let hi = min(a[i].upperBound, b[j].upperBound)
            if lo < hi { result.append(lo..<hi) }
            if a[i].upperBound <= b[j].upperBound { i += 1 } else { j += 1 }
        }
        return result
    }

    static func clipFrameRanges(pts: Double, count: Int, rate: Double, to ranges: [Range<Double>]?) -> [Range<Int>] {
        guard count > 0, pts.isFinite, rate.isFinite, rate > 0 else { return [] }
        guard let ranges else { return [0..<count] }
        let bufEnd = pts + Double(count) / rate
        // The first sample at or after the boundary. Rounding to nearest
        // could admit an AAC priming sample outside a fractional edit.
        func boundary(_ stamp: Double) -> Int {
            guard stamp > pts else { return 0 }
            guard stamp < bufEnd else { return count }
            let offset = (stamp - pts) * rate
            guard offset < Double(count) else { return count }
            return max(0, Int((offset - 1e-6).rounded(.up)))
        }
        var clipped: [Range<Int>] = []
        for range in ranges {
            guard range.upperBound > pts, range.lowerBound < bufEnd else { continue }
            let lo = boundary(range.lowerBound), hi = boundary(range.upperBound)
            if hi > lo { clipped.append(lo..<hi) }
        }
        return clipped
    }

    static func trimmed(_ samples: [Float], at time: Double) -> (samples: [Float], time: Double)? {
        guard time.isFinite, !samples.isEmpty else { return nil }
        if time >= -1e-9 { return (samples, max(0, time)) }
        let skip = ceil(-time * 16_000)
        guard skip < Double(samples.count) else { return nil }
        return (Array(samples.dropFirst(Int(skip))), max(0, time + skip / 16_000))
    }
}

/// Queue confined. The microphone uses its native format even if the app audio
/// output is configured differently. Preserve the deterministic linear-phase
/// resampler state between adjacent buffers, and discard its history on a drop
/// or device change.
final class LivePCMConverter {
    /// Strict 2 ms continuity bound for recorded container timelines.
    static let recordedDiscontinuityTolerance: Double = 0.002
    /// 15 ms live tolerance absorbs OS callback scheduling jitter (±2–5 ms)
    /// without resetting the resampler or wiping in-progress voice windows,
    /// while still catching real packet drops, clock jumps, and format switches.
    static let liveDiscontinuityTolerance: Double = 0.015

    private let discontinuityTolerance: Double
    private var resampler: PolyphaseResampler?
    private var channelCount: UInt32 = 0
    private var unpacker: AVAudioConverter?
    private var unpackerInputFormat: AVAudioFormat?
    private var cachedPCMBuffer: AVAudioPCMBuffer?
    private var cachedPCMFormat: AVAudioFormat?
    private var scratchFloat: [Float] = []
    private var scratchDoubleA: [Double] = []
    private var scratchDoubleB: [Double] = []

    init(discontinuityTolerance: Double = recordedDiscontinuityTolerance) {
        self.discontinuityTolerance = discontinuityTolerance.isFinite && discontinuityTolerance > 0
            ? discontinuityTolerance
            : Self.recordedDiscontinuityTolerance
    }

    func wouldBreakContinuity(rate: Double, channels: UInt32, at pts: Double) -> Bool {
        guard let resampler else { return false }
        return resampler.inputRate != rate
            || channelCount != channels
            || abs(resampler.expectedInputPTS - pts) > discontinuityTolerance
    }

    /// Flush remaining output samples covered by already-supplied input frames
    /// at the end of a contiguous segment without padding or inventing samples.
    func flush() -> (samples: [Float], time: Double)? {
        defer { resampler = nil }
        guard let tail = resampler?.flush() else { return nil }
        return AudioReader.trimmed(tail.samples, at: tail.time)
    }

    private func pcmBuffer(from sample: CMSampleBuffer, at pts: Double,
                           frames: Range<Int>? = nil) throws -> AVAudioPCMBuffer {
        let range = frames ?? (0..<sample.numSamples)
        guard range.lowerBound >= 0, range.upperBound <= sample.numSamples,
              !range.isEmpty, range.count <= 384_000, pts.isFinite,
              let description = sample.formatDescription,
              let asbd = description.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mChannelsPerFrame > 0, asbd.mChannelsPerFrame <= 32,
              (8000...384_000).contains(asbd.mSampleRate) else { throw AudioReader.Failure.unsupported }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let needed = AVAudioFrameCount(range.count)
        let input: AVAudioPCMBuffer
        if let existing = cachedPCMBuffer, cachedPCMFormat == format, existing.frameCapacity >= needed {
            input = existing
        } else {
            guard let created = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: needed)
            else { throw AudioReader.Failure.unsupported }
            cachedPCMBuffer = created
            cachedPCMFormat = format
            input = created
        }
        input.frameLength = needed
        try sample.copyPCMData(fromRange: range, into: input.mutableAudioBufferList)
        return input
    }

    /// Convert one buffer, flushing the prior contiguous segment's valid tail
    /// before starting a fresh segment on a true discontinuity or format change.
    func convertSegments(_ sample: CMSampleBuffer, at pts: Double,
                         frames: Range<Int>? = nil) throws -> [(samples: [Float], time: Double)] {
        let input = try pcmBuffer(from: sample, at: pts, frames: frames)
        return try convertSegments(input, at: pts)
    }

    func convertSegments(_ input: AVAudioPCMBuffer, at pts: Double) throws -> [(samples: [Float], time: Double)] {
        let rate = input.format.sampleRate
        let channels = input.format.channelCount
        let frameCount = Int(input.frameLength)
        let duration = Double(frameCount) / rate
        guard pts.isFinite, frameCount > 0, duration > 0, duration <= 2,
              channels > 0, channels <= 32, (8000...384_000).contains(rate) else {
            throw AudioReader.Failure.unsupported
        }

        let mono = try extractMono(input)
        var chunks: [(samples: [Float], time: Double)] = []
        if resampler == nil || wouldBreakContinuity(rate: rate, channels: channels, at: pts) {
            if let tail = flush() {
                chunks.append(tail)
            }
            resampler = PolyphaseResampler(inputRate: rate, originPTS: pts)
            channelCount = channels
        }
        if let chunk = resampler?.push(mono: mono),
           let trimmed = AudioReader.trimmed(chunk.samples, at: chunk.time) {
            chunks.append(trimmed)
        }
        return chunks
    }

    func convert(_ sample: CMSampleBuffer, at pts: Double,
                 frames: Range<Int>? = nil) throws -> (samples: [Float], time: Double)? {
        let input = try pcmBuffer(from: sample, at: pts, frames: frames)
        return try convert(input, at: pts)
    }

    func convert(_ input: AVAudioPCMBuffer, at pts: Double) throws -> (samples: [Float], time: Double)? {
        let rate = input.format.sampleRate
        let channels = input.format.channelCount
        let frameCount = Int(input.frameLength)
        let duration = Double(frameCount) / rate
        guard pts.isFinite, frameCount > 0, duration > 0, duration <= 2,
              channels > 0, channels <= 32, (8000...384_000).contains(rate) else {
            throw AudioReader.Failure.unsupported
        }

        let mono = try extractMono(input)
        if resampler == nil || wouldBreakContinuity(rate: rate, channels: channels, at: pts) {
            resampler = PolyphaseResampler(inputRate: rate, originPTS: pts)
            channelCount = channels
        }
        guard let chunk = resampler?.push(mono: mono) else { return nil }
        return AudioReader.trimmed(chunk.samples, at: chunk.time)
    }

    /// Equal-weight channel average into Float32 mono. Anti-phase stereo cancels
    /// exactly to digital zero; non-finite samples propagate cleanly.
    private func extractMono(_ input: AVAudioPCMBuffer) throws -> [Float] {
        let count = Int(input.frameLength)
        let channels = Int(input.format.channelCount)
        let interleaved = input.format.isInterleaved
        let isBigEndian = (input.format.streamDescription.pointee.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0

        if !isBigEndian, let fData = input.floatChannelData {
            return Self.mixFloat(fData, channels: channels, frames: count, interleaved: interleaved)
        }

        if !isBigEndian, let i16Data = input.int16ChannelData {
            var scale = (1.0 / 32_768.0) / Float(channels)
            let length = vDSP_Length(count)
            if channels == 1 {
                return [Float](unsafeUninitializedCapacity: count) { dst, initialized in
                    guard let base = dst.baseAddress else { initialized = 0; return }
                    vDSP_vflt16(i16Data[0], 1, base, 1, length)
                    vDSP_vsmul(base, 1, &scale, base, 1, length)
                    initialized = count
                }
            }
            if interleaved && channels == 2 {
                // Single-pass 4-frame NEON stereo Int16 deinterleave + downmix:
                // avoids strided vDSP_vflt16 and scratch buffer round-trips.
                let src = i16Data[0]
                return [Float](unsafeUninitializedCapacity: count) { dst, initialized in
                    guard let out = dst.baseAddress else { initialized = 0; return }
                    let sVec = SIMD4<Float>(repeating: scale)
                    let vecEnd = count & ~3
                    var i = 0
                    let outRaw = UnsafeMutableRawPointer(out)
                    while i < vecEnd {
                        let p = src.advanced(by: i &* 2)
                        let l = SIMD4<Float>(Float(p[0]), Float(p[2]), Float(p[4]), Float(p[6]))
                        let r = SIMD4<Float>(Float(p[1]), Float(p[3]), Float(p[5]), Float(p[7]))
                        outRaw.storeBytes(of: (l + r) * sVec, toByteOffset: i &* 4, as: SIMD4<Float>.self)
                        i &+= 4
                    }
                    while i < count {
                        let base = i &* 2
                        out[i] = (Float(src[base]) + Float(src[base &+ 1])) * scale
                        i &+= 1
                    }
                    initialized = count
                }
            }
            if !interleaved {
                let stride = vDSP_Stride(interleaved ? channels : 1)
                func src(_ c: Int) -> UnsafePointer<Int16> {
                    interleaved ? UnsafePointer(i16Data[0]).advanced(by: c) : UnsafePointer(i16Data[c])
                }
                if scratchFloat.count < count { scratchFloat = [Float](repeating: 0, count: count) }
                return [Float](unsafeUninitializedCapacity: count) { dst, initialized in
                    guard let out = dst.baseAddress else { initialized = 0; return }
                    scratchFloat.withUnsafeMutableBufferPointer { tmpBuf in
                        guard let tmp = tmpBuf.baseAddress else { return }
                        vDSP_vflt16(src(0), stride, out, 1, length)
                        vDSP_vflt16(src(1), stride, tmp, 1, length)
                        if channels == 2 {
                            vDSP_vasm(out, 1, tmp, 1, &scale, out, 1, length)
                        } else {
                            vDSP_vadd(out, 1, tmp, 1, out, 1, length)
                            for c in 2..<channels {
                                vDSP_vflt16(src(c), stride, tmp, 1, length)
                                vDSP_vadd(out, 1, tmp, 1, out, 1, length)
                            }
                            vDSP_vsmul(out, 1, &scale, out, 1, length)
                        }
                    }
                    initialized = count
                }
            }
            var mono = [Float](repeating: 0, count: count)
            let src = i16Data[0]
            for i in 0..<count {
                var sum: Float = 0
                let base = i * channels
                for c in 0..<channels { sum += Float(src[base + c]) }
                mono[i] = sum * scale
            }
            return mono
        }

        if !isBigEndian, let i32Data = input.int32ChannelData {
            var scale = (1.0 / 2_147_483_648.0) / Double(channels)
            let length = vDSP_Length(count)
            if !interleaved || channels <= 2 {
                let stride = vDSP_Stride(interleaved ? channels : 1)
                func src(_ c: Int) -> UnsafePointer<Int32> {
                    interleaved ? UnsafePointer(i32Data[0]).advanced(by: c) : UnsafePointer(i32Data[c])
                }
                if scratchDoubleA.count < count { scratchDoubleA = [Double](repeating: 0, count: count) }
                if channels > 1 && scratchDoubleB.count < count { scratchDoubleB = [Double](repeating: 0, count: count) }
                return [Float](unsafeUninitializedCapacity: count) { dst, initialized in
                    guard let out = dst.baseAddress else { initialized = 0; return }
                    scratchDoubleA.withUnsafeMutableBufferPointer { bufA in
                        guard let ptrA = bufA.baseAddress else { return }
                        vDSP_vflt32D(src(0), stride, ptrA, 1, length)
                        if channels > 1 {
                            scratchDoubleB.withUnsafeMutableBufferPointer { bufB in
                                guard let ptrB = bufB.baseAddress else { return }
                                for c in 1..<channels {
                                    vDSP_vflt32D(src(c), stride, ptrB, 1, length)
                                    vDSP_vaddD(ptrA, 1, ptrB, 1, ptrA, 1, length)
                                }
                            }
                        }
                        vDSP_vsmulD(ptrA, 1, &scale, ptrA, 1, length)
                        vDSP_vdpsp(ptrA, 1, out, 1, length)
                    }
                    initialized = count
                }
            }
            var mono = [Float](repeating: 0, count: count)
            let src = i32Data[0]
            for i in 0..<count {
                var sum: Double = 0
                let base = i * channels
                for c in 0..<channels { sum += Double(src[base + c]) }
                mono[i] = Float(sum * scale)
            }
            return mono
        }

        // Exotic PCM bit layout (e.g., Int24, Float64, BigEndian): unpack 1:1
        // at the exact same native sample rate and channel count (zero SRC).
        if unpackerInputFormat != input.format {
            guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: input.format.sampleRate,
                                             channels: input.format.channelCount,
                                             interleaved: false),
                  let fresh = AVAudioConverter(from: input.format, to: target) else {
                throw AudioReader.Failure.unsupported
            }
            fresh.primeMethod = .none
            unpacker = fresh
            unpackerInputFormat = input.format
        }
        guard let unpacker,
              let unpacked = AVAudioPCMBuffer(pcmFormat: unpacker.outputFormat,
                                              frameCapacity: input.frameLength) else {
            throw AudioReader.Failure.unsupported
        }
        var pending = true
        var error: NSError?
        let status = unpacker.convert(to: unpacked, error: &error) { _, status in
            guard pending else { status.pointee = .noDataNow; return nil }
            pending = false
            status.pointee = .haveData
            return input
        }
        guard status != .error, unpacked.frameLength == input.frameLength,
              let fData = unpacked.floatChannelData else {
            throw error ?? AudioReader.Failure.unsupported
        }
        return Self.mixFloat(fData, channels: channels, frames: count, interleaved: false)
    }

    /// Inputs have already passed the frame and channel bounds in convert().
    /// Preserve channel order and the same arithmetic as the scalar average.
    private static func mixFloat(_ channelsData: UnsafePointer<UnsafeMutablePointer<Float>>,
                                 channels: Int, frames: Int, interleaved: Bool) -> [Float] {
        let first = channelsData[0]
        guard channels > 1 else { return Array(UnsafeBufferPointer(start: first, count: frames)) }
        // Wide interleaved strides are faster with the existing contiguous loop.
        if interleaved && channels > 2 {
            let inv = 1 / Float(channels)
            var mono = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += first[i * channels + c] }
                mono[i] = sum * inv
            }
            return mono
        }
        let stride = vDSP_Stride(interleaved ? channels : 1)
        let length = vDSP_Length(frames)
        var weight = 1 / Float(channels)
        func source(_ index: Int) -> UnsafeMutablePointer<Float> {
            interleaved ? first.advanced(by: index) : channelsData[index]
        }
        return [Float](unsafeUninitializedCapacity: frames) { buffer, initialized in
            guard let dst = buffer.baseAddress else { initialized = 0; return }
            if channels == 2 {
                vDSP_vasm(first, stride, source(1), stride, &weight, dst, 1, length)
            } else {
                vDSP_vadd(first, stride, source(1), stride, dst, 1, length)
                for channel in 2..<channels {
                    vDSP_vadd(dst, 1, source(channel), stride, dst, 1, length)
                }
                vDSP_vsmul(dst, 1, &weight, dst, 1, length)
            }
            initialized = frames
        }
    }
}

/// Deterministic, chunk-size-invariant, linear-phase Blackman-windowed sinc
/// polyphase resampler to 16 kHz mono. Zero group delay relative to source PTS;
/// exact integer output counts without padding or inventing samples.
private final class PolyphaseResampler {
    static let outputRate: Double = 16_000.0
    static let outputRateInt: Int64 = 16_000
    private static let halfWidthOut = 8 // 0.5 ms half-width at 16 kHz

    let inputRate: Double
    let originPTS: Double
    private let isIdentity: Bool
    private let ratio: Double
    private let cutoffRatio: Double
    private let kernelRadius: Double
    private let radiusInt: Int

    private let stepNum: Int64
    private let phases: Int64
    private let tapCount: Int
    private let flatKernels: [Float]

    private var buffer: [Float] = []
    private var bufferHead = 0
    private var bufferBaseIndex: Int64 = 0
    private(set) var totalInputFrames: Int64 = 0
    private(set) var nextOutputIndex: Int64 = 0

    var expectedInputPTS: Double {
        originPTS + Double(totalInputFrames) / inputRate
    }

    init(inputRate: Double, originPTS: Double) {
        self.inputRate = inputRate
        self.originPTS = originPTS
        self.isIdentity = abs(inputRate - Self.outputRate) < 1e-9
        self.ratio = inputRate / Self.outputRate
        self.cutoffRatio = min(1.0, Self.outputRate / inputRate)
        self.kernelRadius = Double(Self.halfWidthOut) * max(1.0, self.ratio)
        let rInt = Int(ceil(self.kernelRadius))
        self.radiusInt = rInt
        let width = 2 * rInt + 2
        self.tapCount = width

        let roundedRate = Int64(inputRate.rounded())
        if !isIdentity && abs(inputRate - Double(roundedRate)) < 1e-9 && roundedRate > 0 {
            let g = Self.gcd(roundedRate, Self.outputRateInt)
            let sNum = roundedRate / g
            let pCount = Self.outputRateInt / g
            if pCount <= 1024 {
                self.stepNum = sNum
                self.phases = pCount
                var flat = [Float](repeating: 0, count: Int(pCount) * width)
                let cut = self.cutoffRatio
                let rad = self.kernelRadius
                for p in 0..<Int(pCount) {
                    let frac = Double(p) / Double(pCount)
                    let base = p * width
                    var wsum = 0.0
                    for t in 0..<width {
                        let offset = t - rInt
                        let d = Double(offset) - frac
                        if abs(d) < rad {
                            let w = Self.sinc(d * cut) * Self.blackman(d / rad)
                            flat[base + t] = Float(w)
                            wsum += w
                        }
                    }
                    if wsum > 0 {
                        let inv = Float(1.0 / wsum)
                        for t in 0..<width { flat[base + t] *= inv }
                    }
                }
                self.flatKernels = flat
                return
            }
        }
        self.stepNum = 0
        self.phases = 0
        self.flatKernels = []
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var x = abs(a), y = abs(b)
        while y != 0 { let r = x % y; x = y; y = r }
        return x == 0 ? 1 : x
    }

    @inline(__always)
    private static func sinc(_ x: Double) -> Double {
        if abs(x) < 1e-12 { return 1.0 }
        let px = Double.pi * x
        return sin(px) / px
    }

    @inline(__always)
    private static func blackman(_ u: Double) -> Double {
        let a = Double.pi * (u + 1.0)
        return 0.42 - 0.5 * cos(a) + 0.08 * cos(2.0 * a)
    }

    private func expectedOutputCount(forInputFrames n: Int64) -> Int64 {
        guard n > 0 else { return 0 }
        if isIdentity { return n }
        let rateInt = Int64(inputRate.rounded())
        if abs(inputRate - Double(rateInt)) < 1e-9 && rateInt > 0 {
            let (q, r) = n.quotientAndRemainder(dividingBy: rateInt)
            return q * Self.outputRateInt + (r * Self.outputRateInt) / rateInt
        }
        return Int64(floor(Double(n) * Self.outputRate / inputRate + 1e-9))
    }

    func push(mono: [Float]) -> (samples: [Float], time: Double)? {
        guard !mono.isEmpty else { return nil }
        if isIdentity {
            let t = originPTS + Double(nextOutputIndex) / Self.outputRate
            nextOutputIndex += Int64(mono.count)
            totalInputFrames += Int64(mono.count)
            return (mono, t)
        }
        buffer.append(contentsOf: mono)
        totalInputFrames += Int64(mono.count)
        let lastAvailable = totalInputFrames - 1
        let maxExact = expectedOutputCount(forInputFrames: totalInputFrames) - 1
        let readyLimit = lastAvailable - Int64(radiusInt + 1)
        let maxK: Int64
        if readyLimit < 0 {
            maxK = -1
        } else if phases > 0 {
            maxK = ((readyLimit + 1) * phases - 1) / stepNum
        } else {
            maxK = Int64(floor(Double(readyLimit) / ratio))
        }
        let limit = min(maxK, maxExact)
        guard limit >= nextOutputIndex else { return nil }
        return emit(through: limit)
    }

    func flush() -> (samples: [Float], time: Double)? {
        if isIdentity { return nil }
        let totalOut = expectedOutputCount(forInputFrames: totalInputFrames)
        guard totalOut > nextOutputIndex else { return nil }
        let result = emit(through: totalOut - 1)
        buffer.removeAll(keepingCapacity: false)
        bufferHead = 0
        return result
    }

    private func emit(through lastK: Int64) -> (samples: [Float], time: Double) {
        let startK = nextOutputIndex
        let count = Int(lastK - startK + 1)
        let lastInput = totalInputFrames - 1
        let rInt = Int64(radiusInt)
        let indexOffset = Int64(bufferHead) - bufferBaseIndex

        let out: [Float]
        if phases > 0 {
            let sNum = stepNum
            let pCount = phases
            let width = tapCount
            out = [Float](unsafeUninitializedCapacity: count) { outBuf, initialized in
                guard let dst = outBuf.baseAddress else { initialized = 0; return }
                buffer.withUnsafeBufferPointer { bufPtr in
                    let buf = bufPtr.baseAddress!
                    flatKernels.withUnsafeBufferPointer { kAllPtr in
                        let kAll = kAllPtr.baseAddress!

                        @inline(__always)
                        func boundarySample(startIn: Int64, kBase: UnsafePointer<Float>) -> Float {
                            var sum = 0.0
                            var wsum = 0.0
                            for t in 0..<width {
                                let j = startIn + Int64(t)
                                if j < 0 || j > lastInput { continue }
                                let s = buf[Int(j + indexOffset)]
                                if !s.isFinite { return .nan }
                                let w = Double(kBase[t])
                                sum += Double(s) * w
                                wsum += w
                            }
                            return wsum > 0 ? Float(sum / wsum) : 0
                        }

                        @inline(__always)
                        func dotProductNEON(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, count n: Int) -> Float {
                            var acc0 = SIMD4<Float>.zero
                            var acc1 = SIMD4<Float>.zero
                            var acc2 = SIMD4<Float>.zero
                            var acc3 = SIMD4<Float>.zero
                            var i = 0
                            let vecEnd16 = n & ~15
                            let aRaw = UnsafeRawPointer(a)
                            let bRaw = UnsafeRawPointer(b)
                            while i < vecEnd16 {
                                let off0 = i &* 4
                                acc0.addProduct(
                                    aRaw.loadUnaligned(fromByteOffset: off0, as: SIMD4<Float>.self),
                                    bRaw.loadUnaligned(fromByteOffset: off0, as: SIMD4<Float>.self)
                                )
                                acc1.addProduct(
                                    aRaw.loadUnaligned(fromByteOffset: off0 &+ 16, as: SIMD4<Float>.self),
                                    bRaw.loadUnaligned(fromByteOffset: off0 &+ 16, as: SIMD4<Float>.self)
                                )
                                acc2.addProduct(
                                    aRaw.loadUnaligned(fromByteOffset: off0 &+ 32, as: SIMD4<Float>.self),
                                    bRaw.loadUnaligned(fromByteOffset: off0 &+ 32, as: SIMD4<Float>.self)
                                )
                                acc3.addProduct(
                                    aRaw.loadUnaligned(fromByteOffset: off0 &+ 48, as: SIMD4<Float>.self),
                                    bRaw.loadUnaligned(fromByteOffset: off0 &+ 48, as: SIMD4<Float>.self)
                                )
                                i &+= 16
                            }
                            let vecEnd4 = n & ~3
                            while i < vecEnd4 {
                                let off = i &* 4
                                acc0.addProduct(
                                    aRaw.loadUnaligned(fromByteOffset: off, as: SIMD4<Float>.self),
                                    bRaw.loadUnaligned(fromByteOffset: off, as: SIMD4<Float>.self)
                                )
                                i &+= 4
                            }
                            let sum4 = (acc0 + acc1) + (acc2 + acc3)
                            var total = (sum4[0] + sum4[1]) + (sum4[2] + sum4[3])
                            while i < n {
                                total += a[i] * b[i]
                                i &+= 1
                            }
                            return total
                        }

                        if pCount == 1 {
                            let loK = max(startK, (rInt + sNum - 1) / sNum)
                            let maxIn = lastInput - Int64(width - 1) + rInt
                            let hiK = maxIn < 0 ? -1 : min(lastK, maxIn / sNum)
                            if loK <= hiK {
                                let prefixEnd = Int(loK - startK)
                                for idx in 0..<prefixEnd {
                                    let startIn = (startK + Int64(idx)) * sNum - rInt
                                    dst[idx] = boundarySample(startIn: startIn, kBase: kAll)
                                }
                                let suffixStart = Int(hiK - startK + 1)
                                let step = Int(sNum)
                                var bOff = Int(loK * sNum - rInt + indexOffset)
                                for idx in prefixEnd..<suffixStart {
                                    dst[idx] = dotProductNEON(buf.advanced(by: bOff), kAll, count: width)
                                    bOff &+= step
                                }
                                for idx in suffixStart..<count {
                                    let startIn = (startK + Int64(idx)) * sNum - rInt
                                    dst[idx] = boundarySample(startIn: startIn, kBase: kAll)
                                }
                            } else {
                                for idx in 0..<count {
                                    let startIn = (startK + Int64(idx)) * sNum - rInt
                                    dst[idx] = boundarySample(startIn: startIn, kBase: kAll)
                                }
                            }
                        } else {
                            for idx in 0..<count {
                                let k = startK + Int64(idx)
                                let prod = k * sNum
                                let cInt = prod / pCount
                                let p = Int(prod % pCount)
                                let startIn = cInt - rInt
                                let endIn = startIn + Int64(width - 1)
                                let kBase = kAll.advanced(by: p * width)
                                if startIn >= 0 && endIn <= lastInput {
                                    let bOff = Int(startIn + indexOffset)
                                    dst[idx] = dotProductNEON(buf.advanced(by: bOff), kBase, count: width)
                                } else {
                                    dst[idx] = boundarySample(startIn: startIn, kBase: kBase)
                                }
                            }
                        }
                    }
                }
                initialized = count
            }
        } else {
            let rad = kernelRadius
            let cut = cutoffRatio
            out = [Float](unsafeUninitializedCapacity: count) { outBuf, initialized in
                guard let dst = outBuf.baseAddress else { initialized = 0; return }
                for idx in 0..<count {
                    let k = startK + Int64(idx)
                    let center = Double(k) * ratio
                    let cInt = Int64(center.rounded(.down))
                    let lo = max(Int64(0), cInt - rInt)
                    let hi = min(lastInput, cInt + rInt + 1)
                    var sum = 0.0
                    var wsum = 0.0
                    for j in lo...hi {
                        let d = Double(j) - center
                        if abs(d) >= rad { continue }
                        let s = buffer[Int(j + indexOffset)]
                        if !s.isFinite { sum = .nan; break }
                        let w = Self.sinc(d * cut) * Self.blackman(d / rad)
                        sum += Double(s) * w
                        wsum += w
                    }
                    dst[idx] = sum.isNaN ? .nan : (wsum > 0 ? Float(sum / wsum) : 0)
                }
                initialized = count
            }
        }

        nextOutputIndex = lastK + 1
        let keepFrom: Int64
        if phases > 0 {
            keepFrom = max(Int64(0), (nextOutputIndex * stepNum) / phases - rInt)
        } else {
            keepFrom = max(Int64(0), Int64(floor(Double(nextOutputIndex) * ratio)) - rInt)
        }
        if keepFrom > bufferBaseIndex {
            let advance = min(buffer.count - bufferHead, Int(keepFrom - bufferBaseIndex))
            if advance > 0 {
                bufferHead += advance
                bufferBaseIndex += Int64(advance)
                if bufferHead >= 4096 {
                    buffer.removeFirst(bufferHead)
                    bufferHead = 0
                }
            }
        }
        return (out, originPTS + Double(startK) / Self.outputRate)
    }
}
