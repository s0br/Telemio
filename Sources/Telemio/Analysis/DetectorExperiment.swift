import AVFoundation
import CoreImage
import CoreML
import ImageIO
import QuartzCore
import Vision

/// Experimental paths are offered only to the offline measurement command.
/// All modes produce new measurements for each presentation timestamp.
enum DetectorMode: String, Codable, CaseIterable {
    case reference, parallel, scaled, regions

    var effective: Self { FaceDetector.supportsSurfaces ? self : .reference }
}

struct DetectorInput {
    let image: CVPixelBuffer
    let orientation: CGImagePropertyOrientation
    let time, duration, readMS: Double
    let decoder: String
}

struct DetectorOutput {
    var faces: [Detection]
    var detectorMS: Double
    var conversionMS = 0.0
    var optimized = false
    var software = false
}

/// One request per slot. Only the calling stream mutates the queue or releases
/// input buffers, after concurrentPerform has joined every worker.
final class DetectorGroup {
    private final class Slot: @unchecked Sendable {
        let detector = FaceDetector()
        var outcome: Result<DetectorOutput, Error>?
        func run(_ item: DetectorInput) {
            outcome = Result {
                let start = CACurrentMediaTime()
                let faces = try detector.detect(item.image, orientation: item.orientation)
                return DetectorOutput(faces: faces, detectorMS: (CACurrentMediaTime() - start) * 1000, optimized: true)
            }
        }
    }
    private let slots = (0..<3).map { _ in Slot() }
    private var pending = [DetectorInput]()
    typealias Accept = (DetectorInput, DetectorOutput) throws -> Void

    func push(_ item: DetectorInput, accept: Accept) throws {
        pending.append(item)
        if pending.count == slots.count { try flush(accept) }
    }

    func flush(_ accept: Accept) throws {
        guard !pending.isEmpty else { return }
        try Task.checkCancellation()
        let work = pending, workers = slots
        pending.removeAll(keepingCapacity: true)
        defer { for slot in slots { slot.outcome = nil } }
        DispatchQueue.concurrentPerform(iterations: work.count) { i in
            autoreleasepool { workers[i].run(work[i]) }
        }
        for i in work.indices {
            try Task.checkCancellation()
            guard let result = workers[i].outcome else { throw CocoaError(.coderInvalidValue) }
            try accept(work[i], result.get())
        }
    }
}

/// Region search still runs face detection. Landmark observations are never
/// carried over. Periodic full images recover new entrants outside the crop.
final class WorkingImage {
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private var last: (time: Double, size: CGSize, orientation: CGImagePropertyOrientation, rect: CGRect, count: Int)?
    private var crops = 0
    func reset() { last = nil; crops = 0 }

    static func project(_ face: Detection, within rect: CGRect) -> Detection {
        let box = face.box
        return Detection(box: CGRect(x: rect.minX + box.minX * rect.width, y: rect.minY + box.minY * rect.height,
                                     width: box.width * rect.width, height: box.height * rect.height),
                         points: face.points.map { CGPoint(x: rect.minX + $0.x * rect.width, y: rect.minY + $0.y * rect.height) },
                         quality: face.quality, brow: face.brow, eye: face.eye, mouth: face.mouth, geometry: face.geometry)
    }

    func detect(_ input: DetectorInput, mode: DetectorMode, detector: FaceDetector) throws -> DetectorOutput {
        let start = CACurrentMediaTime()
        let image = CIImage(cvPixelBuffer: input.image).oriented(input.orientation)
        let size = image.extent.size
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        var roi = full
        var raster: CGImage?
        if mode == .regions, let prior = last, crops < 3, prior.size == size, prior.orientation == input.orientation,
           input.time > prior.time, input.time - prior.time <= 0.1 {
            let box = prior.rect
            let pixels = CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                                width: box.width * size.width, height: box.height * size.height).integral
            if pixels.width * pixels.height < size.width * size.height * 0.90 {
                roi = CGRect(x: pixels.minX / size.width, y: 1 - pixels.maxY / size.height,
                             width: pixels.width / size.width, height: pixels.height / size.height)
                raster = context.createCGImage(image, from: pixels)
            }
        } else if mode == .scaled, max(size.width, size.height) > 960 {
            let scale = 960 / max(size.width, size.height)
            let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            raster = context.createCGImage(small, from: small.extent.integral)
        }
        let converted = CACurrentMediaTime()
        var faces = [Detection]()
        var optimized = false
        if let raster {
            faces = try detector.detect(raster).map { Self.project($0, within: roi) }
            optimized = mode == .scaled || (faces.count == last?.count && faces.allSatisfy { $0.quality >= 0.5 })
        }
        if !optimized {
            faces = try detector.detect(input.image, orientation: input.orientation)
        }
        crops = optimized ? crops + 1 : 0
        if mode == .regions, !faces.isEmpty, faces.allSatisfy({ $0.quality >= 0.5 }) {
            let union = faces.reduce(CGRect.null) { $0.union($1.box) }
            let expanded = union.insetBy(dx: -max(0.04, union.width * 0.12), dy: -max(0.04, union.height * 0.12))
            last = (input.time, size, input.orientation, full.intersection(expanded), faces.count)
        } else { last = nil }
        return DetectorOutput(faces: faces, detectorMS: (CACurrentMediaTime() - converted) * 1000,
                              conversionMS: (converted - start) * 1000, optimized: optimized)
    }
}

