import AVFoundation
import CoreGraphics
import CoreVideo
import QuartzCore
import ScreenCaptureKit
import Vision
import XCTest
@testable import Telemio

final class LiveHardwareOptimizationTests: XCTestCase {
    private func makeBGRA(width: Int, height: Int, topColor: UInt32 = 0xffff0000,
                          bottomColor: UInt32 = 0xff0000ff) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixel)
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            base.advanced(by: y * row).initializeMemory(
                as: UInt32.self,
                repeating: y < height / 2 ? topColor : bottomColor,
                count: width
            )
        }
        return buffer
    }

    private func makeVideoSample(_ buffer: CVPixelBuffer, pts: Double) throws -> CMSampleBuffer {
        var description: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescriptionOut: &description
        )
        XCTAssertEqual(fmtStatus, noErr)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer,
            formatDescription: try XCTUnwrap(description),
            sampleTiming: &timing, sampleBufferOut: &sample
        )
        XCTAssertEqual(status, noErr)
        return try XCTUnwrap(sample)
    }

    private func makePCMSample(rate: Double = 48_000, count: Int = 960,
                               frequency: Double = 200, pts: Double) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        var description: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: format.streamDescription,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &description
        )
        XCTAssertEqual(fmtStatus, noErr)
        let byteLength = count * MemoryLayout<Float>.stride
        var block: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: byteLength,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
            dataLength: byteLength, flags: 0, blockBufferOut: &block
        )
        XCTAssertEqual(allocStatus, noErr)
        let data = try XCTUnwrap(block)
        var floats = [Float](repeating: 0, count: count)
        for i in 0..<count {
            floats[i] = 0.25 * Float(sin(2.0 * Double.pi * frequency * (pts + Double(i) / rate)))
        }
        let replaceStatus = floats.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!, blockBuffer: data,
                offsetIntoDestination: 0, dataLength: byteLength
            )
        }
        XCTAssertEqual(replaceStatus, noErr)
        var sample: CMSampleBuffer?
        let createStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: data,
            formatDescription: try XCTUnwrap(description),
            sampleCount: count,
            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 1_000_000),
            packetDescriptions: nil, sampleBufferOut: &sample
        )
        XCTAssertEqual(createStatus, noErr)
        return try XCTUnwrap(sample)
    }

    private func tileFaces(count: Int) -> [FaceSample] {
        let columns = Int(ceil(sqrt(Double(count))))
        let rows = (count + columns - 1) / columns
        let cellW = 1.0 / Double(columns)
        let cellH = 1.0 / Double(rows)
        return (0..<count).map { idx in
            let col = idx % columns
            let row = idx / columns
            let box = CGRect(
                x: Double(col) * cellW + cellW * 0.2,
                y: Double(row) * cellH + cellH * 0.2,
                width: cellW * 0.5,
                height: cellH * 0.5
            )
            return FaceSample(
                id: idx + 1, box: box, points: [CGPoint(x: box.midX, y: box.midY)],
                quality: 0.92, brow: 0, eye: 0, mouth: 0
            )
        }
    }

    // MARK: - 1. Event-Driven LiveMailbox Wakeup vs Polling

    private final class AtomicInt: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        func read() -> Int { lock.withLock { value } }
    }

    @MainActor
    private final class WakeupTracker {
        var box: LiveMailbox?
        var delaysMS: [Double] = []
        var wakeups = 0
    }

    @MainActor
    func testEventDrivenMailboxWakeupDeliversImmediatelyAndCoalesces() async throws {
        let producer = DispatchQueue(label: "Telemio.test.mailbox.producer", qos: .userInitiated)
        let tracker = WakeupTracker()
        let allReceived = expectation(description: "All immediate wakeups received")
        allReceived.expectedFulfillmentCount = 20

        final class TimestampMap: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Double: Double] = [:]
            func set(_ t: Double, host: Double) { lock.withLock { values[t] = host } }
            func get(_ t: Double) -> Double? { lock.withLock { values[t] } }
        }
        let timestamps = TimestampMap()

        let box = LiveMailbox {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    tracker.wakeups += 1
                    guard let entry = tracker.box?.take() else { return }
                    let now = CACurrentMediaTime()
                    if let sent = timestamps.get(entry.packet.frame.time) {
                        tracker.delaysMS.append((now - sent) * 1_000)
                    }
                    allReceived.fulfill()
                }
            }
        }
        tracker.box = box

        for i in 1...20 {
            let t = Double(i) * 0.033
            producer.async {
                timestamps.set(t, host: CACurrentMediaTime())
                let packet = Analyzer.Packet(frame: AnalysisFrame(time: t, faces: []), events: [],
                                             suggestion: nil, costMS: 1)
                box.send(packet, aspect: 16.0 / 10.0)
            }
            try await Task.sleep(for: .milliseconds(8))
        }

        await fulfillment(of: [allReceived], timeout: 5)
        XCTAssertEqual(tracker.delaysMS.count, 20)
        let sorted = tracker.delaysMS.sorted()
        let p95 = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
        // Event-driven wakeup avoids the 0..33.3 ms 30 Hz Timer polling wait.
        XCTAssertLessThan(p95, 15.0, "Expected immediate wakeup well under 30 Hz polling; got p95 \(p95) ms")
        XCTAssertEqual(box.stats().received, 20)
        XCTAssertEqual(box.stats().pending, false)

        // Coalescing: multiple sends before a take must fire only one wakeup.
        let coalescedWakeups = AtomicInt()
        let coalescedBox = LiveMailbox {
            coalescedWakeups.increment()
        }
        for i in 0..<5 {
            coalescedBox.send(Analyzer.Packet(frame: AnalysisFrame(time: Double(i), faces: []),
                                              events: [], suggestion: nil, costMS: 1), aspect: 1.6)
        }
        XCTAssertEqual(coalescedWakeups.read(), 1)
        XCTAssertEqual(coalescedBox.stats().replaced, 4)
        let taken = try XCTUnwrap(coalescedBox.take())
        XCTAssertEqual(taken.packet.frame.time, 4)

        // After close, no further wakeups fire.
        coalescedBox.close()
        coalescedBox.send(Analyzer.Packet(frame: AnalysisFrame(time: 5, faces: []),
                                          events: [], suggestion: nil, costMS: 1), aspect: 1.6)
        XCTAssertEqual(coalescedWakeups.read(), 1)
        XCTAssertNil(coalescedBox.take())
    }

    // MARK: - 2. 1, 5, 7, 16 Tiles at 1x and 2x Displays + Fast SIMD Scaler

    func testTileGeometriesAt1xAnd2xDisplaysPreserveAspectColorsAndBounds() async throws {
        let fixtureWindow = CGSize(width: 1120, height: 700)
        let expectedByScale: [(scale: CGFloat, capture: CGSize, preview: CGSize, replay: CGSize)] = [
            (1, CGSize(width: 1120, height: 700), CGSize(width: 1120, height: 700), CGSize(width: 960, height: 600)),
            (2, CGSize(width: 1920, height: 1200), CGSize(width: 1200, height: 750), CGSize(width: 960, height: 600))
        ]

        for entry in expectedByScale {
            let pixels = CaptureGeometry.pixels(fixtureWindow, scale: entry.scale)
            XCTAssertEqual(pixels, entry.capture)
            XCTAssertTrue(CaptureGeometry.fills(pixels, content: CGRect(origin: .zero, size: fixtureWindow)))

            let buffer = try makeBGRA(width: Int(pixels.width), height: Int(pixels.height))
            let preview = try XCTUnwrap(LiveImageScaler.previewImage(from: buffer, maxWidth: 1200))
            XCTAssertEqual(preview.width, Int(entry.preview.width))
            XCTAssertEqual(preview.height, Int(entry.preview.height))

            // Verify top-left orientation and red/blue channels survive vImage scaling.
            let verifyCtx = try XCTUnwrap(CGContext(
                data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            verifyCtx.draw(preview, in: CGRect(x: 0, y: 0, width: 4, height: 4))
            let bytes = try XCTUnwrap(verifyCtx.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertGreaterThan(bytes[0], 200) // Top row Red
            XCTAssertLessThan(bytes[2], 50)
            XCTAssertGreaterThan(bytes[50], 200) // Bottom row Blue

            // Verify RollingReplay vImage path produces exact 960x600 JPEG & purges cleanly.
            let replay = RollingReplay(appAudio: false, microphone: false)
            for tiles in [1, 5, 7, 16] {
                let faces = tileFaces(count: tiles)
                let t = Double(tiles) * 0.2
                replay.append(buffer, analysis: AnalysisFrame(time: t, faces: faces))
                await replay.drain()
                let stored = try XCTUnwrap(replay.frame(at: t))
                XCTAssertEqual(stored.analysis.faces.count, tiles)
                let decoded = try XCTUnwrap(stored.image())
                XCTAssertEqual(decoded.width, Int(entry.replay.width))
                XCTAssertEqual(decoded.height, Int(entry.replay.height))
            }
            XCTAssertGreaterThan(replay.retainedByteCount, 0)
            replay.stop()
            await replay.drain()
            XCTAssertEqual(replay.retainedByteCount, 0)
            XCTAssertNil(replay.window())
        }

        // Pooled staging buffer reuse keeps allocation count constant for matching dimensions.
        let src = try makeBGRA(width: 1920, height: 1200)
        var pool: CVPixelBuffer?
        let first = try XCTUnwrap(LiveImageScaler.copyScaledPixelBuffer(from: src, reusing: &pool, maxLongEdge: 960))
        let second = try XCTUnwrap(LiveImageScaler.copyScaledPixelBuffer(from: src, reusing: &pool, maxLongEdge: 960))
        XCTAssertTrue(first === second)
        XCTAssertEqual(CVPixelBufferGetWidth(first), 960)
        XCTAssertEqual(CVPixelBufferGetHeight(first), 600)
    }

    // MARK: - 3. LivePostureLane Non-Blocking, Cut Reset, Overlap Eviction, & Buffer Purge

    func testAsyncPostureLaneNeverBlocksDeliveryAndPurgesOnCutAndStop() async throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let lane = LivePostureLane(interval: 0.16, maxLongEdge: 640) { _, _, time, faces, size in
            started.signal()
            _ = release.wait(timeout: .now() + 5)
            return faces.compactMap { face in
                PostureSample(
                    time: time, track: face.id,
                    joints: [
                        .leftShoulder: CGPoint(x: min(0.95, face.box.midX + 0.08), y: min(0.95, face.box.maxY + 0.1)),
                        .rightShoulder: CGPoint(x: max(0.05, face.box.midX - 0.08), y: min(0.95, face.box.maxY + 0.1))
                    ],
                    size: size
                )
            }
        }
        let buffer = try makeBGRA(width: 1920, height: 1200)
        let faces = tileFaces(count: 7)

        let submitStart = CACurrentMediaTime()
        lane.submitIfDue(buffer, orientation: .up, at: 1.0, faces: faces)
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)

        // While posture inference is blocked, latest() returns immediately (< 5 ms).
        let queryStart = CACurrentMediaTime()
        let immediate = lane.latest(at: 1.033, faces: faces)
        let queryMS = (CACurrentMediaTime() - queryStart) * 1_000
        XCTAssertTrue(immediate.isEmpty)
        XCTAssertLessThan(queryMS, 5.0)
        XCTAssertLessThan((queryStart - submitStart) * 1_000, 100.0)

        release.signal()
        await lane.drain()
        XCTAssertTrue(lane.hasStagingBuffer)

        // Within 200 ms, all 7 tracks receive genuine timestamped poses.
        let populated = lane.latest(at: 1.066, faces: faces)
        XCTAssertEqual(populated.count, 7)
        XCTAssertTrue(populated.allSatisfy { $0.time == 1.0 })

        // Moving one face evicts only that track while preserving the remaining 6.
        var shifted = faces
        shifted[0] = FaceSample(
            id: faces[0].id,
            box: CGRect(x: 0.85, y: 0.85, width: 0.1, height: 0.1),
            points: [], quality: 1, brow: nil, eye: nil, mouth: nil
        )
        let afterMove = lane.latest(at: 1.1, faces: shifted)
        XCTAssertEqual(afterMove.count, 6)
        XCTAssertFalse(afterMove.contains { $0.track == faces[0].id })

        // Expired after 200 ms.
        XCTAssertTrue(lane.latest(at: 1.25, faces: faces).isEmpty)

        // Scene-cut reset while a posture inference is in flight discards the pre-cut result.
        lane.submitIfDue(buffer, orientation: .up, at: 1.3, faces: faces)
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        lane.reset()
        release.signal()
        await lane.drain()
        XCTAssertTrue(lane.latest(at: 1.33, faces: faces).isEmpty)

        // Terminal stop purges the private staging surface.
        lane.stop()
        await lane.drain()
        XCTAssertFalse(lane.isActive)
        XCTAssertFalse(lane.hasStagingBuffer)
    }

    // MARK: - 4. Pipelined WindowOutput Ordering, Zero Busy Drops on Overlap, Queue Depth, & Stop Safety

    func testPipelinedWindowOutputPreservesPresentationOrderAndBoundsInFlight() async throws {
        let size = CGSize(width: 128, height: 80)
        let frame0Started = DispatchSemaphore(value: 0)
        let frame1Started = DispatchSemaphore(value: 0)
        let releaseFrame0 = DispatchSemaphore(value: 0)
        let orderLock = NSLock()
        var committedTimes: [Double] = []

        let output = WindowOutput(
            maxInFlight: 2,
            prepare: { _, elapsed in
                if elapsed == 0 {
                    frame0Started.signal()
                    XCTAssertEqual(releaseFrame0.wait(timeout: .now() + 5), .success)
                } else {
                    frame1Started.signal()
                }
                return DetectorOutput(faces: [], detectorMS: 4, conversionMS: 0, optimized: true)
            },
            commit: { _, elapsed, result, analyzed in
                _ = try? result.get()
                orderLock.withLock { committedTimes.append(elapsed) }
                analyzed()
            },
            audio: nil,
            microphone: nil,
            failure: { _ in XCTFail("Unexpected capture failure") }
        )
        output.video.configure(window: size, pixels: size)

        let buf = try makeBGRA(width: Int(size.width), height: Int(size.height))
        let base = CACurrentMediaTime()
        let s0 = try makeVideoSample(buf, pts: base)
        let s1 = try makeVideoSample(buf, pts: base + 0.033)
        let s2 = try makeVideoSample(buf, pts: base + 0.066)

        output.receiveScreen(s0, status: .complete, content: nil, at: base + 0.001)
        XCTAssertEqual(frame0Started.wait(timeout: .now() + 5), .success)

        // Second frame arrives while first is still running: accepted into slot 2 (0 busy drops!).
        output.receiveScreen(s1, status: .complete, content: nil, at: base + 0.034)
        XCTAssertEqual(frame1Started.wait(timeout: .now() + 5), .success)

        // Third frame arrives while both slots are full: properly busy-dropped.
        output.receiveScreen(s2, status: .complete, content: nil, at: base + 0.067)

        // Even though frame 1 finished Stage 1 first, commit must wait for frame 0.
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertTrue(orderLock.withLock { committedTimes.isEmpty })

        releaseFrame0.signal()
        await output.drain()

        let committed = orderLock.withLock { committedTimes }
        XCTAssertEqual(committed.count, 2)
        XCTAssertEqual(committed[0], 0, accuracy: 0.0001)
        XCTAssertEqual(committed[1], 0.033, accuracy: 0.0001)
        XCTAssertEqual(output.clock.stats().input, 3)
        XCTAssertEqual(output.clock.stats().dropped, 1)

        let snap = output.timing.snapshot(at: CACurrentMediaTime())
        XCTAssertEqual(snap.videoInFlight, 0)
        XCTAssertEqual(snap.peakVideoInFlight, 2)
        XCTAssertEqual(snap.workerCompletions, 2)
    }

    // MARK: - 5. End-to-End Preview/Replay/Audio Invariants, Resize, Hidden, Interruption & Rapid Stop/Start

    @MainActor
    func testPreviewReplayAudioInvariantsAndRapidStopStartRecovery() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }

        for cycle in 0..<6 {
            session.beginLiveReview(title: "Cycle \(cycle)")
            session.appAudio = true
            session.micAudio = true
            session.postureEnabled = true
            let replay = RollingReplay(appAudio: true, microphone: true)
            session.rollingReplay = replay

            let winSize = CGSize(width: 1120, height: 700)
            let pxSize = CaptureGeometry.pixels(winSize, scale: cycle.isMultiple(of: 2) ? 2 : 1)
            let buf = try makeBGRA(width: Int(pxSize.width), height: Int(pxSize.height))
            let delivery = LiveMailbox()

            let output = WindowOutput(
                maxInFlight: 2,
                prepare: { _, _ in
                    DetectorOutput(faces: [], detectorMS: 2, conversionMS: 0, optimized: true)
                },
                commit: { buffer, elapsed, _, analyzed in
                    let frame = AnalysisFrame(time: elapsed, faces: self.tileFaces(count: 7))
                    let packet = Analyzer.Packet(frame: frame, events: [], suggestion: nil, costMS: 2)
                    analyzed()
                    let aspect = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(CVPixelBufferGetHeight(buffer))
                    let preview = LiveImageScaler.previewImage(from: buffer, maxWidth: 1200)
                    delivery.send(packet, aspect: aspect, preview: preview)
                    replay.append(buffer, analysis: frame)
                },
                audio: { pcm, t in replay.appendAppAudio(pcm, at: t) },
                microphone: { pcm, t in replay.appendMicrophone(pcm, at: t) },
                failure: { _ in }
            )
            output.video.configure(window: winSize, pixels: pxSize)

            let origin = CACurrentMediaTime()
            for i in 0..<5 {
                let pts = origin + Double(i) * 0.033
                let sample = try makeVideoSample(buf, pts: pts)
                output.receiveScreen(sample, status: .complete, content: CGRect(origin: .zero, size: winSize), at: pts + 0.001)
                let appPCM = try makePCMSample(frequency: 200, pts: pts)
                output.receive(appPCM, of: .audio, at: pts + 0.001)
                if #available(macOS 15.0, *) {
                    let micPCM = try makePCMSample(frequency: 320, pts: pts)
                    output.receive(micPCM, of: .microphone, at: pts + 0.001)
                }
            }
            await output.drain()
            await replay.drain()

            if let fresh = delivery.take(accepting: output.video.canDisplay,
                                         currentGeometry: output.video.canDisplay) {
                session.receive(fresh)
                _ = output.timing.receive(fresh.packet.frame.time, host: CACurrentMediaTime())
                XCTAssertNotNil(session.livePreview)
                XCTAssertEqual(session.livePreview?.frame.time, session.stageFrame?.time)
                XCTAssertEqual(session.currentFrame?.faces.count, 7)
            } else {
                XCTFail("Expected fresh packet on cycle \(cycle)")
            }

            // Exercise window resize, hidden/minimized, and blank/suspended recovery.
            let resizedWin = CGSize(width: 1440, height: 900)
            let resizedPx = CaptureGeometry.pixels(resizedWin, scale: 1)
            output.video.configure(window: resizedWin, pixels: resizedPx)
            let oldAfterResize = try makeVideoSample(buf, pts: origin + 0.25)
            output.receiveScreen(oldAfterResize, status: .complete, content: CGRect(origin: .zero, size: winSize), at: origin + 0.251)
            let resizedBuf = try makeBGRA(width: Int(resizedPx.width), height: Int(resizedPx.height))
            let newAfterResize = try makeVideoSample(resizedBuf, pts: origin + 0.30)
            output.receiveScreen(newAfterResize, status: .complete, content: CGRect(origin: .zero, size: resizedWin), at: origin + 0.301)
            output.receiveScreen(newAfterResize, status: .blank, content: nil, at: origin + 0.35)
            output.video.setVisible(false)
            output.video.setVisible(true)
            let resumed = try makeVideoSample(resizedBuf, pts: origin + 0.40)
            output.receiveScreen(resumed, status: .complete, content: CGRect(origin: .zero, size: resizedWin), at: origin + 0.401)
            await output.drain()
            let resumedElapsed = try XCTUnwrap(output.clock.elapsed())
            XCTAssertEqual(resumedElapsed, 0.40, accuracy: 1e-6)
            XCTAssertTrue(output.video.canDisplay(resumedElapsed))
            XCTAssertFalse(output.video.canDisplay(0.0))

            // Check audio packet accounting invariants before stopping.
            for gate in [output.audio?.packets, output.microphone?.packets].compactMap({ $0 }) {
                let s = gate.snapshot()
                XCTAssertLessThanOrEqual(s.inFlight, 8)
                XCTAssertEqual(s.offered, s.delivered + s.skipped + s.busyDrops + s.inFlight)
            }

            // Stop & verify total buffer purge.
            delivery.close()
            output.video.stop()
            session.stopLive()
            await output.drain()
            await replay.drain()
            XCTAssertFalse(replay.isActive)
            XCTAssertEqual(replay.retainedByteCount, 0)
            XCTAssertNil(replay.window())
            XCTAssertNil(session.rollingReplay)
            XCTAssertNil(session.livePreview)
            XCTAssertTrue(session.trace.isEmpty)
            XCTAssertEqual(delivery.stats().pending, false)
        }
    }

    // MARK: - 6. Local-Cell-Aware LiveFrameFingerprint (Global + Single-Tile Cuts in 7-16 Tile Grids)

    private func fillRect(_ buffer: CVPixelBuffer, x: Int, y: Int, w: Int, h: Int, color: UInt32) {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let row = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        for py in max(0, y)..<min(height, y + h) {
            let ptr = base.advanced(by: py * row).assumingMemoryBound(to: UInt32.self)
            for px in max(0, x)..<min(width, x + w) {
                ptr[px] = color
            }
        }
    }

    func testFrameFingerprintDetectsSingleTileSwapAndGlobalCutWithoutFalseAlarms() throws {
        let base = try makeBGRA(width: 1920, height: 1200, topColor: 0xff182028, bottomColor: 0xff182028)
        let fp0 = try XCTUnwrap(LiveFrameFingerprint(base, orientation: .up))

        // Identical frame -> continuous.
        let same = try makeBGRA(width: 1920, height: 1200, topColor: 0xff182028, bottomColor: 0xff182028)
        XCTAssertFalse(fp0.isDiscontinuous(from: try XCTUnwrap(LiveFrameFingerprint(same, orientation: .up))))

        // Small local movement (a mouth/head nod covering ~1 sample inside a 480x300 tile) -> continuous!
        let minorMotion = try makeBGRA(width: 1920, height: 1200, topColor: 0xff182028, bottomColor: 0xff182028)
        fillRect(minorMotion, x: 100, y: 80, w: 120, h: 90, color: 0xff8090a0)
        XCTAssertFalse(fp0.isDiscontinuous(from: try XCTUnwrap(LiveFrameFingerprint(minorMotion, orientation: .up))))

        // Single 1/16th tile swap (1 of 16 tiles, bottom-right 480x300 cell swapped to bright orange) -> discontinuous!
        let singleTileSwap = try makeBGRA(width: 1920, height: 1200, topColor: 0xff182028, bottomColor: 0xff182028)
        fillRect(singleTileSwap, x: 1440, y: 900, w: 480, h: 300, color: 0xffe88820)
        XCTAssertTrue(fp0.isDiscontinuous(from: try XCTUnwrap(LiveFrameFingerprint(singleTileSwap, orientation: .up))))

        // Global scene cut -> discontinuous!
        let globalCut = try makeBGRA(width: 1920, height: 1200, topColor: 0xffd0d0d0, bottomColor: 0xffd0d0d0)
        XCTAssertTrue(fp0.isDiscontinuous(from: try XCTUnwrap(LiveFrameFingerprint(globalCut, orientation: .up))))

        // Resolution or orientation change -> discontinuous!
        let resized = try makeBGRA(width: 1120, height: 700, topColor: 0xff182028, bottomColor: 0xff182028)
        XCTAssertTrue(fp0.isDiscontinuous(from: try XCTUnwrap(LiveFrameFingerprint(resized, orientation: .up))))
        XCTAssertTrue(fp0.isDiscontinuous(from: try XCTUnwrap(LiveFrameFingerprint(same, orientation: .right))))
    }

    // MARK: - 7. LiveFaceDetector Single-ANE Fast Path, Guardrails, Idle-Gap Refresh & Purge

    func testLiveFaceDetectorFastPathSingleTileFallbackDriftAndIdleRefreshPurge() async throws {
        final class MockState: @unchecked Sendable {
            private let lock = NSLock()
            var stage1Calls = 0
            var stage2Calls = 0
            var nextMinConf = 0.90
            var nextMaxOffset = 0.05
            var nextIncomplete = false
            var stage1Gate: DispatchSemaphore?
            var stage1Entered: DispatchSemaphore?

            func runStage1() -> [VNFaceObservation] {
                let (entered, gate) = lock.withLock { () -> (DispatchSemaphore?, DispatchSemaphore?) in
                    stage1Calls += 1
                    return (stage1Entered, stage1Gate)
                }
                entered?.signal()
                _ = gate?.wait(timeout: .now() + 5)
                return [
                    VNFaceObservation(boundingBox: CGRect(x: 0.1, y: 0.2, width: 0.12, height: 0.2)),
                    VNFaceObservation(boundingBox: CGRect(x: 0.5, y: 0.2, width: 0.12, height: 0.2))
                ]
            }

            func runStage2(_ faces: [VNFaceObservation]) -> FaceDetector.LandmarkPassResult {
                let (conf, off, inc) = lock.withLock { () -> (Double, Double, Bool) in
                    stage2Calls += 1
                    return (nextMinConf, nextMaxOffset, nextIncomplete)
                }
                let dets = faces.map { obs in
                    Detection(box: obs.boundingBox, points: [CGPoint(x: 0.2, y: 0.2)],
                              quality: 0.95, brow: 0.1, eye: 0.2, mouth: 0.1)
                }
                return FaceDetector.LandmarkPassResult(
                    detections: dets, minLandmarkConfidence: conf,
                    maxCentroidOffset: off, hasIncompleteLandmarks: inc
                )
            }

            func setStage2(conf: Double = 0.90, offset: Double = 0.05, incomplete: Bool = false) {
                lock.withLock {
                    nextMinConf = conf
                    nextMaxOffset = offset
                    nextIncomplete = incomplete
                }
            }

            func setStage1Gate(entered: DispatchSemaphore?, gate: DispatchSemaphore?) {
                lock.withLock {
                    stage1Entered = entered
                    stage1Gate = gate
                }
            }

            func counts() -> (Int, Int) { lock.withLock { (stage1Calls, stage2Calls) } }
        }

        let mock = MockState()
        let detector = LiveFaceDetector(
            boxesOnly: false,
            refreshInterval: 0.25,
            maxCacheAge: 1.0,
            stage1MaxLongEdge: 960,
            stage1Runner: { _, _ in mock.runStage1() },
            stage2Runner: { _, _, faces in mock.runStage2(faces) }
        )

        let buf = try makeBGRA(width: 1920, height: 1200, topColor: 0xff202020, bottomColor: 0xff202020)

        // Frame 0: cold start runs Stage-1 + Stage-2.
        let out0 = try detector.detect(buf, orientation: .up, at: 0.0)
        XCTAssertEqual(out0.faces.count, 2)
        XCTAssertEqual(mock.counts().0, 1)
        XCTAssertEqual(mock.counts().1, 1)
        XCTAssertEqual(detector.cachedRectangleCount, 2)

        // Frame 1: identical frame takes fast Stage-2-only path (0 Stage-1 calls!).
        let out1 = try detector.detect(buf, orientation: .up, at: 0.033)
        XCTAssertEqual(out1.faces.count, 2)
        XCTAssertEqual(mock.counts().0, 1)
        XCTAssertEqual(mock.counts().1, 2)
        XCTAssertEqual(detector.stats.fastPathHits, 1)

        // Frame 2: single 1/16th tile swap triggers immediate synchronous Stage-1 fallback!
        let swapped = try makeBGRA(width: 1920, height: 1200, topColor: 0xff202020, bottomColor: 0xff202020)
        fillRect(swapped, x: 0, y: 0, w: 480, h: 300, color: 0xfff0f0f0)
        _ = try detector.detect(swapped, orientation: .up, at: 0.066)
        XCTAssertEqual(mock.counts().0, 2)

        // Frame 3: Stage-2 severe centroid miss (> 0.45) triggers immediate synchronous Stage-1 fallback!
        mock.setStage2(offset: 0.48)
        _ = try detector.detect(swapped, orientation: .up, at: 0.100)
        XCTAssertEqual(mock.counts().0, 3)

        // Frame 4: Stage-2 incomplete landmarks triggers immediate synchronous Stage-1 fallback!
        mock.setStage2(incomplete: true)
        _ = try detector.detect(swapped, orientation: .up, at: 0.133)
        XCTAssertEqual(mock.counts().0, 4)

        // Frame 5: Stage-2 severe confidence loss (< 0.15) triggers immediate synchronous Stage-1 fallback!
        // Moderate dips (e.g., temporary blink at 0.30) keep fast-path delivery and request background refresh.
        mock.setStage2(conf: 0.90)
        _ = try detector.detect(swapped, orientation: .up, at: 0.166) // fast path with 0.90 confidence
        XCTAssertEqual(mock.counts().0, 4)
        mock.setStage2(conf: 0.30)
        _ = try detector.detect(swapped, orientation: .up, at: 0.183) // moderate dip -> fast path (no sync stall)
        XCTAssertEqual(mock.counts().0, 4)
        mock.setStage2(conf: 0.10)
        _ = try detector.detect(swapped, orientation: .up, at: 0.200) // severe loss -> fallback!
        XCTAssertEqual(mock.counts().0, 5)

        // Idle-gap background refresh copies private 960x600 staging buffer (zero SCStream retention).
        mock.setStage2(conf: 0.90)
        _ = try detector.detect(swapped, orientation: .up, at: 0.233)
        let beforeBg = mock.counts().0
        XCTAssertFalse(detector.refreshRectanglesIfDue(swapped, orientation: .up, at: 0.30)) // < 0.25s interval
        XCTAssertTrue(detector.refreshRectanglesIfDue(swapped, orientation: .up, at: 0.60))  // due!
        // Immediately wipe source buffer: background refresh uses its own private staging buffer.
        fillRect(swapped, x: 0, y: 0, w: 1920, h: 1200, color: 0xff000000)
        await detector.drain()
        XCTAssertEqual(mock.counts().0, beforeBg + 1)
        XCTAssertEqual(detector.stats.backgroundRefreshes, 1)
        XCTAssertTrue(detector.hasBackgroundStagingBuffer)

        // In-flight refresh invalidated by reset() must not publish stale cache.
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        mock.setStage1Gate(entered: entered, gate: release)
        XCTAssertTrue(detector.refreshRectanglesIfDue(buf, orientation: .up, at: 1.0))
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        detector.reset()
        XCTAssertEqual(detector.cachedRectangleCount, 0)
        release.signal()
        await detector.drain()
        XCTAssertEqual(detector.cachedRectangleCount, 0)
        mock.setStage1Gate(entered: nil, gate: nil)

        // Terminal stop purges background staging surface & cached boxes.
        detector.stop()
        await detector.drain()
        XCTAssertFalse(detector.isActive)
        XCTAssertFalse(detector.hasBackgroundStagingBuffer)
        XCTAssertEqual(detector.cachedRectangleCount, 0)
    }

    // MARK: - 8. Off-Critical-Path Preview Pairing, Coalescing, Stale Rejection & Zero Timing Distortion

    @MainActor
    func testOffCriticalPathPreviewPairingAndStaleInvalidation() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "PreviewPairing")

        let wakeups = AtomicInt()
        let box = LiveMailbox { wakeups.increment() }

        let buf = try makeBGRA(width: 1920, height: 1200)
        let img1 = try XCTUnwrap(LiveImageScaler.previewImage(from: buf, maxWidth: 1200))
        let img2 = try XCTUnwrap(LiveImageScaler.previewImage(from: buf, maxWidth: 1200))

        let frame1 = AnalysisFrame(time: 1.0, faces: tileFaces(count: 7))
        let packet1 = Analyzer.Packet(frame: frame1, events: [], suggestion: nil, costMS: 15)

        // 1. Worker delivers analysis packet FIRST without preview -> immediate wakeup!
        box.send(packet1, aspect: 16.0 / 10.0)
        XCTAssertEqual(wakeups.read(), 1)
        let entry1 = try XCTUnwrap(box.take())
        session.receive(entry1)
        XCTAssertEqual(session.performance.shown, 1)
        XCTAssertEqual(box.stats().offered, 1)
        XCTAssertEqual(box.stats().received, 1)
        XCTAssertNil(session.livePreview)

        // 2. Worker finishes preview scaling off critical path and pushes paired preview.
        box.sendPreview(img1, for: frame1, aspect: 16.0 / 10.0)
        XCTAssertEqual(wakeups.read(), 2)
        let previewUpdate1 = try XCTUnwrap(box.takePreview())
        session.applyPreview(previewUpdate1)
        XCTAssertTrue(session.liveImage === img1)
        XCTAssertEqual(session.stageFrame?.time, 1.0)
        // Must NEVER increment packet counters or UI analysis receipts!
        XCTAssertEqual(session.performance.shown, 1)
        XCTAssertEqual(box.stats().offered, 1)
        XCTAssertEqual(box.stats().received, 1)

        // 3. Failed preview conversion (nil) survives coalescing with a newer packet and clears old image.
        let frame2 = AnalysisFrame(time: 1.1, faces: tileFaces(count: 7))
        let frame3 = AnalysisFrame(time: 1.133, faces: tileFaces(count: 7))
        box.sendPreview(nil, for: frame2, aspect: 16.0 / 10.0)
        box.send(Analyzer.Packet(frame: frame3, events: [], suggestion: nil, costMS: 15), aspect: 16.0 / 10.0)
        let entry3 = try XCTUnwrap(box.take())
        session.receive(entry3)
        XCTAssertNil(session.liveImage)
        XCTAssertNil(session.stageFrame)
        XCTAssertEqual(session.currentFrame?.time, 1.133)

        // 4. Stale / pre-resize preview is rejected by takePreview(accepting:).
        box.sendPreview(img2, for: frame1, aspect: 16.0 / 10.0)
        let staleCleared = try XCTUnwrap(box.takePreview(accepting: { $0 >= 1.1 }))
        session.applyPreview(staleCleared)
        XCTAssertNil(session.livePreview)

        // 5. Close purges any pending preview and suppresses further wakeups.
        let countBeforeClose = wakeups.read()
        box.sendPreview(img2, for: frame3, aspect: 16.0 / 10.0)
        box.close()
        XCTAssertNil(box.takePreview())
        box.sendPreview(img2, for: frame3, aspect: 16.0 / 10.0)
        XCTAssertEqual(wakeups.read(), countBeforeClose + 1)
    }

    // MARK: - 9. LivePostureLane GPU Pinning & Fast 2x Decimation Color Fidelity

    func testPostureLanePinnedToGPUAndFast2xDecimationPreservesColors() throws {
        let lane = LivePostureLane()
        let probe = VNDetectHumanBodyPoseRequest()
        if LiveComputeDevice.preferredGPU(for: probe) != nil {
            XCTAssertTrue(lane.computeDeviceIsGPU, "LivePostureLane must pin pose inference to GPU to avoid ANE contention")
        }
        lane.stop()

        // Verify exact 2x decimation path (1920x1200 -> 960x600) preserves RGB channels & orientation.
        let src = try makeBGRA(width: 1920, height: 1200, topColor: 0xffff0000, bottomColor: 0xff0000ff)
        let scaled = try XCTUnwrap(LiveImageScaler.scaledBGRA(from: src, targetWidth: 960, targetHeight: 600))
        XCTAssertEqual(scaled.width, 960)
        XCTAssertEqual(scaled.height, 600)
        let cg = try XCTUnwrap(scaled.makeCGImage())
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 4, height: 4))
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[0], 200)  // Top half Red
        XCTAssertLessThan(bytes[2], 50)
        XCTAssertGreaterThan(bytes[50], 200) // Bottom half Blue
    }
}
