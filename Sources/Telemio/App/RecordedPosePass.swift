import CoreImage
import CoreVideo
import Foundation
import ImageIO
import QuartzCore
import Vision

/// Posture is opt-in. This second reader reuses the original track IDs and cut
/// boundaries. Never associate a pose with a nearby but different presentation time.
enum RecordedPosePass {
    struct Result {
        var framesWithPose = 0
        var quality = SceneContext.Coverage()
        var events: [MotionEvent] = []
        var inputFrames = 0, matchedFrames = 0, observations = 0
        var requests = 0, failures = 0
        var shoulderPairs = 0, cropRequests = 0, cropMatches = 0
        var lastVisionCode: Int?
        var succeeded: Bool { aligned && requests > 0 && failures == 0 }
        var aligned: Bool { inputFrames > 0 && inputFrames == matchedFrames }
    }

    private final class PoseWorker: @unchecked Sendable {
        var request = VNDetectHumanBodyPoseRequest()
        var mayRetryWithoutPreference = false
        var cropBuffer: CVPixelBuffer?
        var framedBuffer: CVPixelBuffer?

        init(preference: FaceDetector.ComputePreference) {
            if let device = FaceDetector.preferredComputeDevice(preference, for: request) {
                request.setComputeDevice(device, for: .main)
                mayRetryWithoutPreference = true
            }
        }
    }

    private struct Stage1Job: @unchecked Sendable {
        let seq: Int
        let buffer: CVPixelBuffer
        let orientation: CGImagePropertyOrientation
        let time: Double
        let frame: AnalysisFrame
    }

    private struct Stage1Outcome: @unchecked Sendable {
        let seq: Int
        let buffer: CVPixelBuffer
        let orientation: CGImagePropertyOrientation
        let time: Double
        let frame: AnalysisFrame
        let poses: [PostureSample]
        let lumaMasks: [Int: [Int: Int]]?
        let failed: Bool
        let visionCode: Int?
    }

    private struct Stage2Job: @unchecked Sendable {
        let seq: Int
        let buffer: CVPixelBuffer
        let orientation: CGImagePropertyOrientation
        let frame: AnalysisFrame
        let selected: FaceSample
        let fullPoses: [PostureSample]
        let lumaMasks: [Int: [Int: Int]]?
    }

    private struct TickResult: Sendable {
        let poses: [PostureSample]
        let lumaMasks: [Int: [Int: Int]]?
        let cropMatch: Bool
    }

    private enum OrderedFrame: Sendable {
        case missing(Double)
        case hold(Double, AnalysisFrame)
        case tick(Int, Double, AnalysisFrame, cut: Bool)
    }

    /// Bounded parallel NV12 + hybrid ANE/GPU Vision pipeline for recorded pose scans.
    /// Runs full-frame detection and GPU-cropped regional retries concurrently across a
    /// bounded worker pool while preserving exact presentation-ordered state updates.
    private final class PosePipeline: @unchecked Sendable {
        private let maxInFlightTicks = 12
        private let condition = NSCondition()
        private let workerQueue = DispatchQueue(label: "Telemio.RecordedPosePass.workers",
                                                qos: .userInitiated, attributes: .concurrent)
        private let consumerQueue = DispatchQueue(label: "Telemio.RecordedPosePass.consumer",
                                                  qos: .userInitiated)
        private let ciContext = CIContext(options: [.cacheIntermediates: false])
        private let output: RecordedFrameStore
        private let progress: (Double) -> Void

        // Protected by `condition`
        private var stage1IdleWorkers: [PoseWorker]
        private var stage2IdleWorkers: [PoseWorker]
        private let sharedWorkerPool: Bool
        private var pendingStage1: [Stage1Job] = []
        private var pendingStage2: [Stage2Job] = []
        private var stage1Done: [Int: Stage1Outcome] = [:]
        private var completedTicks: [Int: TickResult] = [:]
        private var orderedFrames: [OrderedFrame] = []
        private var orderedHead = 0
        private var nextStage1OrderSeq = 0
        private var nextTickSeq = 0
        private var inFlightTicks = 0
        private var activeWorkers = 0
        private var consumerActive = false
        private var stopped = false
        private var candidate = 0
        private var fullRequests = 0
        private var fullFailures = 0
        private var cropRequests = 0
        private var cropFailures = 0
        private var fullVisionCode: Int?
        private var cropVisionCode: Int?