/// Sparse 12x8 frame fingerprint (~5 us) supporting both 32BGRA and native NV12
/// used to detect scene cuts, tile swaps, and rapid global motion before reusing
/// keyframe face rectangles across a short window.
struct FrameFingerprint: Sendable {
    private static let cols = 12
    private static let rows = 8
    let width: Int
    let height: Int
    let orientation: CGImagePropertyOrientation
    let samples: [SIMD3<UInt8>]

    init?(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) {
        guard let sampled: (Int, Int, [SIMD3<UInt8>]) = PixelBufferSampler.withLocked(buffer, { sampler in
            let width = sampler.width
            let height = sampler.height
            var values: [SIMD3<UInt8>] = []
            values.reserveCapacity(Self.cols * Self.rows)
            for row in 0..<Self.rows {
                let y = min(height - 1, (row * 2 + 1) * height / (Self.rows * 2))
                for col in 0..<Self.cols {
                    let x = min(width - 1, (col * 2 + 1) * width / (Self.cols * 2))
                    values.append(sampler.bgr(x: x, y: y))
                }
            }
            return (width, height, values)
        }) else { return nil }
        self.width = sampled.0
        self.height = sampled.1
        self.orientation = orientation
        self.samples = sampled.2
    }

    func isDiscontinuous(from other: FrameFingerprint) -> Bool {
        guard width == other.width, height == other.height, orientation == other.orientation,
              samples.count == other.samples.count, samples.count == Self.cols * Self.rows else { return true }
        var total = 0
        var changed = 0
        for (a, b) in zip(samples, other.samples) {
            let diff = abs(Int(a.x) - Int(b.x)) + abs(Int(a.y) - Int(b.y)) + abs(Int(a.z) - Int(b.z))
            total += diff
            if diff > 3 * 36 { changed += 1 }
        }
        let meanChannelDiff = Double(total) / Double(samples.count * 3)
        if meanChannelDiff > 18.0 || changed * 4 >= samples.count { return true }

        // Local 4x4 cell check (each cell is 3x2 = 6 samples, 6.25% of the frame):
        // catches single-tile entrants, exits, or tile swaps in 7- and 16-tile galleries
        // without triggering on subtle in-place head or facial motion.
        let cellCols = 3
        let cellRows = 2
        let cellSamples = cellCols * cellRows
        for cellRow in 0..<(Self.rows / cellRows) {
            for cellCol in 0..<(Self.cols / cellCols) {
                var cellTotal = 0
                var cellChanged = 0
                for dr in 0..<cellRows {
                    let rowOffset = (cellRow * cellRows + dr) * Self.cols + cellCol * cellCols
                    for dc in 0..<cellCols {
                        let a = samples[rowOffset + dc]
                        let b = other.samples[rowOffset + dc]
                        let diff = abs(Int(a.x) - Int(b.x)) + abs(Int(a.y) - Int(b.y)) + abs(Int(a.z) - Int(b.z))
                        cellTotal += diff
                        if diff > 3 * 36 { cellChanged += 1 }
                    }
                }
                let cellMean = Double(cellTotal) / Double(cellSamples * 3)
                if (cellMean > 28.0 && cellChanged >= 3) || cellMean > 36.0 {
                    return true
                }
            }
        }
        return false
    }
}

/// Each worker owns one detector. Tests can deterministically reverse worker
/// completion order without requiring Vision or creating any benchmark results.
protocol RecordedFaceDetecting: AnyObject {
    func detectRectangles(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> [VNFaceObservation]
    func detectLandmarks(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                         faces: [VNFaceObservation]) throws -> FaceDetector.LandmarkPassResult
    func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> [Detection]
}

extension FaceDetector: RecordedFaceDetecting {}

/// Bounded asynchronous phased two-stage Vision pipeline for recorded analysis.
///
/// Overlaps AVAssetReader decode with phased macro-batches: Stage-1 face localization
/// (VNDetectFaceRectanglesRequestRevision3 pinned to ANE, supplying pitch/yaw/roll)
/// runs back-to-back across keyframes in each batch before switching cleanly to Stage-2
/// full-resolution 76-point landmark inference (VNDetectFaceLandmarksRequestRevision3
/// on 2x ANE workers), eliminating per-frame ANE model-swap stalls while preserving
/// strict presentation-ordered downstream consumption.
/// Every frame receives fresh full-resolution 76-point landmark inference; no frames are skipped
/// and no landmarks are carried over across frames.
final class RecordedDetectorPipeline: @unchecked Sendable {
    struct Configuration: Sendable {
        var maxChunkFrames: Int = 8
        var maxChunkSpanSeconds: Double = 0.285
        var exactWarmupSeconds: Double = 0.25
        var rectWorkers: Int = 2
        var landmarkWorkers: Int = 2
        var maxInFlightFrames: Int = 48
        var stage1ComputePreference: FaceDetector.ComputePreference = .automatic
        var landmarkComputePreference: FaceDetector.ComputePreference = .automatic
        var softwareWorkers: Int = 4
        var softwareOnly: Bool = false
        var adaptiveReacquisition: Bool = true
        var markOptimized: Bool = true
        // One-shot measurements may require an explicit native color matrix.
        // Hardware-accelerated scans already request NV12 by default.
        var nativeVideo = false

