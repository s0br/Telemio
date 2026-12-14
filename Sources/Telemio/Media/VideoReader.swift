import AVFoundation
import ImageIO

enum VideoReader {
    private enum ReadError: String, LocalizedError {
        case noVideo = "The file has no video track."
        case unsupported = "The video format cannot be decoded."
        case noFrames = "The video contains no readable frames."
        var errorDescription: String? { rawValue }
    }

    // Nonisolated async work runs on the generic executor. The synchronous consumer
    // supplies backpressure, so even a long recording needs only one frame at a time.
    static func read(_ url: URL, range: Range<Double>? = nil,
                     pixelFormat: OSType = kCVPixelFormatType_32BGRA,
                     preferNativeVideo: Bool = false,
                     decoder: (String) -> Void = { _ in },
                     consume: (CVPixelBuffer, CGImagePropertyOrientation, Double, Double) throws -> Void) async throws {
        // The benchmark opts into tagged NV12. Production requests its format
        // directly and also accepts untagged buffers from older decoders.
        let format = preferNativeVideo ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : pixelFormat
        let native = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let settings = [kCVPixelBufferPixelFormatTypeKey as String: format]
        var started = false
        do {
            try await readSamples(url, outputSettings: settings, range: range) { sample, orientation, time, duration in
                guard let image = sample.imageBuffer else { return }
                if !started {
                    // Check before delivering any frames so a failed native read
                    // can safely retry BGRA without replaying the consumer.
                    if native, PixelBufferSampler(image, requireMatrix: preferNativeVideo) == nil {
                        throw ReadError.unsupported
                    }
                    decoder(CVPixelBufferIsPlanar(image) ? "avfoundation-nv12" : "avfoundation")
                }
                started = true
                try consume(image, orientation, time, duration)
            }
            guard started else { throw ReadError.noFrames }
        } catch {
            // Never replay a partially consumed stream or retry a consumer failure.
            try Task.checkCancellation()
            guard !started, url.isFileURL, !(error is CancellationError) else { throw error }
            if native {
                try await read(url, range: range, decoder: decoder, consume: consume)
                return
            }
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw error }
            let formats = try await track.load(.formatDescriptions)
            if let first = formats.first, CMFormatDescriptionGetMediaSubType(first) == kCMVideoCodecType_JPEG {
                try await readSamples(url, outputSettings: nil, range: range) { sample, orientation, time, duration in
                    let frame = try decodeJPEG(sample)
                    if !started { decoder("imageio") }
                    started = true
                    try consume(frame, orientation, time, duration)
                }
                guard started else { throw ReadError.noFrames }
                return
            }
            let orientation = orientation(for: try await track.load(.preferredTransform))
            let duration = try await asset.load(.duration).seconds
            decoder("ffmpeg")
            try FFmpegVideo.decode(url, range: range) { image, instant in
                try consume(image, orientation, instant, duration.isFinite ? duration : 0)
            }
        }
    }

    // Each Motion JPEG sample is an independent image. Preserve the presentation
    // time, orientation and edit list from the compressed reader on restricted hosts.
    private static func decodeJPEG(_ sample: CMSampleBuffer) throws -> CVPixelBuffer {
        guard let data = sample.dataBuffer, (1...64_000_000).contains(data.dataLength)
        else { throw ReadError.unsupported }
        var bytes = Data(count: data.dataLength)
        let status = bytes.withUnsafeMutableBytes { dest in
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: dest.count, destination: dest.baseAddress!)
        }
        guard status == noErr, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width <= 8192, image.height <= 8192, image.width * image.height <= 36_000_000
        else { throw ReadError.unsupported }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw ReadError.unsupported }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(data: base, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                      CGImageAlphaInfo.premultipliedFirst.rawValue) else { throw ReadError.unsupported }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }

    static func readSamples(_ url: URL, outputSettings: [String: Any]?, range: Range<Double>? = nil,
                            consume: (CMSampleBuffer, CGImagePropertyOrientation, Double, Double) throws -> Void) async throws {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ReadError.noVideo
        }
        let orientation = orientation(for: try await track.load(.preferredTransform))
        let duration = try await asset.load(.duration).seconds
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        if let range {
            guard range.lowerBound >= 0, range.upperBound.isFinite, !range.isEmpty else { throw ReadError.noFrames }
            reader.timeRange = CMTimeRange(start: FrameExport.requestTime(range.lowerBound, indexed: false),
                                           end: FrameExport.requestTime(range.upperBound, indexed: true))
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ReadError.unsupported }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ReadError.unsupported }
        defer { if reader.status == .reading { reader.cancelReading() } }

        while true {
            try Task.checkCancellation()
            let hasSample = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                let time = sample.outputPresentationTimeStamp.seconds
                guard sample.numSamples > 0, time.isFinite else { return true }
                try Task.checkCancellation()
                try consume(sample, orientation, time, duration.isFinite ? duration : 0)
                return true
            }
            if !hasSample { break }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? ReadError.unsupported }
    }

    // Track transforms map stored pixels into top-left display coordinates.
    static func orientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
        let mirrored = t.a * t.d - t.b * t.c < 0
        if abs(t.b) > abs(t.a) {
            if t.b > 0 { return mirrored ? .leftMirrored : .right }
            return mirrored ? .rightMirrored : .left
        }
        if t.a < 0 { return mirrored ? .upMirrored : .down }
        return mirrored ? .downMirrored : .up
    }
}
