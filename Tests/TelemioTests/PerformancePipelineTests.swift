import AVFoundation
import CoreVideo
import ImageIO
import QuartzCore
import Vision
import XCTest
@testable import Telemio

final class PerformancePipelineTests: XCTestCase {
    private static func makeBuffer(width: Int = 256, height: Int = 192,
                                   r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as NSDictionary]
        let attributes: CFDictionary? = FaceDetector.supportsSurfaces ? options as CFDictionary : nil
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer),
                       kCVReturnSuccess)
        let image = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(image)
        for y in 0..<height {
            let row = base.advanced(by: y * stride)
            for x in 0..<width {
                let p = row.advanced(by: x * 4)
                p[0] = b
                p[1] = g
                p[2] = r
                p[3] = 255
            }
        }
        return image
    }

    private static func makeInput(_ time: Double, width: Int = 256, height: Int = 192,
                                  orientation: CGImagePropertyOrientation = .up,
                                  r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0) throws -> DetectorInput {
        let image = try makeBuffer(width: width, height: height, r: r, g: g, b: b)
        return DetectorInput(image: image, orientation: orientation, time: time, duration: 1.0,
                             readMS: time * 10, decoder: "fixture")
    }

    func testFrameFingerprintDetectsSceneCutsAndFormatChanges() throws {
        let darkA = try XCTUnwrap(FrameFingerprint(Self.makeBuffer(r: 20, g: 24, b: 28), orientation: .up))
        let darkB = try XCTUnwrap(FrameFingerprint(Self.makeBuffer(r: 24, g: 26, b: 30), orientation: .up))
        let bright = try XCTUnwrap(FrameFingerprint(Self.makeBuffer(r: 210, g: 205, b: 200), orientation: .up))
        let rotated = try XCTUnwrap(FrameFingerprint(Self.makeBuffer(r: 20, g: 24, b: 28), orientation: .right))
        let resized = try XCTUnwrap(FrameFingerprint(Self.makeBuffer(width: 320, height: 180, r: 20, g: 24, b: 28),
                                                     orientation: .up))

        XCTAssertFalse(darkB.isDiscontinuous(from: darkA))
        XCTAssertTrue(bright.isDiscontinuous(from: darkA))
        XCTAssertTrue(rotated.isDiscontinuous(from: darkA))
        XCTAssertTrue(resized.isDiscontinuous(from: darkA))
    }

    func testFrameFingerprintDetectsSingleTileEntrantInSixteenTileGallery() throws {
        let width = 320, height = 192
        let baseBuf = try Self.makeBuffer(width: width, height: height, r: 18, g: 20, b: 24)
        let entrantBuf = try Self.makeBuffer(width: width, height: height, r: 18, g: 20, b: 24)
        let subtleBuf = try Self.makeBuffer(width: width, height: height, r: 18, g: 20, b: 24)

        // Paint ONLY one 1/16th cell (bottom-right tile: x in [240..320), y in [144..192))
        // with a bright person entering an empty tile -> 6.25% of frame area.
        func paintTile(_ buffer: CVPixelBuffer, r: UInt8, g: UInt8, b: UInt8) throws {
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let ptr = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in (height * 3 / 4)..<height {
                let row = ptr.advanced(by: y * stride)
                for x in (width * 3 / 4)..<width {
                    let p = row.advanced(by: x * 4)
                    p[0] = b; p[1] = g; p[2] = r; p[3] = 255
                }
            }
        }
        try paintTile(entrantBuf, r: 170, g: 140, b: 120)
        try paintTile(subtleBuf, r: 28, g: 30, b: 34)

        let baseFP = try XCTUnwrap(FrameFingerprint(baseBuf, orientation: .up))
        let entrantFP = try XCTUnwrap(FrameFingerprint(entrantBuf, orientation: .up))
        let subtleFP = try XCTUnwrap(FrameFingerprint(subtleBuf, orientation: .up))

        XCTAssertTrue(entrantFP.isDiscontinuous(from: baseFP),
                      "Single-tile entrant (6.25% of frame) must trigger local-cell discontinuity")
        XCTAssertFalse(subtleFP.isDiscontinuous(from: baseFP),
                       "Subtle luminance variation within a tile must not false-trigger")
    }

    func testNV12SamplerFingerprintAndPlanarBudget() throws {
        func makeNV12(width: Int, height: Int, yVal: UInt8, cb: UInt8 = 128, cr: UInt8 = 128) throws -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, width, height,
                                             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
            XCTAssertEqual(status, kCVReturnSuccess)
            let buffer = try XCTUnwrap(pb)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let yBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
            let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let yH = CVPixelBufferGetHeightOfPlane(buffer, 0)
            memset(yBase, Int32(yVal), yRow * yH)
            let uvBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
            let uvRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let uvW = CVPixelBufferGetWidthOfPlane(buffer, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(buffer, 1)
            for r in 0..<uvH {
                let row = uvBase.advanced(by: r * uvRow)
                for c in 0..<uvW {
                    row[c * 2] = cb
                    row[c * 2 + 1] = cr
                }
            }
            return buffer
        }

        let dark = try makeNV12(width: 1280, height: 720, yVal: 32)
        let similar = try makeNV12(width: 1280, height: 720, yVal: 36)
        let bright = try makeNV12(width: 1280, height: 720, yVal: 210)

        let fpDark = try XCTUnwrap(FrameFingerprint(dark, orientation: .up))
        let fpSimilar = try XCTUnwrap(FrameFingerprint(similar, orientation: .up))
        let fpBright = try XCTUnwrap(FrameFingerprint(bright, orientation: .up))
        XCTAssertFalse(fpSimilar.isDiscontinuous(from: fpDark))
        XCTAssertTrue(fpBright.isDiscontinuous(from: fpDark))

        let luma = PixelBufferSampler.withLocked(bright) { $0.luma(x: 640, y: 360) }
        XCTAssertGreaterThan(luma ?? 0, 200)
        // 720p NV12 footprint (~1.38 MiB) allows far larger macro-batches than BGRA (~3.68 MiB).
        XCTAssertGreaterThanOrEqual(RecordedDetectorPipeline.frameBudget(for: dark, requested: 48), 32)
    }

    func testFollowerReacquisitionTriggersOnlyOnTrueDriftOrConfidenceDrop() {
        // Naturally off-center or low-confidence small sidebar face (like screen-share strip)
        // must NOT trigger redundant triple-pass reacquisition when steady from keyframe.
        XCTAssertFalse(RecordedDetectorPipeline.shouldReacquireFollower(
            hasIncompleteLandmarks: false,
            maxCentroidOffset: 0.31,
            faceConfidences: [0.42, 0.85],
            faceCentroids: [CGPoint(x: 0.50, y: 0.76), CGPoint(x: 0.51, y: 0.46)],
            baselineConfidences: [0.44, 0.86],
            baselineCentroids: [CGPoint(x: 0.50, y: 0.75), CGPoint(x: 0.50, y: 0.45)]
        ))
        // Genuine rapid head translation (> 0.22 relative to keyframe centroid) MUST trigger.
        XCTAssertTrue(RecordedDetectorPipeline.shouldReacquireFollower(
            hasIncompleteLandmarks: false,
            maxCentroidOffset: 0.24,
            faceConfidences: [0.85],
            faceCentroids: [CGPoint(x: 0.74, y: 0.45)],
            baselineConfidences: [0.86],
            baselineCentroids: [CGPoint(x: 0.50, y: 0.45)]
        ))
        // Sharp drop from strong keyframe confidence (>= 0.62) below 0.50 MUST trigger.
        XCTAssertTrue(RecordedDetectorPipeline.shouldReacquireFollower(
            hasIncompleteLandmarks: false,
            maxCentroidOffset: 0.05,
            faceConfidences: [0.45],
            faceCentroids: [CGPoint(x: 0.50, y: 0.45)],
            baselineConfidences: [0.82],
            baselineCentroids: [CGPoint(x: 0.50, y: 0.45)]
        ))
        // Incomplete landmarks MUST always trigger.
        XCTAssertTrue(RecordedDetectorPipeline.shouldReacquireFollower(
            hasIncompleteLandmarks: true,
            maxCentroidOffset: 0.01,
            faceConfidences: [0.90],
            faceCentroids: [CGPoint(x: 0.50, y: 0.45)],
            baselineConfidences: [0.90],
            baselineCentroids: [CGPoint(x: 0.50, y: 0.45)]
        ))
    }

    func testPostureDetectorWithNeuralEnginePinningHandlesBlankFrame() throws {
        let detector = PostureDetector()
        let buffer = try Self.makeBuffer(width: 256, height: 192)
        let poses = detector.detect(buffer, orientation: .up, at: 0.0, faces: [])
        XCTAssertTrue(poses.isEmpty)
    }

    func testAnalyzerLazyDetectorAvoidsUnusedAllocationWhenPreparedOutputProvided() throws {
        let analyzer = Analyzer()
        let buffer = try Self.makeBuffer(width: 256, height: 192)
        let prepared = DetectorOutput(faces: [], detectorMS: 12.5, optimized: true)
        let packet = try XCTUnwrap(analyzer.consume(buffer, orientation: .up, at: 0.0, prepared: prepared))
        XCTAssertEqual(packet.detectionMS, 12.5)
        XCTAssertEqual(packet.boxesOnly, !FaceDetector.supportsSurfaces)
        XCTAssertTrue(packet.frame.faces.isEmpty)
    }

    func testPresentationOrderDeterminismAcrossMixedOrientationsResolutionsAndVFR() throws {
        let times = [0.0, 0.04, 0.08, 0.095, 0.12, 0.35, 0.39, 0.43, 0.47, 0.51, 0.90, 0.94, 0.98]
        let orientations: [CGImagePropertyOrientation] = [.up, .up, .right, .right, .down, .left, .up,
                                                          .up, .upMirrored, .up, .up, .up, .up]
        var delivered: [Double] = []
        var readCosts: [Double] = []
        let pipeline = RecordedDetectorPipeline(configuration: .standard) { input, output in
            delivered.append(input.time)
            readCosts.append(input.readMS)
            XCTAssertEqual(input.decoder, "fixture")
            XCTAssertGreaterThanOrEqual(output.detectorMS, 0)
            XCTAssertEqual(output.conversionMS, 0)
            XCTAssertTrue(output.optimized)
        }
        for (i, t) in times.enumerated() {
            let w = i == 5 ? 320 : 256
            let c: UInt8 = i == 7 ? 200 : 10
            try pipeline.push(Self.makeInput(t, width: w, height: 192, orientation: orientations[i], r: c, g: c, b: c))
        }
        try pipeline.finish()
        XCTAssertEqual(delivered, times)
        XCTAssertEqual(readCosts, times.map { $0 * 10 })
    }

    func testBoundedConcurrencyNeverExceedsConfiguredInFlightBudget() throws {
        let lock = NSLock()
        var pushed = 0
        var delivered = 0
        var maxObservedGap = 0
        let budget = 6
        let config = RecordedDetectorPipeline.Configuration(maxChunkFrames: 3, maxChunkSpanSeconds: 0.15,
                                                            rectWorkers: 2, landmarkWorkers: 2,
                                                            maxInFlightFrames: budget)
        let pipeline = RecordedDetectorPipeline(configuration: config) { _, _ in
            usleep(4_000)
            lock.lock()
            delivered += 1
            lock.unlock()
        }
        for i in 0..<24 {
            try pipeline.push(Self.makeInput(Double(i) * 0.04))
            lock.lock()
            pushed += 1
            maxObservedGap = max(maxObservedGap, pushed - delivered)
            lock.unlock()
        }
        try pipeline.finish()
        XCTAssertEqual(delivered, 24)
        XCTAssertLessThanOrEqual(maxObservedGap, budget + 1)
    }

    func testConsumerErrorStopsPipelineAndPropagatesCleanly() throws {
        enum SampleError: Error, Equatable { case boom }
        var seen: [Double] = []
        let pipeline = RecordedDetectorPipeline(configuration: .standard) { input, _ in
            seen.append(input.time)
            if input.time >= 0.08 - 1e-9 { throw SampleError.boom }
        }
        var caught: Error?
        do {
            for i in 0..<20 {
                try pipeline.push(Self.makeInput(Double(i) * 0.04))
            }
            try pipeline.finish()
        } catch {
            caught = error
        }
        XCTAssertEqual(caught as? SampleError, .boom)
        XCTAssertEqual(seen, [0.0, 0.04, 0.08])
    }

    func testCancellationUnblocksImmediatelyWithoutHanging() async throws {
        let task = Task.detached { () throws -> Int in
            var delivered = 0
            let config = RecordedDetectorPipeline.Configuration(maxChunkFrames: 3, maxChunkSpanSeconds: 0.15,
                                                                rectWorkers: 2, landmarkWorkers: 2,
                                                                maxInFlightFrames: 4)
            let pipeline = RecordedDetectorPipeline(configuration: config) { _, _ in
                usleep(25_000)
                delivered += 1
            }
            do {
                for i in 0..<40 {
                    try pipeline.push(Self.makeInput(Double(i) * 0.04))
                }
                try pipeline.finish()
            } catch {
                pipeline.cancel(error: error)
                throw error
            }
            return delivered
        }
        try await Task.sleep(for: .milliseconds(60))
        let cancelStart = CACurrentMediaTime()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(CACurrentMediaTime() - cancelStart, 2.0)
        }
    }

    func testAnalyzerScanPreservesExactTimestampsAcrossVFRRotationAndThroughLimit() async throws {
        guard let ffmpeg = FFmpegAudio.installed else { throw XCTSkip("FFmpeg unavailable") }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("telemio-perf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func makeMovie(_ name: String, args: [String]) throws -> URL {
            let out = tempDir.appendingPathComponent(name)
            let proc = Process()
            proc.executableURL = ffmpeg
            proc.arguments = ["-nostdin", "-v", "error"] + args + [out.path]
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, "ffmpeg failed for \(name)")
            return out
        }

        // 1. Variable frame rate clip
        let vfr = try makeMovie("vfr.mov", args: [
            "-f", "lavfi", "-i", "color=c=black:size=320x180:rate=25:duration=1",
            "-vf", "select=eq(mod(n\\,2)\\,0)+eq(n\\,1)+eq(n\\,19)", "-fps_mode", "passthrough",
            "-c:v", "mjpeg", "-threads:v", "1"
        ])
        // 2. Rotated 90 degrees clip
        let rawRot = try makeMovie("raw_rot.mov", args: [
            "-f", "lavfi", "-i", "color=c=black:size=180x320:rate=25:duration=1",
            "-c:v", "mjpeg", "-threads:v", "1"
        ])
        let rotated = try makeMovie("rotated.mov", args: [
            "-i", rawRot.path, "-metadata:s:v:0", "rotate=90", "-c", "copy"
        ])

        for url in [vfr, rotated] {
            var serialTimes: [Double] = []
            try await Analyzer.scan(url, serialReference: true) { batch in
                serialTimes.append(contentsOf: batch.frames.map(\.time))
            }
            var fastTimes: [Double] = []
            var firstBatchSize: Int?
            try await Analyzer.scan(url, serialReference: false) { batch in
                if firstBatchSize == nil { firstBatchSize = batch.count }
                fastTimes.append(contentsOf: batch.frames.map(\.time))
            }
            XCTAssertEqual(fastTimes, serialTimes, "Timestamps diverged for \(url.lastPathComponent)")
            XCTAssertEqual(firstBatchSize, 1, "First batch should emit immediately for low time-to-first-result")
        }

        // 3. `through:` limit truncation must match serial reference exactly
        var serialLimited: [Double] = []
        try await Analyzer.scan(vfr, through: 0.45, serialReference: true) { batch in
            serialLimited.append(contentsOf: batch.frames.map(\.time))
        }
        var fastLimited: [Double] = []
        try await Analyzer.scan(vfr, through: 0.45, serialReference: false) { batch in
            fastLimited.append(contentsOf: batch.frames.map(\.time))
        }
        XCTAssertEqual(fastLimited, serialLimited)
        XCTAssertFalse(fastLimited.isEmpty)
        XCTAssertLessThanOrEqual(fastLimited.last ?? .infinity, 0.45)
    }

    func testFrameBudgetUsesPaddedRowsAndHonorsSmallerConfiguredLimit() {
        XCTAssertEqual(RecordedDetectorPipeline.frameBudget(bytesPerRow: 5_120, height: 720, requested: 8), 6)
        XCTAssertEqual(RecordedDetectorPipeline.frameBudget(bytesPerRow: 7_680, height: 1_080, requested: 8), 4)
        XCTAssertEqual(RecordedDetectorPipeline.frameBudget(bytesPerRow: 8_192, height: 1_080, requested: 8), 3)
        XCTAssertEqual(RecordedDetectorPipeline.frameBudget(bytesPerRow: 15_360, height: 2_160, requested: 8), 2)
        XCTAssertEqual(RecordedDetectorPipeline.frameBudget(bytesPerRow: 5_120, height: 720, requested: 1), 1)
    }

    func testResolutionJumpFlushesPartiallyFilledChunkBeforeWaitingForBudget() async throws {
        let finished = expectation(description: "all frames delivered after a resolution increase")
        let producer = Task.detached {
            var times: [Double] = []
            let config = RecordedDetectorPipeline.Configuration(exactWarmupSeconds: 0)
            let pipeline = RecordedDetectorPipeline(configuration: config) { input, _ in times.append(input.time) }
            defer { finished.fulfill() }
            try pipeline.push(Self.makeInput(0))
            // Two followers have not reached the chunk limit. The next frame
            // shrinks the admission budget to two and must release those slots.
            try pipeline.push(Self.makeInput(0.02))
            try pipeline.push(Self.makeInput(0.04))
            try pipeline.push(Self.makeInput(0.06, width: 2048, height: 1440))
            try pipeline.finish()
            return times
        }
        await fulfillment(of: [finished], timeout: 10)
        producer.cancel()
        let times = try await producer.value
        XCTAssertEqual(times, [0, 0.02, 0.04, 0.06])
    }

    func testFollowerRejectsMismatchedAndInvalidBaselineValues() {
        let point = CGPoint(x: 0.5, y: 0.45)
        for confidences: [Double] in [[], [0.87, 0.90], [.nan]] {
            XCTAssertTrue(RecordedDetectorPipeline.shouldReacquireFollower(
                hasIncompleteLandmarks: false, maxCentroidOffset: 0.05,
                faceConfidences: [0.86], faceCentroids: [point],
                baselineConfidences: confidences, baselineCentroids: [point]
            ))
        }
    }

    func testEarlyFollowerUsesOwnChunkBaselineAndRunsFullReacquisitionOnce() throws {
        final class Detector: RecordedFaceDetecting {
            let frames: [CVPixelBuffer]
            let finalFollower = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var retries = [Int]()

            init(frames: [CVPixelBuffer]) { self.frames = frames }

            func detectRectangles(_ buffer: CVPixelBuffer,
                                  orientation: CGImagePropertyOrientation) throws -> [VNFaceObservation] {
                [VNFaceObservation(boundingBox: CGRect(x: 0.1, y: 0.2, width: 0.15, height: 0.15))]
            }

            func detectLandmarks(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                                 faces: [VNFaceObservation]) throws -> FaceDetector.LandmarkPassResult {
                let index = try XCTUnwrap(frames.firstIndex { $0 === buffer })
                // Frame zero is a weak, unrelated reference. In the next chunk the
                // strong keyframe must finish after its weak first follower.
                if index == 1 {
                    XCTAssertEqual(finalFollower.wait(timeout: .now() + 5), .success)
                } else if index == 3 {
                    finalFollower.signal()
                }
                let confidence = index.isMultiple(of: 2) ? 0.4 : 0.9
                return FaceDetector.LandmarkPassResult(detections: [], minLandmarkConfidence: confidence,
                                                       maxCentroidOffset: 0, hasIncompleteLandmarks: false,
                                                       faceConfidences: [confidence],
                                                       faceCentroids: [CGPoint(x: 0.5, y: 0.45)])
            }

            func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> [Detection] {
                let index = try XCTUnwrap(frames.firstIndex { $0 === buffer })
                lock.withLock { retries.append(index) }
                return []
            }
        }

        let inputs = try (0..<4).map { try Self.makeInput(Double($0) * 0.04) }
        let detector = Detector(frames: inputs.map(\.image))
        var delivered: [Double] = []
        let config = RecordedDetectorPipeline.Configuration(maxChunkFrames: 3, exactWarmupSeconds: 0)
        let pipeline = RecordedDetectorPipeline(configuration: config, makeDetector: { _ in detector }) { input, _ in
            delivered.append(input.time)
        }
        for input in inputs { try pipeline.push(input) }
        try pipeline.finish()
        XCTAssertEqual(delivered, inputs.map(\.time))
        XCTAssertEqual(detector.retries, [2])
    }

    func testLateLiveRefreshCannotRestorePreviousSixteenTileLayout() async throws {
        final class Fixture: @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var requests = 0

            func rectangles() -> [VNFaceObservation] {
                let iteration = lock.withLock { requests += 1; return requests }
                if iteration == 2 {
                    entered.signal()
                    _ = release.wait(timeout: .now() + 5)
                }
                return (0..<(iteration < 3 ? 16 : 1)).map { index in
                    let x = CGFloat(index % 4) * 0.25
                    let y = CGFloat(index / 4) * 0.25
                    return VNFaceObservation(boundingBox: CGRect(x: x, y: y, width: 0.15, height: 0.15))
                }
            }
        }
        let fixture = Fixture()
        let detector = LiveFaceDetector(boxesOnly: false, refreshInterval: 0.25,
                                        stage1Runner: { _, _ in fixture.rectangles() },
                                        stage2Runner: { _, _, rects in
            let faces = rects.map {
                Detection(box: $0.boundingBox, points: [CGPoint(x: 0.2, y: 0.2)],
                          quality: 0.95, brow: 0.1, eye: 0.2, mouth: 0.1)
            }
            return FaceDetector.LandmarkPassResult(detections: faces, minLandmarkConfidence: 0.9,
                                                   maxCentroidOffset: 0.02, hasIncompleteLandmarks: false)
        })
        defer { detector.stop() }
        let previous = try Self.makeBuffer()
        let current = try Self.makeBuffer(r: 255, g: 255, b: 255)
        XCTAssertEqual(try detector.detect(previous, orientation: .up, at: 0).faces.count, 16)
        XCTAssertTrue(detector.refreshRectanglesIfDue(previous, orientation: .up, at: 0.25))
        XCTAssertEqual(fixture.entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try detector.detect(current, orientation: .up, at: 0.3).faces.count, 1)
        fixture.release.signal()
        await detector.drain()
        XCTAssertEqual(detector.cachedRectangleCount, 1)
        XCTAssertEqual(detector.stats.backgroundRefreshes, 0)
        XCTAssertEqual(try detector.detect(current, orientation: .up, at: 0.33).faces.count, 1)
        XCTAssertEqual(detector.stats.fastPathHits, 1)
        _ = try detector.detect(current, orientation: .up, at: 0.32)
        _ = try detector.detect(current, orientation: .up, at: 1.0)
        XCTAssertEqual(detector.stats.syncFallbacks, 4, "A rewind or capture gap must invalidate cached rectangles")
        detector.stop()
        XCTAssertThrowsError(try detector.detect(current, orientation: .up, at: 1.04))
    }

    // Deterministic comparison of two detector implementations on the same
    // recording. These source-local track numbers are not biometric identities.
    // Scan IDs and initial epochs are random/local. Compare only the same
    // source, at identical timestamps and cut boundaries. A correspondence
    // must be reciprocal and unique across frames, never just at one onset.
    private func alignedEvents(_ events: [MotionEvent], frames: [AnalysisFrame],
                               reference: [AnalysisFrame]) -> [MotionEvent] {
        struct Key: Hashable { let epoch: UInt64; let id: Int }
        var mapping: [Key: Key] = [:], inverse: [Key: Key] = [:]
        var ambiguous = Set<Key>(), conflicted = Set<Key>()
        var support: [Key: Int] = [:], observed: [Key: Int] = [:]
        var lastA: UInt64?, lastB: UInt64?
        func missing(_ event: MotionEvent) -> MotionEvent {
            var value = event
            value.sourceEpoch = 0  // Valid recorded identities always have a nonzero epoch.
            return value
        }
        guard frames.count == reference.count else { return events.map(missing) }
        for (a,b) in zip(frames, reference) {
            guard a.time == b.time, let ea = a.sourceEpoch, let eb = b.sourceEpoch, ea != 0, eb != 0,
                  (ea != lastA) == (eb != lastB) else { return events.map(missing) }
            lastA = ea
            lastB = eb
            for face in a.faces {
                let lhs = Key(epoch: ea, id: face.id)
                observed[lhs, default: 0] += 1
                let targets = b.faces.filter { FocusedAnalysis.overlap(face.box, $0.box) >= 0.70 }
                guard targets.count == 1, let target = targets.first,
                      a.faces.filter({ FocusedAnalysis.overlap(target.box, $0.box) >= 0.70 }).count == 1 else {
                    if !targets.isEmpty { ambiguous.insert(lhs) }
                    continue
                }
                let rhs = Key(epoch: eb, id: target.id)
                if let old = mapping[lhs], old != rhs { ambiguous.insert(lhs) }
                if let old = inverse[rhs], old != lhs { conflicted.insert(rhs) }
                mapping[lhs] = rhs
                inverse[rhs] = lhs
                support[lhs, default: 0] += 1
            }
        }
        return events.map { event in
            let key = Key(epoch: event.sourceEpoch, id: event.track)
            guard let dest = mapping[key], !ambiguous.contains(key), !conflicted.contains(dest),
                  let count = support[key], count >= 3, count * 10 >= observed[key, default: 0] * 9
            else { return missing(event) }
            return MotionEvent(track: dest.id, start: event.start, end: event.end, label: event.label,
                change: event.change, peakTime: event.peakTime, category: event.category,
                sourceEpoch: dest.epoch, confirmation: event.confirmation, recovery: event.recovery)
        }
    }

    func testIndependentScansNeedMatchingGeometryAndCutBoundaries() {
        func sample(_ id: Int, _ x: Double) -> FaceSample {
            .init(id: id, box: CGRect(x: x, y: 0.1, width: 0.14, height: 0.14),
                  points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
        }
        func frames(_ id: Int, _ epoch: UInt64) -> [AnalysisFrame] {
            (0..<4).map { i in AnalysisFrame(time: Double(i), faces: [sample(id, 0.1), sample(id+1, 0.6)], sourceEpoch: epoch) }
        }
        let source = frames(10, 72), candidate = frames(7, 100)
        let ref = MotionEvent(track: 10, start: 1, end: 2, label: "Blink", change: -40, sourceEpoch: 72)
        let event = MotionEvent(track: 7, start: 1, end: 2, label: "Blink", change: -40, sourceEpoch: 100)
        func score(_ rows: [AnalysisFrame]) -> Int {
            eventF1(candidate: alignedEvents([event], frames: rows, reference: source), reference: [ref]).matched
        }
        XCTAssertEqual(score(candidate), 1)
        var cut = candidate
        cut[3].sourceEpoch = 101
        XCTAssertEqual(score(cut), 0)
        var swapped = candidate
        swapped[2] = AnalysisFrame(time: 2, faces: [sample(7, 0.6), sample(8, 0.1)], sourceEpoch: 100)
        XCTAssertEqual(score(swapped), 0)
        var ambiguous = candidate
        ambiguous[1] = AnalysisFrame(time: 1, faces: [sample(7, 0.1), sample(8, 0.1)], sourceEpoch: 100)
        XCTAssertEqual(score(ambiguous), 0)
    }

    private func eventF1(candidate: [MotionEvent], reference: [MotionEvent],
                         tolerance: Double = 0.25) -> (p: Double, r: Double, f1: Double, matched: Int) {
        struct Key: Hashable {
            let epoch: UInt64
            let track: Int
            let category: MotionEvent.Category
            let label: String
            init(_ event: MotionEvent) {
                epoch = event.sourceEpoch
                track = event.track
                category = event.category
                label = event.label
            }
        }
        let referenceGroups = Dictionary(grouping: reference, by: Key.init)
        var matched = 0
        for (key, events) in Dictionary(grouping: candidate, by: Key.init) {
            guard let expected = referenceGroups[key] else { continue }
            let starts = expected.map(\.start).sorted()
            // The earliest compatible pair maximizes the one-to-one match count.
            var i = 0
            for onset in events.map(\.start).sorted() {
                while i < starts.count && starts[i] < onset - tolerance { i += 1 }
                if i < starts.count && starts[i] <= onset + tolerance {
                    matched += 1
                    i += 1
                }
            }
        }
        let p = Double(matched) / Double(max(1, candidate.count))
        let r = Double(matched) / Double(max(1, reference.count))
        return (p, r, (p + r) > 0 ? 2 * p * r / (p + r) : 0, matched)
    }

    func testEventFidelityRequiresSameTrackAndEpochAndOneToOneOnsets() {
        func event(_ track: Int, _ start: Double, _ epoch: UInt64 = 0) -> MotionEvent {
            MotionEvent(track: track, start: start, end: start + 0.1, label: "Blink", change: -40, sourceEpoch: epoch)
        }
        let reference = [event(1, 1), event(1, 1.24)]
        XCTAssertEqual(eventF1(candidate: [event(2, 1), event(1, 1.24, 1)], reference: reference).matched, 0)
        XCTAssertEqual(eventF1(candidate: [event(1, 1.2), event(1, 1.42)], reference: reference).matched, 2)
        XCTAssertEqual(eventF1(candidate: [event(1, 1), event(1, 1)], reference: [event(1, 1)]).matched, 1)
        XCTAssertEqual(eventF1(candidate: [], reference: []).f1, 0)
    }

    func testExactTwoStageModeMatchesSerialReferenceOnOptionalRealClip() async throws {
        let environment = ProcessInfo.processInfo.environment
        let explicit = environment["TELEMIO_PERF_CLIP"]
        guard let path = explicit ?? environment["TELEMIO_TRACK_FIXTURE"], !path.isEmpty else {
            throw XCTSkip("Set TELEMIO_PERF_CLIP to run real-clip fidelity comparison")
        }
        guard FileManager.default.isReadableFile(atPath: path) else {
            return XCTFail("The selected fidelity clip is not readable")
        }
        guard FaceDetector.supportsSurfaces else {
            if explicit != nil { return XCTFail("Landmark fidelity requires Vision surfaces. This host supports boxes only.") }
            throw XCTSkip("This host supports boxes only. Landmark fidelity is unverified.")
        }
        let url = URL(fileURLWithPath: path)

        struct ScanSummary {
            var frames: [AnalysisFrame] = []
            var events: [MotionEvent] = []
            var detectorCosts: [Double] = []
            var wallSeconds: Double = 0
            var firstBatchMS: Double?
            var firstLandmarkMS: Double?

            var fps: Double { Double(frames.count) / max(wallSeconds, 1e-6) }
            var faceSamples: Int { frames.reduce(0) { $0 + $1.faces.count } }
            var landmarkSamples: Int { frames.reduce(0) { $0 + $1.faces.filter(\.hasLandmarks).count } }
            // Compare at each timestamp. Missing pitch can silently drop
            // nod cues even when all face and landmark counts are identical.
            var pitchReadings: [Int] {
                frames.map { frame in frame.faces.filter { $0.dynamics?.pitch?.isFinite == true }.count }
            }
            var browReadings: Int { frames.reduce(0) { $0 + $1.faces.filter { $0.brow?.isFinite == true }.count } }
            var eyeReadings: Int { frames.reduce(0) { $0 + $1.faces.filter { $0.eye?.isFinite == true }.count } }
            var mouthReadings: Int { frames.reduce(0) { $0 + $1.faces.filter { $0.mouth?.isFinite == true }.count } }
        }

        func runScan(serial: Bool, config: RecordedDetectorPipeline.Configuration = .standard) async throws -> ScanSummary {
            var summary = ScanSummary()
            let t0 = CACurrentMediaTime()
            try await Analyzer.scan(url, serialReference: serial, pipelineConfiguration: config) { batch in
                let now = CACurrentMediaTime()
                if summary.firstBatchMS == nil { summary.firstBatchMS = (now - t0) * 1000 }
                if summary.firstLandmarkMS == nil,
                   batch.frames.contains(where: { $0.faces.contains(where: \.hasLandmarks) }) {
                    summary.firstLandmarkMS = (now - t0) * 1000
                }
                summary.frames.append(contentsOf: batch.frames)
                summary.events.append(contentsOf: batch.events)
                summary.detectorCosts.append(contentsOf: batch.detectorCostsMS)
            }
            summary.wallSeconds = CACurrentMediaTime() - t0
            return summary
        }

        let baseline = try await runScan(serial: true)
        guard baseline.landmarkSamples > 0, !baseline.events.isEmpty else {
            return XCTFail("Use a fidelity clip with measurable landmarks and movement events")
        }
        func pct(_ vals: [Double], _ f: Double) -> Double {
            let s = vals.sorted()
            guard !s.isEmpty else { return 0 }
            return s[max(0, min(s.count - 1, Int(ceil(Double(s.count) * f)) - 1))]
        }
        print("PARITY | serial      | fps=\(String(format: "%.2f", baseline.fps)) | det p50=\(String(format: "%.1f", pct(baseline.detectorCosts, 0.5))) p95=\(String(format: "%.1f", pct(baseline.detectorCosts, 0.95))) | lm=\(baseline.landmarkSamples) brow=\(baseline.browReadings) mov=\(baseline.events.count)")
        let runList: [(String, RecordedDetectorPipeline.Configuration, Double)] = [
            ("exact", .exact, 0.999),
            ("standard", .standard, 0.80),
        ]
        for (name, cfg, minF1) in runList {
            let cand = try await runScan(serial: false, config: cfg)
            let aligned = alignedEvents(cand.events, frames: cand.frames, reference: baseline.frames)
            let f1 = eventF1(candidate: aligned, reference: baseline.events)
            print("PARITY | \(name.padding(toLength: 11, withPad: " ", startingAt: 0)) | fps=\(String(format: "%.2f", cand.fps)) | det p50=\(String(format: "%.1f", pct(cand.detectorCosts, 0.5))) p95=\(String(format: "%.1f", pct(cand.detectorCosts, 0.95))) | lm=\(cand.landmarkSamples) brow=\(cand.browReadings) mov=\(cand.events.count) | F1=\(String(format: "%.3f", f1.f1)) (P=\(String(format: "%.3f", f1.p)) R=\(String(format: "%.3f", f1.r)))")

            XCTAssertEqual(cand.frames.map(\.time), baseline.frames.map(\.time), "\(name): timestamps diverged")
            XCTAssertEqual(cand.frames.filter { !$0.faces.isEmpty }.count,
                           baseline.frames.filter { !$0.faces.isEmpty }.count, "\(name): framesWithFaces diverged")
            XCTAssertEqual(cand.frames.filter { $0.faces.contains(where: \.hasLandmarks) }.count,
                           baseline.frames.filter { $0.faces.contains(where: \.hasLandmarks) }.count, "\(name): framesWithLandmarks diverged")
            XCTAssertGreaterThanOrEqual(Double(cand.landmarkSamples) / Double(max(1, baseline.landmarkSamples)), 0.99, "\(name): landmark coverage regressed")
            XCTAssertGreaterThanOrEqual(Double(cand.browReadings) / Double(max(1, baseline.browReadings)), 0.99, "\(name): brow reading coverage regressed")
            XCTAssertGreaterThanOrEqual(Double(cand.eyeReadings) / Double(max(1, baseline.eyeReadings)), 0.99, "\(name): eye reading coverage regressed")
            XCTAssertGreaterThanOrEqual(Double(cand.mouthReadings) / Double(max(1, baseline.mouthReadings)), 0.99, "\(name): mouth reading coverage regressed")
            XCTAssertGreaterThanOrEqual(f1.f1, minF1, "\(name): event agreement F1 \(f1.f1) below \(minF1)")
            if name == "exact" {
                XCTAssertEqual(cand.faceSamples, baseline.faceSamples)
                XCTAssertEqual(cand.landmarkSamples, baseline.landmarkSamples)
                XCTAssertEqual(cand.browReadings, baseline.browReadings)
                XCTAssertEqual(cand.pitchReadings, baseline.pitchReadings)
                XCTAssertEqual(cand.events.count, baseline.events.count)
            }
        }
    }
}