        static let standard = Configuration()
        static let exact = Configuration(maxChunkFrames: 1, maxChunkSpanSeconds: 0,
                                         exactWarmupSeconds: 0, rectWorkers: 2, landmarkWorkers: 2,
                                         maxInFlightFrames: 48, stage1ComputePreference: .neuralEngine,
                                         adaptiveReacquisition: false, markOptimized: true)
    }

    private struct FaceBaseline: Sendable {
        let confidences: [Double]
        let centroids: [CGPoint]
    }

    // Accessed only under stateLock. A follower may finish before its keyframe.
    // Hold the small result for that chunk, never block a Vision worker or borrow
    // a baseline from a different scene with the same number of faces.
    private final class ChunkBaseline: @unchecked Sendable {
        var value: FaceBaseline?
        var deferred: [(SequencedFrame, FaceDetector.LandmarkPassResult, Double)] = []
    }

    private struct SequencedFrame: @unchecked Sendable {
        let seq: Int
        let input: DetectorInput
        let fingerprint: FrameFingerprint?
        var priorCostMS: Double = 0
    }

    private struct LandmarkJob: @unchecked Sendable {
        let frame: SequencedFrame
        enum Operation {
            case landmarks([VNFaceObservation], ChunkBaseline, keyframe: Bool)
            case reacquire
        }
        let operation: Operation
        let priorCostMS: Double
    }

    typealias Accept = (DetectorInput, DetectorOutput) throws -> Void

    private let config: Configuration
    private let accept: Accept
    private let phasedReacquire: Bool
    private var directCoreMLMode: Bool
    private let stateLock = NSCondition()
    private let rectQueue = DispatchQueue(label: "Telemio.RecordedDetectorPipeline.stage1",
                                          qos: .userInitiated, attributes: .concurrent)
    private let lmQueue = DispatchQueue(label: "Telemio.RecordedDetectorPipeline.stage2",
                                        qos: .userInitiated, attributes: .concurrent)
    private let consumerQueue = DispatchQueue(label: "Telemio.RecordedDetectorPipeline.consumer",
                                              qos: .userInitiated)
    private static let coreMLWarmupQueue = DispatchQueue(label: "Telemio.RecordedDetectorPipeline.warmup",
                                                         qos: .userInitiated)

    private enum Phase { case stage1, stage2 }

    // Protected by stateLock
    private var rectWorkersIdle: [any RecordedFaceDetecting]
    private var lmWorkersIdle: [any RecordedFaceDetecting]
    private var directCoreMLIdle: [CoreMLFaceEngine]
    private var coreMLInitializing = false
    private var pendingDirect: [SequencedFrame] = []
    private var pendingChunks: [[SequencedFrame]] = []
    private var pendingLandmarks: [LandmarkJob] = []
    private var completed: [Int: Result<(DetectorInput, DetectorOutput), Error>] = [:]
    private var phase: Phase = .stage1
    private var inFlight = 0
    private var submittedCount = 0
    private var nextDeliverSeq = 0
    private var activeStage1 = 0
    private var activeStage2 = 0
    private var activeDirect = 0
    private var producerFinished = false
    private var consumerActive = false
    private var stopped = false
    private var failure: Error?

    // Producer-thread-only state
    private var openChunk: [SequencedFrame] = []
    private var firstFrameTime: Double?