        // Consumer-confined state (accessed only on `consumerQueue`, or after drain)
        private let scene = SceneContext()
        private let dynamics = BodyDynamics()
        private var cachedPoses: [PostureSample] = []
        private var previousFaces: [Int: CGRect] = [:]
        private var previousCount = 0
        private var lastProgress = CACurrentMediaTime()
        private var result = Result()

        init(preference: FaceDetector.ComputePreference, output: RecordedFrameStore,
             progress: @escaping (Double) -> Void) {
            self.output = output
            self.progress = progress
            if FaceDetector.supportsSurfaces {
                self.sharedWorkerPool = false
                if preference == .automatic {
                    // Dedicated deterministic backend pools: Stage 1 (full-frame) runs exclusively
                    // on ANE while Stage 2 (torso crop + framing retry) runs concurrently on GPU,
                    // avoiding cross-device nondeterminism while saturating both accelerators.
                    self.stage1IdleWorkers = (0..<3).map { _ in PoseWorker(preference: .neuralEngine) }
                    self.stage2IdleWorkers = (0..<4).map { _ in PoseWorker(preference: .gpu) }
                } else {
                    self.stage1IdleWorkers = (0..<2).map { _ in PoseWorker(preference: preference) }
                    self.stage2IdleWorkers = (0..<2).map { _ in PoseWorker(preference: preference) }
                }
            } else {
                self.sharedWorkerPool = true
                self.stage1IdleWorkers = [PoseWorker(preference: preference)]
                self.stage2IdleWorkers = []
            }
        }

        func pushMissing(time: Double) {
            condition.lock()
            guard !stopped else { condition.unlock(); return }
            orderedFrames.append(.missing(time))
            scheduleLocked()
            condition.unlock()
        }

        func pushHold(time: Double, frame: AnalysisFrame) {
            condition.lock()
            guard !stopped else { condition.unlock(); return }
            orderedFrames.append(.hold(time, frame))
            scheduleLocked()
            condition.unlock()
        }

        func pushTick(buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                      time: Double, frame: AnalysisFrame, cut: Bool) throws {
            condition.lock()
            while !stopped && inFlightTicks >= maxInFlightTicks {
                if Task.isCancelled {
                    stopped = true
                    clearPendingLocked()
                    condition.broadcast()
                    condition.unlock()
                    waitForDrain()
                    throw CancellationError()
                }
                condition.wait(until: Date(timeIntervalSinceNow: 0.025))
            }
            guard !stopped else {
                condition.unlock()
                throw CancellationError()
            }
            let seq = nextTickSeq
            nextTickSeq += 1
            inFlightTicks += 1
            orderedFrames.append(.tick(seq, time, frame, cut: cut))
            pendingStage1.append(Stage1Job(seq: seq, buffer: buffer, orientation: orientation,
                                           time: time, frame: frame))
            scheduleLocked()
            condition.unlock()
        }

        func finish(inputFrames: Int) throws -> Result {
            condition.lock()
            while activeWorkers > 0 || consumerActive || (!stopped && orderedHead < orderedFrames.count) {
                if Task.isCancelled && !stopped {
                    stopped = true
                    clearPendingLocked()
                    condition.broadcast()
                }
                scheduleLocked()
                condition.wait(until: Date(timeIntervalSinceNow: 0.025))
            }
            let wasStopped = stopped
            result.inputFrames = inputFrames
            result.requests = fullRequests + cropRequests
            result.cropRequests = cropRequests
            result.failures = fullFailures + cropFailures
            result.lastVisionCode = fullVisionCode ?? cropVisionCode
            let finalResult = result
            condition.unlock()
            if wasStopped { throw CancellationError() }
            return finalResult
        }

        func cancel() {
            condition.lock()
            stopped = true
            clearPendingLocked()
            condition.broadcast()
            condition.unlock()
            waitForDrain()
        }

        private func clearPendingLocked() {
            pendingStage1.removeAll(keepingCapacity: false)
            pendingStage2.removeAll(keepingCapacity: false)
            stage1Done.removeAll(keepingCapacity: false)
            completedTicks.removeAll(keepingCapacity: false)
            orderedFrames.removeAll(keepingCapacity: false)
            orderedHead = 0
        }

        private func waitForDrain() {
            condition.lock()
            while activeWorkers > 0 || consumerActive {
                condition.wait(until: Date(timeIntervalSinceNow: 0.025))
            }
            condition.unlock()
        }

        private func canConsumeNextLocked() -> Bool {
            guard orderedHead < orderedFrames.count else { return false }
            switch orderedFrames[orderedHead] {
            case .missing, .hold: return true
            case .tick(let seq, _, _, _): return completedTicks[seq] != nil
            }
        }

