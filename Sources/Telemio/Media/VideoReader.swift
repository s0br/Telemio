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
        var started = false
        var preloaded: (AVURLAsset, AVAssetTrack)?
        if !preferNativeVideo {
            try Task.checkCancellation()
            let probeAsset = AVURLAsset(url: url)
            if let track = try? await probeAsset.loadTracks(withMediaType: .video).first {
                preloaded = (probeAsset, track)
                if let formats = try? await track.load(.formatDescriptions),
                   formats.count == 1, let first = formats.first,
                   CMFormatDescriptionGetMediaSubType(first) == kCMVideoCodecType_JPEG {
                    let dims = CMVideoFormatDescriptionGetDimensions(first)
                    if dims.width > 0 && dims.height > 0 && Int(dims.width) * Int(dims.height) <= 250_000 {
                        do {
                            try await readJPEGParallel(asset: probeAsset, track: track, format: first,
                                                       range: range, decoder: decoder, started: &started,
                                                       consume: consume)
                            guard started else { throw ReadError.noFrames }
                            return
                        } catch {
                            try Task.checkCancellation()
                            guard !started, !(error is CancellationError) else { throw error }
                            // Fall through to standard AVAssetReader/FFmpeg path if ImageIO failed before frame 0.
                        }
                    }
                }
            }
        }
        let settings = [kCVPixelBufferPixelFormatTypeKey as String: format]
        do {
            let sampleConsumer: (CMSampleBuffer, CGImagePropertyOrientation, Double, Double) throws -> Void = { sample, orientation, time, duration in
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
            if let (asset, track) = preloaded {
                try await readSamples(asset: asset, track: track, outputSettings: settings, range: range, consume: sampleConsumer)
            } else {
                try await readSamples(url, outputSettings: settings, range: range, consume: sampleConsumer)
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

    private static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()

    private final class JPEGDecodeCoordinator: @unchecked Sendable {
        struct Packet: Sendable {
            let seq: Int
            let data: Data
            let time: Double
        }
        struct Decoded: @unchecked Sendable {
            let buffer: CVPixelBuffer
            let time: Double
        }

        private let condition = NSCondition()
        private let workerQueue = DispatchQueue(label: "Telemio.VideoReader.jpeg",
                                                qos: .userInitiated, attributes: .concurrent)
        private let maxInFlight: Int
        private let workerLimit: Int
        private let useSurfaces: Bool

        private let reader: AVAssetReader
        private let output: AVAssetReaderTrackOutput
        private var pending: [Packet] = []
        private var pendingHead = 0
        private var ready: [Int: Decoded] = [:]
        private var inFlight = 0
        private var activeWorkers = 0
        private var producerDone = false
        private var stopped = false
        private var failure: Error?
        private var poolLock = NSLock()
        private var pool: CVPixelBufferPool?
        private var poolSize: (Int, Int) = (0, 0)

        init(reader: AVAssetReader, output: AVAssetReaderTrackOutput,
             maxInFlight: Int, workerLimit: Int, useSurfaces: Bool) {
            self.reader = reader
            self.output = output
            self.maxInFlight = maxInFlight
            self.workerLimit = workerLimit
            self.useSurfaces = useSurfaces
        }

        func startProducer() {
            DispatchQueue.global(qos: .userInitiated).async {
                var readerErr: Error?
                defer {
                    if self.reader.status == .reading { self.reader.cancelReading() }
                    self.finishProducer(error: readerErr)
                }
                var seq = 0
                while true {
                    let keepGoing: Bool = autoreleasepool {
                        guard let sample = self.output.copyNextSampleBuffer() else { return false }
                        let time = sample.outputPresentationTimeStamp.seconds
                        guard sample.numSamples > 0, time.isFinite else { return true }
                        guard let block = sample.dataBuffer, (1...64_000_000).contains(block.dataLength) else {
                            readerErr = ReadError.unsupported
                            return false
                        }
                        var data = Data(count: block.dataLength)
                        let status = data.withUnsafeMutableBytes { dest in
                            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: dest.count, destination: dest.baseAddress!)
                        }
                        guard status == noErr else {
                            readerErr = ReadError.unsupported
                            return false
                        }
                        let pushed = self.push(.init(seq: seq, data: data, time: time))
                        seq += 1
                        return pushed
                    }
                    if !keepGoing { break }
                }
                if readerErr == nil && self.reader.status != .completed && self.reader.status != .cancelled {
                    readerErr = self.reader.error ?? ReadError.unsupported
                }
            }
        }

        func push(_ packet: Packet) -> Bool {
            condition.lock()
            while !stopped && inFlight >= maxInFlight {
                condition.wait(until: Date(timeIntervalSinceNow: 0.02))
            }
            if stopped {
                condition.unlock()
                return false
            }
            inFlight += 1
            pending.append(packet)
            spawnWorkersLocked()
            condition.unlock()
            return true
        }

        func finishProducer(error: Error?) {
            condition.lock()
            if let error, failure == nil { failure = error; stopped = true }
            producerDone = true
            condition.broadcast()
            condition.unlock()
        }

        func next(seq: Int) throws -> Decoded? {
            condition.lock()
            while true {
                if let item = ready.removeValue(forKey: seq) {
                    inFlight -= 1
                    condition.broadcast()
                    condition.unlock()
                    return item
                }
                if let err = failure {
                    condition.unlock()
                    throw err
                }
                if stopped || Task.isCancelled {
                    stopped = true
                    condition.broadcast()
                    condition.unlock()
                    throw CancellationError()
                }
                if producerDone && activeWorkers == 0 && pendingHead >= pending.count {
                    condition.unlock()
                    return nil
                }
                condition.wait(until: Date(timeIntervalSinceNow: 0.02))
            }
        }

        func cancel() {
            condition.lock()
            stopped = true
            pending.removeAll(keepingCapacity: false)
            pendingHead = 0
            ready.removeAll(keepingCapacity: false)
            condition.broadcast()
            while activeWorkers > 0 || !producerDone {
                condition.wait(until: Date(timeIntervalSinceNow: 0.02))
            }
            condition.unlock()
        }

        private func spawnWorkersLocked() {
            while !stopped && activeWorkers < workerLimit && pendingHead < pending.count {
                activeWorkers += 1
                workerQueue.async { self.workerLoop() }
            }
        }

        private func acquireBuffer(width: Int, height: Int) -> CVPixelBuffer? {
            poolLock.lock()
            if pool == nil || poolSize.0 != width || poolSize.1 != height {
                var newPool: CVPixelBufferPool?
                var pbAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height
                ]
                if useSurfaces {
                    pbAttrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [:]
                    pbAttrs[kCVPixelBufferMetalCompatibilityKey as String] = true
                }
                let poolAttrs: [String: Any] = [
                    kCVPixelBufferPoolMinimumBufferCountKey as String: maxInFlight + 2
                ]
                if CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary,
                                           pbAttrs as CFDictionary, &newPool) == kCVReturnSuccess {
                    pool = newPool
                    poolSize = (width, height)
                }
            }
            let currentPool = pool
            poolLock.unlock()

            var buffer: CVPixelBuffer?
            if let currentPool,
               CVPixelBufferPoolCreatePixelBuffer(nil, currentPool, &buffer) == kCVReturnSuccess,
               let buffer {
                return buffer
            }
            var fallback: CVPixelBuffer?
            var attrs: [String: Any] = [:]
            if useSurfaces {
                attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [:]
                attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
            }
            guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                      attrs.isEmpty ? nil : attrs as CFDictionary, &fallback) == kCVReturnSuccess else {
                return nil
            }
            return fallback
        }

        private func workerLoop() {
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let decodeOpts = [kCGImageSourceShouldCacheImmediately as String: true] as CFDictionary
            while true {
                condition.lock()
                if stopped || pendingHead >= pending.count {
                    activeWorkers -= 1
                    condition.broadcast()
                    condition.unlock()
                    return
                }
                let packet = pending[pendingHead]
                pendingHead += 1
                if pendingHead >= 32 && pendingHead * 2 >= pending.count {
                    pending.removeFirst(pendingHead)
                    pendingHead = 0
                }
                condition.unlock()

                let result: Result<CVPixelBuffer, Error> = autoreleasepool {
                    guard let source = CGImageSourceCreateWithData(packet.data as CFData, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, decodeOpts),
                          image.width > 0, image.height > 0,
                          image.width <= 8192, image.height <= 8192,
                          image.width * image.height <= 36_000_000,
                          let buffer = acquireBuffer(width: image.width, height: image.height),
                          CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
                        return .failure(ReadError.unsupported)
                    }
                    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                    guard let base = CVPixelBufferGetBaseAddress(buffer),
                          let ctx = CGContext(data: base, width: image.width, height: image.height,
                                              bitsPerComponent: 8,
                                              bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                              space: VideoReader.rgbColorSpace,
                                              bitmapInfo: bitmapInfo) else {
                        return .failure(ReadError.unsupported)
                    }
                    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                    return .success(buffer)
                }

                condition.lock()
                switch result {
                case .success(let buf):
                    if !stopped {
                        ready[packet.seq] = Decoded(buffer: buf, time: packet.time)
                    }
                case .failure(let err):
                    if failure == nil { failure = err }
                    stopped = true
                }
                condition.broadcast()
                condition.unlock()
            }
        }
    }

    /// Bounded in-process parallel ImageIO decoder for intra-only Motion JPEG streams,
    /// avoiding out-of-process VideoToolbox XPC round-trip bottlenecks while preserving
    /// strict presentation order, exact edit-list timestamps, and bounded IOSurface memory.
    private static func readJPEGParallel(asset: AVURLAsset, track: AVAssetTrack,
                                         format: CMFormatDescription,
                                         range: Range<Double>?,
                                         decoder: (String) -> Void,
                                         started: inout Bool,
                                         consume: (CVPixelBuffer, CGImagePropertyOrientation, Double, Double) throws -> Void) async throws {
        try Task.checkCancellation()
        let orientation = orientation(for: try await track.load(.preferredTransform))
        let rawDuration = try await asset.load(.duration).seconds
        let duration = rawDuration.isFinite ? rawDuration : 0
        try Task.checkCancellation()

        let reader = try AVAssetReader(asset: asset)
        if let range {
            guard range.lowerBound >= 0, range.upperBound.isFinite, !range.isEmpty else { throw ReadError.noFrames }
            reader.timeRange = CMTimeRange(start: FrameExport.requestTime(range.lowerBound, indexed: false),
                                           end: FrameExport.requestTime(range.upperBound, indexed: true))
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ReadError.unsupported }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ReadError.unsupported }

        let dims = CMVideoFormatDescriptionGetDimensions(format)
        let frameBytes = max(1, Int(dims.width) * Int(dims.height) * 4)
        let maxInFlight = max(4, min(16, (32 * 1024 * 1024) / frameBytes))
        let coordinator = JPEGDecodeCoordinator(reader: reader, output: output,
                                                maxInFlight: maxInFlight,
                                                workerLimit: min(4, maxInFlight),
                                                useSurfaces: FaceDetector.supportsSurfaces)
        coordinator.startProducer()

        defer {
            coordinator.cancel()
        }

        var nextSeq = 0
        while true {
            try Task.checkCancellation()
            guard let item = try coordinator.next(seq: nextSeq) else { break }
            nextSeq += 1
            if !started { decoder("imageio") }
            started = true
            try consume(item.buffer, orientation, item.time, duration)
        }
        try Task.checkCancellation()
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
        try await readSamples(asset: asset, track: track, outputSettings: outputSettings, range: range, consume: consume)
    }

    private static func readSamples(asset: AVURLAsset, track: AVAssetTrack,
                                    outputSettings: [String: Any]?, range: Range<Double>? = nil,
                                    consume: (CMSampleBuffer, CGImagePropertyOrientation, Double, Double) throws -> Void) async throws {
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