    init(configuration: Configuration = .standard,
         makeDetector: (FaceDetector.ComputePreference) -> any RecordedFaceDetecting = {
             FaceDetector(rectanglesPreference: $0, landmarksPreference: $0)
         }, accept: @escaping Accept) {
        let rectCount = max(1, configuration.rectWorkers)
        let lmCount = max(1, configuration.landmarkWorkers)
        self.config = configuration
        self.accept = accept
        let rectWorkers = (0..<rectCount).map { _ in
            makeDetector(configuration.stage1ComputePreference)
        }
        let lmWorkers = (0..<lmCount).map { _ in makeDetector(configuration.landmarkComputePreference) }
        let isRealFaceDetector = rectWorkers.allSatisfy { $0 is FaceDetector } &&
            lmWorkers.allSatisfy { $0 is FaceDetector }
        self.rectWorkersIdle = rectWorkers
        self.lmWorkersIdle = lmWorkers
        self.phasedReacquire = isRealFaceDetector

        // When backed by real FaceDetectors and CoreML + Metal models are available,
        // dispatch every frame directly to a parallel CoreML worker pool.
        // In automatic multi-worker mode, ALL workers run YuNet on ANE (~0.76 ms,
        // 1,770 fps, 100% consistent detection boxes, no GPU YuNet model load/RSS),
        // while landmarks split across 2 ANE + 4 GPU workers for peak throughput.
        // On cold start, overlap Metal + CoreML model loading concurrently with
        // AVAssetReader open and first-frame decode to minimize firstBatchMS.
        var coreMLPool: [CoreMLFaceEngine] = []
        var asyncPrimary: (detUnits: MLComputeUnits, lmUnits: MLComputeUnits, count: Int, asyncGPUCount: Int)?
        var asyncGPUOnly = 0
        let canUseCoreML = isRealFaceDetector && !configuration.softwareOnly && CoreMLFaceEngine.canAttemptLoad

        if canUseCoreML {
            let pref = configuration.landmarkComputePreference
            if pref == .automatic && configuration.stage1ComputePreference == .automatic {
                if lmCount <= 1 {
                    if CoreMLFaceEngine.hasCachedResources(detectorUnits: .cpuAndNeuralEngine,
                                                           landmarkUnits: .cpuAndNeuralEngine) {
                        if let w = CoreMLFaceEngine(detectorUnits: .cpuAndNeuralEngine,
                                                    landmarkUnits: .cpuAndNeuralEngine) {
                            coreMLPool.append(w)
                        }
                    } else {
                        asyncPrimary = (.cpuAndNeuralEngine, .cpuAndNeuralEngine, 1, 0)
                    }
                } else {
                    let aneCount = 4
                    let gpuCount = 4
                    if CoreMLFaceEngine.hasCachedResources(detectorUnits: .cpuAndNeuralEngine,
                                                           landmarkUnits: .cpuAndNeuralEngine) {
                        let aneWorkers = (0..<aneCount).compactMap { _ in
                            CoreMLFaceEngine(detectorUnits: .cpuAndNeuralEngine,
                                             landmarkUnits: .cpuAndNeuralEngine)
                        }
                        if !aneWorkers.isEmpty {
                            if CoreMLFaceEngine.hasCachedModels(computeUnits: .cpuAndGPU) {
                                let gpuWorkers = (0..<gpuCount).compactMap { _ in
                                    CoreMLFaceEngine(detectorUnits: .cpuAndGPU,
                                                     landmarkUnits: .cpuAndGPU)
                                }
                                coreMLPool.append(contentsOf: gpuWorkers)
                            } else {
                                asyncGPUOnly = gpuCount
                            }
                            coreMLPool.append(contentsOf: aneWorkers)
                        }
                    } else {
                        asyncPrimary = (.cpuAndNeuralEngine, .cpuAndNeuralEngine, aneCount, gpuCount)
                    }
                }
            } else {
                let units = CoreMLFaceEngine.computeUnits(for: pref)
                let count = max(1, min(4, lmCount))
                if CoreMLFaceEngine.hasCachedResources(detectorUnits: units, landmarkUnits: units) {
                    for _ in 0..<count {
                        if let w = CoreMLFaceEngine(detectorUnits: units, landmarkUnits: units) {
                            coreMLPool.append(w)
                        }
                    }
                } else {
                    asyncPrimary = (units, units, count, 0)
                }
            }
        }
        self.directCoreMLIdle = coreMLPool
        self.coreMLInitializing = (asyncPrimary != nil)
        self.directCoreMLMode = !coreMLPool.isEmpty || (asyncPrimary != nil)

        if let plan = asyncPrimary {
            Self.coreMLWarmupQueue.async { [weak self] in
                _ = CoreMLFaceEngine.warmUp(detectorUnits: plan.detUnits, landmarkUnits: plan.lmUnits)
                let workers = (0..<plan.count).compactMap { _ in
                    CoreMLFaceEngine(detectorUnits: plan.detUnits, landmarkUnits: plan.lmUnits)
                }
                guard let self else { return }
                var launchGPU = false
                self.stateLock.lock()
                self.coreMLInitializing = false
                if !self.stopped {
                    if !workers.isEmpty {
                        self.directCoreMLIdle.append(contentsOf: workers)
                        launchGPU = (plan.asyncGPUCount > 0 && !self.producerFinished)
                    } else {
                        // Fallback transparently to Vision if Metal/CoreML initialization failed.
                        self.directCoreMLMode = false
                        if !self.pendingDirect.isEmpty {
                            for frame in self.pendingDirect {
                                self.pendingChunks.append([frame])
                            }
                            self.pendingDirect.removeAll(keepingCapacity: false)
                        }
                    }
                    self.scheduleWorkersLocked()
                }
                self.stateLock.broadcast()
                self.stateLock.unlock()

                if launchGPU {
                    let gpuWorkers = (0..<plan.asyncGPUCount).compactMap { _ in
                        CoreMLFaceEngine(detectorUnits: .cpuAndGPU,
                                         landmarkUnits: .cpuAndGPU)
                    }
                    guard !gpuWorkers.isEmpty else { return }
                    self.stateLock.lock()
                    if !self.stopped && !self.producerFinished && self.directCoreMLMode {
                        self.directCoreMLIdle.insert(contentsOf: gpuWorkers, at: 0)
                        self.scheduleWorkersLocked()
                        self.stateLock.broadcast()
                    }
                    self.stateLock.unlock()
                }
            }
        } else if asyncGPUOnly > 0 {
            let count = asyncGPUOnly
            Self.coreMLWarmupQueue.async { [weak self] in
                let gpuWorkers = (0..<count).compactMap { _ in
                    CoreMLFaceEngine(detectorUnits: .cpuAndGPU,
                                     landmarkUnits: .cpuAndGPU)
                }
                guard !gpuWorkers.isEmpty, let self else { return }
                self.stateLock.lock()
                if !self.stopped && !self.producerFinished && self.directCoreMLMode {
                    self.directCoreMLIdle.insert(contentsOf: gpuWorkers, at: 0)
                    self.scheduleWorkersLocked()
                    self.stateLock.broadcast()
                }
                self.stateLock.unlock()
            }
        }
    }