        private func scheduleLocked() {
            if !stopped && !consumerActive && canConsumeNextLocked() {
                consumerActive = true
                consumerQueue.async { self.runConsumer() }
            }
            guard !stopped else { return }

            if sharedWorkerPool {
                while !stage1IdleWorkers.isEmpty {
                    if !pendingStage2.isEmpty {
                        let job = pendingStage2.removeFirst()
                        let worker = stage1IdleWorkers.removeLast()
                        activeWorkers += 1
                        workerQueue.async { self.runStage2(job, worker: worker) }
                    } else if !pendingStage1.isEmpty {
                        let job = pendingStage1.removeFirst()
                        let worker = stage1IdleWorkers.removeLast()
                        activeWorkers += 1
                        workerQueue.async { self.runStage1(job, worker: worker) }
                    } else {
                        break
                    }
                }
            } else {
                while !pendingStage2.isEmpty && !stage2IdleWorkers.isEmpty {
                    let job = pendingStage2.removeFirst()
                    let worker = stage2IdleWorkers.removeLast()
                    activeWorkers += 1
                    workerQueue.async { self.runStage2(job, worker: worker) }
                }
                while !pendingStage1.isEmpty && !stage1IdleWorkers.isEmpty {
                    let job = pendingStage1.removeFirst()
                    let worker = stage1IdleWorkers.removeLast()
                    activeWorkers += 1
                    workerQueue.async { self.runStage1(job, worker: worker) }
                }
            }
        }

        private func runStage1(_ job: Stage1Job, worker: PoseWorker) {
            let outcome: Stage1Outcome = autoreleasepool {
                let size = FaceDetector.orientedSize(of: job.buffer, orientation: job.orientation)
                var failed = false
                var visionCode: Int?
                do {
                    do {
                        try VNImageRequestHandler(cvPixelBuffer: job.buffer, orientation: job.orientation)
                            .perform([worker.request])
                    } catch {
                        guard worker.mayRetryWithoutPreference else { throw error }
                        worker.mayRetryWithoutPreference = false
                        worker.request = VNDetectHumanBodyPoseRequest()
                        try VNImageRequestHandler(cvPixelBuffer: job.buffer, orientation: job.orientation)
                            .perform([worker.request])
                    }
                } catch {
                    failed = true
                    let err = error as NSError
                    if err.domain == VNErrorDomain { visionCode = err.code }
                }
                if failed {
                    return Stage1Outcome(seq: job.seq, buffer: job.buffer, orientation: job.orientation,
                                         time: job.time, frame: job.frame, poses: [], lumaMasks: nil,
                                         failed: true, visionCode: visionCode)
                }
                let bodies = PostureDetector.extractBodies(from: worker.request.results ?? [])
                let poses = PostureDetector.associate(bodies, faces: job.frame.faces, at: job.time, size: size)
                let masks = SceneContext.sampleLumaMasks(job.buffer, orientation: job.orientation,
                                                         faces: job.frame.faces, poses: poses)
                return Stage1Outcome(seq: job.seq, buffer: job.buffer, orientation: job.orientation,
                                     time: job.time, frame: job.frame, poses: poses, lumaMasks: masks,
                                     failed: false, visionCode: nil)
            }

            condition.lock()
            stage1IdleWorkers.append(worker)
            activeWorkers -= 1
            if !stopped {
                stage1Done[outcome.seq] = outcome
                advanceStage1OrderLocked()
                scheduleLocked()
            }
            condition.broadcast()
            condition.unlock()
        }

        private func advanceStage1OrderLocked() {
            while let outcome = stage1Done.removeValue(forKey: nextStage1OrderSeq) {
                nextStage1OrderSeq += 1
                fullRequests += 1
                if outcome.failed {
                    fullFailures += 1
                    if let code = outcome.visionCode { fullVisionCode = code }
                }
                let eligible = outcome.frame.faces.filter { f in
                    f.quality >= 0.5 && !outcome.poses.contains { $0.track == f.id }
                }.sorted { $0.id < $1.id }
                if !outcome.failed && fullFailures == 0 &&
                    FaceDetector.supportsSurfaces && cropFailures == 0 && !eligible.isEmpty {
                    let selected = eligible[candidate % eligible.count]
                    candidate += 1
                    pendingStage2.append(Stage2Job(seq: outcome.seq, buffer: outcome.buffer,
                                                   orientation: outcome.orientation, frame: outcome.frame,
                                                   selected: selected, fullPoses: outcome.poses,
                                                   lumaMasks: outcome.lumaMasks))
                } else {
                    completedTicks[outcome.seq] = TickResult(poses: outcome.poses,
                                                             lumaMasks: outcome.lumaMasks,
                                                             cropMatch: false)
                    inFlightTicks -= 1
                }
            }
        }

