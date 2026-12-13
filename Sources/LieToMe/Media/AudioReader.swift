import AVFoundation

/// One 16 kHz mono stream per input. Timestamps match the video's presentation
/// timeline. Keep real gaps (including an initial edit) rather than inventing silence.
enum AudioReader {
    enum Failure: String, LocalizedError {
        case noAudio = "No readable audio track in this recording."
        case unsupported = "Could not decode this audio format."
        var errorDescription: String? { rawValue }
    }

    static func read(_ url: URL, deliver: @escaping ([Float], Double) -> Void) async throws {
        try await readPCM(url) { samples, start in deliver(samples, start) }
    }

    static func readPCM(_ url: URL, deliver: @escaping ([Float], Double) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard url.isFileURL else { throw Failure.unsupported }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw Failure.noAudio
        }
        try Task.checkCancellation()
        let formats = try await track.load(.formatDescriptions)
        let rawPCM = !formats.isEmpty && formats.allSatisfy { $0.audioStreamBasicDescription?.mFormatID == kAudioFormatLinearPCM }
        var started = false
        do {
            try await native(asset, track: track, rawPCM: rawPCM) { samples, start in
                started = true
                try await deliver(samples, start)
            }
        } catch {
            // Never duplicate a partial stream or retry a consumer error.
            try Task.checkCancellation()
            guard !rawPCM, !started, !(error is CancellationError), FFmpegAudio.installed != nil else { throw error }
            try await FFmpegAudio.decode(url) { pcm in
                let decoded = AVURLAsset(url: pcm)
                guard let stream = try await decoded.loadTracks(withMediaType: .audio).first else {
                    throw Failure.noAudio
                }
                try await native(decoded, track: stream, rawPCM: true, deliver: deliver)
            }
        }
    }

    private static func native(_ asset: AVURLAsset, track: AVAssetTrack, rawPCM: Bool,
                               deliver: @escaping ([Float], Double) async throws -> Void) async throws {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        // A native PCM track needs no decoder. This path also works in
        // environments where the AVFoundation decode service is unavailable.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: rawPCM ? nil : settings)
        let converter = LivePCMConverter()
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.unsupported }
        reader.add(output)
        try Task.checkCancellation()
        guard reader.startReading() else { throw Failure.unsupported }
        defer { if reader.status == .reading { reader.cancelReading() } }

        var delivered = false
        while true {
            try Task.checkCancellation()
            guard let sample = autoreleasepool(invoking: output.copyNextSampleBuffer) else { break }
            // Output PTS includes movie edit lists, e.g. audio starting later
            // than video. A raw source PTS would move that audio back to zero.
            let pts = sample.outputPresentationTimeStamp.seconds
            guard sample.numSamples > 0, pts.isFinite else { continue }
            guard let rate = sample.formatDescription?.audioStreamBasicDescription?.mSampleRate,
                  rate > 0 else { throw Failure.unsupported }
            // Bound the input while accepting native PCM packets of any length.
            // The consumer completes before we decode another chunk.
            for offset in stride(from: 0, to: sample.numSamples, by: 4096) {
                try Task.checkCancellation()
                let range = offset..<min(sample.numSamples, offset + 4096)
                let valid = try autoreleasepool {
                    try converter.convert(sample, at: pts + Double(offset) / rate, frames: range)
                }
                guard let valid else { continue }
                try await deliver(valid.samples, valid.time)
                delivered = true
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? Failure.unsupported }
        guard delivered else { throw Failure.noAudio }
    }

    static func trimmed(_ samples: [Float], at time: Double) -> (samples: [Float], time: Double)? {
        guard time.isFinite, !samples.isEmpty else { return nil }
        if time >= 0 { return (samples, time) }
        let skip = ceil(-time * 16_000)
        guard skip < Double(samples.count) else { return nil }
        return (Array(samples.dropFirst(Int(skip))), max(0, time + skip / 16_000))
    }
}

/// Queue confined. The microphone uses its native format even if the app audio
/// output is configured differently. Preserve the sample-rate converter state
/// between adjacent buffers, and discard its history on a drop or device change.
final class LivePCMConverter {
    private var converter: AVAudioConverter?
    private var expectedPTS: Double?
    private var nextPTS: Double = 0

    func convert(_ sample: CMSampleBuffer, at pts: Double,
                 frames: Range<Int>? = nil) throws -> (samples: [Float], time: Double)? {
        let range = frames ?? (0..<sample.numSamples)
        guard range.lowerBound >= 0, range.upperBound <= sample.numSamples,
              !range.isEmpty, range.count <= 384_000, pts.isFinite,
              let description = sample.formatDescription,
              let asbd = description.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mChannelsPerFrame > 0, asbd.mChannelsPerFrame <= 32,
              (8000...384_000).contains(asbd.mSampleRate) else { throw AudioReader.Failure.unsupported }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(range.count))
        else { throw AudioReader.Failure.unsupported }
        input.frameLength = input.frameCapacity
        try sample.copyPCMData(fromRange: range, into: input.mutableAudioBufferList)
        return try convert(input, at: pts)
    }

    func convert(_ input: AVAudioPCMBuffer, at pts: Double) throws -> (samples: [Float], time: Double)? {
        let duration = Double(input.frameLength) / input.format.sampleRate
        guard pts.isFinite, duration > 0, duration <= 2 else { throw AudioReader.Failure.unsupported }
        if input.format.sampleRate == 16_000, input.format.channelCount == 1,
           let channel = input.floatChannelData?[0] {
            converter = nil
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(input.frameLength)))
            return AudioReader.trimmed(samples, at: pts)
        }
        if converter?.inputFormat != input.format || abs((expectedPTS ?? pts) - pts) > 0.002
            || abs(nextPTS - pts) > 0.01 {
            guard let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
                  let fresh = AVAudioConverter(from: input.format, to: target) else {
                throw AudioReader.Failure.unsupported
            }
            fresh.primeMethod = .none
            converter = fresh
            nextPTS = pts
        }
        expectedPTS = pts + duration
        guard let converter,
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                            frameCapacity: AVAudioFrameCount(ceil(duration * 16_000)) + 128)
        else { throw AudioReader.Failure.unsupported }
        var pending = true
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            guard pending else { status.pointee = .noDataNow; return nil }
            pending = false
            status.pointee = .haveData
            return input
        }
        guard status != .error, let channel = output.floatChannelData?[0] else {
            throw error ?? AudioReader.Failure.unsupported
        }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        defer { nextPTS += Double(samples.count) / 16_000 }
        return AudioReader.trimmed(samples, at: nextPTS)
    }
}