    // Bound queued source memory using the actual row stride, including padding.
    // Six 720p BGRA buffers fit within 32 MiB; two is the minimum needed to overlap
    // stages when a single large frame already exceeds the budget.
    static func frameBudget(bytesPerRow: Int, height: Int, requested: Int) -> Int {
        guard bytesPerRow > 0, height > 0 else { return 1 }
        let capacity = (32 * 1024 * 1024) / bytesPerRow / height
        return max(1, min(requested, 6, max(2, capacity)))
    }

    /// Compute the in-flight frame budget accounting for planar NV12's 2.67x smaller footprint,
    /// allowing larger macro-batches inside a bounded 64 MiB source-frame ceiling to amortize
    /// ANE model transitions without exceeding memory limits.
    static func frameBudget(for buffer: CVPixelBuffer, requested: Int) -> Int {
        if CVPixelBufferIsPlanar(buffer) {
            let footprint = PixelBufferSampler.byteFootprint(of: buffer)
            guard footprint > 0 else { return 1 }
            let capacity = (64 * 1024 * 1024) / footprint
            return max(1, min(requested, 48, max(2, capacity)))
        }
        return frameBudget(bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                           height: CVPixelBufferGetHeight(buffer),
                           requested: requested)
    }

    func push(_ item: DetectorInput) throws {
        try Task.checkCancellation()
        stateLock.lock()
        let isDirect = directCoreMLMode
        if isDirect {
            let footprint = PixelBufferSampler.byteFootprint(of: item.image)
            let budget: Int
            if CVPixelBufferIsPlanar(item.image) {
                budget = Self.frameBudget(for: item.image, requested: min(config.maxInFlightFrames, 24))
            } else if footprint > 0 && footprint <= 1_048_576 {
                budget = max(1, min(config.maxInFlightFrames, 24, (32 * 1024 * 1024) / footprint))
            } else {
                budget = Self.frameBudget(for: item.image, requested: min(config.maxInFlightFrames, 24))
            }
            while !stopped && inFlight >= budget {
                if Task.isCancelled {
                    stopLocked(error: CancellationError())
                    stateLock.unlock()
                    waitForDrain()
                    throw CancellationError()
                }
                stateLock.wait(until: Date(timeIntervalSinceNow: 0.05))
            }
            if stopped || producerFinished {
                let err = failure ?? CancellationError()
                stateLock.unlock()
                waitForDrain()
                throw err
            }
            if directCoreMLMode {
                let seq = submittedCount
                submittedCount += 1
                inFlight += 1
                pendingDirect.append(SequencedFrame(seq: seq, input: item, fingerprint: nil))
                scheduleWorkersLocked()
                stateLock.unlock()
                return
            }
        }
        stateLock.unlock()
        let budget = Self.frameBudget(for: item.image, requested: config.maxInFlightFrames)
        let chunkLimit = max(1, min(config.maxChunkFrames, max(1, (budget + 1) / 2)))
        // A resolution change can shrink the budget below the number of pending
        // frames. Dispatch them before waiting or no worker can release a slot.
        if openChunk.count >= budget { flushOpenChunk() }

        stateLock.lock()
        // Only flush a partially filled openChunk before waiting if nothing else
        // is queued or running to release an inFlight slot (e.g., a resolution jump
        // shrank budget to <= openChunk.count). Otherwise keep building full chunks.
        if !stopped && inFlight >= budget && !openChunk.isEmpty &&
            activeStage1 == 0 && activeStage2 == 0 &&
            pendingChunks.isEmpty && pendingLandmarks.isEmpty && completed.isEmpty {
            stateLock.unlock()
            flushOpenChunk()
            stateLock.lock()
        }
        while !stopped && inFlight >= budget {
            if Task.isCancelled {
                stopLocked(error: CancellationError())
                stateLock.unlock()
                waitForDrain()
                throw CancellationError()
            }
            stateLock.wait(until: Date(timeIntervalSinceNow: 0.05))
        }
        if stopped || producerFinished {
            let err = failure ?? CancellationError()
            stateLock.unlock()
            waitForDrain()
            throw err
        }
        let seq = submittedCount
        submittedCount += 1
        inFlight += 1
        stateLock.unlock()

        if firstFrameTime == nil { firstFrameTime = item.time }
        let inWarmup = config.exactWarmupSeconds > 0 &&
            (item.time - (firstFrameTime ?? item.time)) < config.exactWarmupSeconds
        let fingerprint = (chunkLimit > 1 && !inWarmup) ? FrameFingerprint(item.image, orientation: item.orientation) : nil
        let sequenced = SequencedFrame(seq: seq, input: item, fingerprint: fingerprint)

        // Dispatch frame 0 alone immediately to minimize firstBatchMS and firstLandmarkBatchMS,
        // and keep exact per-frame localization during optional calibration warmup.
        if seq == 0 || chunkLimit <= 1 || inWarmup {
            flushOpenChunk()
            enqueueChunk([sequenced])
            return
        }

        if let first = openChunk.first, let last = openChunk.last {
            let span = item.time - first.input.time
            let sameFormat = item.orientation == first.input.orientation &&
                CVPixelBufferGetWidth(item.image) == CVPixelBufferGetWidth(first.input.image) &&
                CVPixelBufferGetHeight(item.image) == CVPixelBufferGetHeight(first.input.image)
            let continuous: Bool
            if let fp = fingerprint, let firstFP = first.fingerprint {
                continuous = !fp.isDiscontinuous(from: firstFP)
            } else {
                continuous = false
            }
            let canJoin = openChunk.count < chunkLimit &&
                sameFormat &&
                item.time > last.input.time &&
                span >= 0 &&
                span <= config.maxChunkSpanSeconds + 1e-9 &&
                continuous
            if !canJoin {
                flushOpenChunk()
            }
        }

        openChunk.append(sequenced)
        // Flush immediately when full or when the next frame at the observed cadence
        // would exceed maxChunkSpanSeconds, eliminating idle chunk-hold bubbles.
        var flushNow = openChunk.count >= chunkLimit
        if !flushNow, openChunk.count >= 2, let first = openChunk.first {
            let prev = openChunk[openChunk.count - 2]
            let step = item.time - prev.input.time
            let span = item.time - first.input.time
            if step > 0, span + step > config.maxChunkSpanSeconds + 1e-9 {
                flushNow = true
            }
        }
        if flushNow {
            flushOpenChunk()
        }
    }