        private func runStage2(_ job: Stage2Job, worker: PoseWorker) {
            var localRequests = 0
            var localFailures = 0
            var localCode: Int?
            let shouldSkip = condition.withLock { stopped || cropFailures > 0 }
            let cropPose: PostureSample? = shouldSkip ? nil : autoreleasepool {
                PinnedAnalysis.bodySample(from: job.buffer, orientation: job.orientation,
                                          face: job.selected, frame: job.frame,
                                          context: ciContext,
                                          cropBuffer: &worker.cropBuffer,
                                          framedBuffer: &worker.framedBuffer,
                                          request: &worker.request,
                                          mayRetryWithoutPreference: &worker.mayRetryWithoutPreference,
                                          requests: &localRequests,
                                          failures: &localFailures,
                                          lastVisionCode: &localCode)
            }
            var finalPoses = job.fullPoses
            if let cropPose { finalPoses.append(cropPose) }

            condition.lock()
            if sharedWorkerPool {
                stage1IdleWorkers.append(worker)
            } else {
                stage2IdleWorkers.append(worker)
            }
            activeWorkers -= 1
            if !stopped {
                cropRequests += localRequests
                cropFailures += localFailures
                if let localCode { cropVisionCode = localCode }
                completedTicks[job.seq] = TickResult(poses: finalPoses,
                                                     lumaMasks: job.lumaMasks,
                                                     cropMatch: cropPose != nil)
                inFlightTicks -= 1
                scheduleLocked()
            }
            condition.broadcast()
            condition.unlock()
        }

        private func runConsumer() {
            condition.lock()
            while !stopped && orderedHead < orderedFrames.count {
                let item = orderedFrames[orderedHead]
                let tickResult: TickResult?
                switch item {
                case .missing, .hold:
                    tickResult = nil
                case .tick(let seq, _, _, _):
                    guard let ready = completedTicks.removeValue(forKey: seq) else {
                        consumerActive = false
                        condition.broadcast()
                        condition.unlock()
                        return
                    }
                    tickResult = ready
                }
                orderedHead += 1
                if orderedHead >= 64 && orderedHead * 2 >= orderedFrames.count {
                    orderedFrames.removeFirst(orderedHead)
                    orderedHead = 0
                }
                condition.unlock()

                consumeOrdered(item, tickResult: tickResult)

                condition.lock()
            }
            consumerActive = false
            condition.broadcast()
            condition.unlock()
        }

        private func consumeOrdered(_ item: OrderedFrame, tickResult: TickResult?) {
            let time: Double
            switch item {
            case .missing(let t):
                time = t
                scene.reset()
                dynamics.reset()
                cachedPoses.removeAll(keepingCapacity: true)
                previousFaces.removeAll(keepingCapacity: true)
                if previousCount > 0 { output.append([AnalysisFrame(time: time, faces: [])]) }
                previousCount = 0
            case .hold(let t, var frame):
                time = t
                result.matchedFrames += 1
                // Exact same 200 ms hold invalidation rule as PostureDetector.sample.
                let stable = Set(frame.faces.compactMap { face -> Int? in
                    guard let old = previousFaces[face.id], (0.5...1).contains(face.quality) else { return nil }
                    let overlap = old.intersection(face.box)
                    guard overlap.width * overlap.height >= 0.5 * max(old.width * old.height, face.box.width * face.box.height)
                        else { return nil }
                    return face.id
                })
                let changed = stable.count != previousFaces.count || stable.count != frame.faces.count
                cachedPoses.removeAll { pose in
                    guard let track = pose.track else { return changed }
                    return !stable.contains(track)
                }
                frame.poses = cachedPoses
                finishMatchedFrame(frame, time: time)
            case .tick(_, let t, var frame, let cut):
                time = t
                result.matchedFrames += 1
                if cut {
                    scene.reset()
                    dynamics.reset()
                    cachedPoses.removeAll(keepingCapacity: true)
                    previousFaces.removeAll(keepingCapacity: true)
                }
                previousFaces.removeAll(keepingCapacity: true)
                for face in frame.faces { previousFaces[face.id] = face.box }
                if let tickResult {
                    let fullCount = tickResult.cropMatch ? tickResult.poses.count - 1 : tickResult.poses.count
                    let fullAssessed = scene.assess(at: time, faces: frame.faces,
                                                    poses: Array(tickResult.poses.prefix(fullCount)),
                                                    masks: tickResult.lumaMasks)
                    // Hold only full-frame poses across the 200 ms hold window; never
                    // hold a regional crop onto subsequent non-tick frames.
                    cachedPoses = fullAssessed
                    var poses = fullAssessed
                    if tickResult.cropMatch, let cropPose = tickResult.poses.last {
                        poses.append(cropPose)
                        result.cropMatches += 1
                    }
                    frame.poses = poses
                } else {
                    cachedPoses = []
                    frame.poses = []
                }
                finishMatchedFrame(frame, time: time)
            }
            let now = CACurrentMediaTime()
            if now - lastProgress >= 0.25 {
                progress(time)
                lastProgress = now
            }
        }