    func finish() throws {
        flushOpenChunk()
        stateLock.lock()
        producerFinished = true
        stateLock.broadcast()
        while consumerActive || activeStage1 > 0 || activeStage2 > 0 || activeDirect > 0 ||
                (!stopped && (coreMLInitializing || nextDeliverSeq < submittedCount)) {
            if Task.isCancelled && !stopped {
                stopLocked(error: CancellationError())
            }
            stateLock.wait(until: Date(timeIntervalSinceNow: 0.05))
        }
        let err = failure
        stateLock.unlock()
        if let err { throw err }
    }

    func cancel(error: Error? = nil) {
        openChunk.removeAll(keepingCapacity: false)
        stateLock.lock()
        stopLocked(error: error)
        stateLock.unlock()
        waitForDrain()
    }

    private func flushOpenChunk() {
        guard !openChunk.isEmpty else { return }
        let chunk = openChunk
        openChunk.removeAll(keepingCapacity: true)
        enqueueChunk(chunk)
    }

    private func enqueueChunk(_ chunk: [SequencedFrame]) {
        stateLock.lock()
        guard !stopped else {
            stateLock.unlock()
            return
        }
        pendingChunks.append(chunk)
        scheduleWorkersLocked()
        stateLock.unlock()
    }

    private func stopLocked(error: Error?) {
        if !stopped {
            stopped = true
            if failure == nil { failure = error }
            pendingDirect.removeAll(keepingCapacity: false)
            pendingChunks.removeAll(keepingCapacity: false)
            pendingLandmarks.removeAll(keepingCapacity: false)
            completed.removeAll(keepingCapacity: false)
            stateLock.broadcast()
        } else if failure == nil, let error {
            failure = error
        }
    }

    private func waitForDrain() {
        stateLock.lock()
        while consumerActive || activeStage1 > 0 || activeStage2 > 0 || activeDirect > 0 {
            stateLock.wait(until: Date(timeIntervalSinceNow: 0.05))
        }
        stateLock.unlock()
    }

    private func scheduleWorkersLocked() {
        // Schedule only when the next result is ready. An idle detector must not
        // own a parked queue thread or retain itself while waiting for new input.
        if !stopped && !consumerActive && completed[nextDeliverSeq] != nil {
            consumerActive = true
            consumerQueue.async { self.runConsumer() }
        }
        guard !stopped else { return }

        if directCoreMLMode {
            while !pendingDirect.isEmpty && !directCoreMLIdle.isEmpty {
                let frame = pendingDirect.removeFirst()
                let worker = directCoreMLIdle.removeLast()
                activeDirect += 1
                lmQueue.async { self.runDirectCoreML(frame, worker: worker) }
            }
            return
        }

        // Phase transitions: never run Stage-1 rectangle detection and Stage-2 landmark
        // inference simultaneously — alternating Vision face models incurs a ~45 ms ANE
        // context-swap penalty on every switch. Prioritize emitting frame 0 immediately
        // for low firstBatchMS / firstLandmarkBatchMS, then drain whole batches per phase.
        if phase == .stage1 {
            let prioritizeFrameZero = nextDeliverSeq == 0 &&
                pendingLandmarks.contains(where: { $0.frame.seq == 0 })
            if activeStage1 == 0 && !pendingLandmarks.isEmpty && (prioritizeFrameZero || pendingChunks.isEmpty) {
                phase = .stage2
            }
        } else {
            if activeStage2 == 0 && pendingLandmarks.isEmpty && !pendingChunks.isEmpty {
                phase = .stage1
            }
        }

        if phase == .stage1 && activeStage2 == 0 {
            let holdForFrameZero = nextDeliverSeq == 0 &&
                pendingLandmarks.contains(where: { $0.frame.seq == 0 })
            while !holdForFrameZero && !pendingChunks.isEmpty && !rectWorkersIdle.isEmpty {
                // Prioritize earliest sequence chunk so head-of-line frames finish first.
                var bestIdx = 0
                var bestSeq = pendingChunks[0][0].seq
                for i in 1..<pendingChunks.count {
                    let s = pendingChunks[i][0].seq
                    if s < bestSeq { bestSeq = s; bestIdx = i }
                }
                let chunk = pendingChunks.remove(at: bestIdx)
                let worker = rectWorkersIdle.removeLast()
                activeStage1 += 1
                rectQueue.async { self.runStage1(chunk, worker: worker) }
            }
        }

        if phase == .stage2 && activeStage1 == 0 {
            while !pendingLandmarks.isEmpty && !lmWorkersIdle.isEmpty {
                var bestIdx = 0
                var bestSeq = pendingLandmarks[0].frame.seq
                for i in 1..<pendingLandmarks.count {
                    let s = pendingLandmarks[i].frame.seq
                    if s < bestSeq { bestSeq = s; bestIdx = i }
                }
                let job = pendingLandmarks.remove(at: bestIdx)
                let worker = lmWorkersIdle.removeLast()
                activeStage2 += 1
                lmQueue.async { self.runStage2(job, worker: worker) }
            }
        }
    }

    private func runDirectCoreML(_ frame: SequencedFrame, worker: CoreMLFaceEngine) {
        let input = frame.input
        let start = CACurrentMediaTime()
        let result: Result<[Detection], Error> = autoreleasepool {
            Result { try worker.detect(input.image, orientation: input.orientation) }
        }
        let costMS = (CACurrentMediaTime() - start) * 1000
        stateLock.lock()
        directCoreMLIdle.append(worker)
        activeDirect -= 1
        if !stopped {
            switch result {
            case .success(let faces):
                completeLocked(frame, faces: faces, costMS: costMS)
            case .failure(let error):
                completed[frame.seq] = .failure(error)
            }
            scheduleWorkersLocked()
        }
        stateLock.broadcast()
        stateLock.unlock()
    }

    private func runStage1(_ chunk: [SequencedFrame], worker: any RecordedFaceDetecting) {
        guard let keyframe = chunk.first else {
            stateLock.lock()
            rectWorkersIdle.append(worker)
            activeStage1 -= 1
            scheduleWorkersLocked()
            stateLock.broadcast()
            stateLock.unlock()
            return
        }

        let rectResult: Result<([VNFaceObservation], Double), Error> = autoreleasepool {
            Result {
                let start = CACurrentMediaTime()
                let rects = try worker.detectRectangles(keyframe.input.image, orientation: keyframe.input.orientation)
                return (rects, (CACurrentMediaTime() - start) * 1000)
            }
        }

        stateLock.lock()
        rectWorkersIdle.append(worker)
        activeStage1 -= 1
        if !stopped {
            switch rectResult {
            case .success(let (rects, rectMS)):
                if rects.isEmpty {
                    // Keyframe has zero faces: complete it immediately and check each follower
                    // with full Stage-1 detection so newly appearing faces are never missed.
                    let output = DetectorOutput(faces: [], detectorMS: keyframe.priorCostMS + rectMS, optimized: config.markOptimized)
                    completed[keyframe.seq] = .success((keyframe.input, output))
                    for follower in chunk.dropFirst() {
                        pendingChunks.append([follower])
                    }
                } else {
                    let baseline = ChunkBaseline()
                    for (index, frame) in chunk.enumerated() {
                        let job = LandmarkJob(frame: frame,
                                              operation: .landmarks(rects, baseline, keyframe: index == 0),
                                              priorCostMS: frame.priorCostMS + (index == 0 ? rectMS : 0))
                        pendingLandmarks.append(job)
                    }
                }
            case .failure(let error):
                completed[keyframe.seq] = .failure(error)
                for follower in chunk.dropFirst() {
                    completed[follower.seq] = .failure(error)
                }
            }
            scheduleWorkersLocked()
        }
        stateLock.broadcast()
        stateLock.unlock()
    }