        private func finishMatchedFrame(_ frame: AnalysisFrame, time: Double) {
            result.shoulderPairs += frame.poses.filter {
                $0.time == time && $0.shoulderTilt != nil && $0.isStable && $0.matchedFace(in: frame) != nil
            }.count
            result.quality.count(frame)
            result.events.append(contentsOf: dynamics.process(frame))
            if !frame.poses.isEmpty { result.framesWithPose += 1 }
            result.observations += frame.poses.lazy.filter { $0.time == time }.count
            // Only persist distinct measurements and explicit invalidations.
            // Cached poses are held for at most 200 ms by both detector and replay.
            if frame.poses.first?.time == time || frame.poses.count < previousCount {
                let tracks = Set(frame.poses.compactMap(\.track))
                let boxes = frame.faces.filter { tracks.contains($0.id) }.map {
                    FaceSample(id: $0.id, box: $0.box, points: [], quality: $0.quality,
                               brow: nil, eye: nil, mouth: nil)
                }
                output.append([AnalysisFrame(time: time, faces: boxes, poses: frame.poses,
                                             sourceEpoch: frame.sourceEpoch)])
            }
            previousCount = frame.poses.count
        }
    }

    static func run(_ url: URL, faces: RecordedFrameStore, output: RecordedFrameStore,
                    preference: FaceDetector.ComputePreference = .automatic,
                    progress: @escaping (Double) -> Void) async throws -> Result {
        let pipeline = PosePipeline(preference: preference, output: output, progress: progress)
        var inputFrames = 0
        var previous = -Double.infinity
        var sampledAt = -Double.infinity
        let pixelFormat: OSType = FaceDetector.supportsSurfaces
            ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            : kCVPixelFormatType_32BGRA

        do {
            try await VideoReader.read(url, pixelFormat: pixelFormat) { buffer, orientation, time, _ in
                try Task.checkCancellation()
                guard time >= 0, time.isFinite, time > previous else { return }
                previous = time
                inputFrames += 1
                guard let match = faces.exact(at: time) else {
                    sampledAt = -.infinity
                    pipeline.pushMissing(time: time)
                    return
                }
                if match.cut { sampledAt = -.infinity }
                let isTick = !(time >= sampledAt && time - sampledAt < 0.2 - 1e-8)
                if isTick {
                    sampledAt = time
                    try pipeline.pushTick(buffer: buffer, orientation: orientation,
                                          time: time, frame: match.frame, cut: match.cut)
                } else {
                    pipeline.pushHold(time: time, frame: match.frame)
                }
            }
        } catch {
            pipeline.cancel()
            throw error
        }
        try Task.checkCancellation()
        guard inputFrames > 0 else {
            pipeline.cancel()
            throw CocoaError(.fileReadCorruptFile)
        }
        return try pipeline.finish(inputFrames: inputFrames)
    }

    static func overlay(_ frames: [AnalysisFrame], from poses: RecordedFrameStore, through: Double = .infinity) -> [AnalysisFrame] {
        guard let first = frames.first, let last = frames.last else { return frames }
        let samples = poses.nearby(at: last.time, seconds: last.time - first.time + 0.201, maxAge: .infinity)
        guard !samples.isEmpty else { return frames }
        var index = 0
        return frames.map { frame in
            while index + 1 < samples.count && samples[index + 1].time <= frame.time { index += 1 }
            let sample = samples[index]
            guard frame.sourceEpoch == sample.sourceEpoch,
                  frame.time <= through, (0..<(0.2 - 1e-8)).contains(frame.time - sample.time) else { return frame }
            var value = frame
            // A partial invalidation may retain older poses for unchanged tiles.
            // Keep their original expiry rather than restarting the hold.
            value.poses = sample.poses.filter { (0..<(0.2 - 1e-8)).contains(frame.time - $0.time) }
            return value
        }
    }
}