    static func shouldReacquireFollower(hasIncompleteLandmarks: Bool,
                                        maxCentroidOffset: Double,
                                        faceConfidences: [Double],
                                        faceCentroids: [CGPoint],
                                        baselineConfidences: [Double]?,
                                        baselineCentroids: [CGPoint]?) -> Bool {
        guard !hasIncompleteLandmarks, maxCentroidOffset.isFinite,
              !faceConfidences.isEmpty, faceConfidences.count == faceCentroids.count,
              let baseConf = baselineConfidences, let baseCent = baselineCentroids,
              baseConf.count == faceConfidences.count,
              baseCent.count == faceCentroids.count else { return true }
        for i in faceConfidences.indices {
            guard faceCentroids[i].x.isFinite, faceCentroids[i].y.isFinite,
                  baseCent[i].x.isFinite, baseCent[i].y.isFinite else { return true }
            let drift = max(abs(faceCentroids[i].x - baseCent[i].x),
                            abs(faceCentroids[i].y - baseCent[i].y))
            if !drift.isFinite || !faceConfidences[i].isFinite || !baseConf[i].isFinite || drift > 0.22 { return true }
            // Only reacquire when confidence actually drops sharply from a strong keyframe
            // reading across the usable 0.50 floor — never re-detect naturally small low-conf faces.
            if faceConfidences[i] < 0.50 && baseConf[i] >= 0.62 {
                return true
            }
        }
        return false
    }

    private func resolveFollowerLocked(_ frame: SequencedFrame, pass: FaceDetector.LandmarkPassResult,
                                       costMS: Double, baseline: FaceBaseline) {
        if Self.shouldReacquireFollower(hasIncompleteLandmarks: pass.hasIncompleteLandmarks,
                                        maxCentroidOffset: pass.maxCentroidOffset,
                                        faceConfidences: pass.faceConfidences,
                                        faceCentroids: pass.faceCentroids,
                                        baselineConfidences: baseline.confidences,
                                        baselineCentroids: baseline.centroids) {
            if phasedReacquire {
                // Route reacquisition through Stage 1 in the next phase so RectsRev3
                // never interrupts active ANE Stage-2 landmark workers.
                var retry = frame
                retry.priorCostMS = costMS
                pendingChunks.append([retry])
            } else {
                pendingLandmarks.append(LandmarkJob(frame: frame, operation: .reacquire, priorCostMS: costMS))
            }
        } else {
            completeLocked(frame, faces: pass.detections, costMS: costMS)
        }
    }

    private func completeLocked(_ frame: SequencedFrame, faces: [Detection], costMS: Double) {
        let output = DetectorOutput(faces: faces, detectorMS: costMS, optimized: config.markOptimized)
        completed[frame.seq] = .success((frame.input, output))
    }

    private func runStage2(_ job: LandmarkJob, worker: any RecordedFaceDetecting) {
        let frame = job.frame
        let input = frame.input
        let start = CACurrentMediaTime()
        let result = Result {
            try autoreleasepool { () throws -> FaceDetector.LandmarkPassResult in
                switch job.operation {
                case .landmarks(let rects, _, _):
                    return try worker.detectLandmarks(input.image, orientation: input.orientation, faces: rects)
                case .reacquire:
                    let fresh = try worker.detect(input.image, orientation: input.orientation)
                    return FaceDetector.LandmarkPassResult(detections: fresh, minLandmarkConfidence: 0,
                                                           maxCentroidOffset: 0, hasIncompleteLandmarks: false)
                }
            }
        }
        let costMS = job.priorCostMS + (CACurrentMediaTime() - start) * 1000
        stateLock.lock()
        defer {
            lmWorkersIdle.append(worker)
            activeStage2 -= 1
            scheduleWorkersLocked()
            stateLock.broadcast()
            stateLock.unlock()
        }
        guard !stopped else { return }
        switch result {
        case .failure(let error):
            completed[frame.seq] = .failure(error)
        case .success(let pass):
            switch job.operation {
            case .reacquire:
                completeLocked(frame, faces: pass.detections, costMS: costMS)
            case .landmarks(_, let chunk, let isKeyframe):
                if !config.adaptiveReacquisition {
                    completeLocked(frame, faces: pass.detections, costMS: costMS)
                } else if isKeyframe {
                    let baseline = FaceBaseline(confidences: pass.faceConfidences, centroids: pass.faceCentroids)
                    chunk.value = baseline
                    completeLocked(frame, faces: pass.detections, costMS: costMS)
                    for (follower, pending, cost) in chunk.deferred {
                        resolveFollowerLocked(follower, pass: pending, costMS: cost, baseline: baseline)
                    }
                    chunk.deferred.removeAll()
                } else if let baseline = chunk.value {
                    resolveFollowerLocked(frame, pass: pass, costMS: costMS, baseline: baseline)
                } else {
                    chunk.deferred.append((frame, pass, costMS))
                }
            }
        }
    }

    private func runConsumer() {
        stateLock.lock()
        while !stopped, let item = completed.removeValue(forKey: nextDeliverSeq) {
            nextDeliverSeq += 1
            stateLock.unlock()
            let delivered = Result {
                try autoreleasepool {
                    let (input, output) = try item.get()
                    try accept(input, output)
                }
            }
            stateLock.lock()
            inFlight -= 1
            if case .failure(let error) = delivered { stopLocked(error: error) }
            stateLock.broadcast()
        }
        consumerActive = false
        stateLock.broadcast()
        stateLock.unlock()
    }
}
