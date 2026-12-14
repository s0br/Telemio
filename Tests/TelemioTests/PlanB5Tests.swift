import AVFoundation
import ScreenCaptureKit
import XCTest
@testable import Telemio

/// In-process interruption injection. These tests do not open any device,
/// request permission, or post sleep notifications to the system.
final class PlanB5Tests: XCTestCase {
    private let size = CGSize(width: 64, height: 32)

    private func frame(_ t: Double, x: CGFloat = 0.2, epoch: UInt64 = 1) -> AnalysisFrame {
        let face = FaceSample(id: 7, box: CGRect(x: x, y: 0.3, width: 0.1, height: 0.2),
                              points: [], quality: 0, brow: nil, eye: nil, mouth: nil)
        return AnalysisFrame(time: t, faces: [face], sourceEpoch: epoch)
    }

    private func packet(_ f: AnalysisFrame) -> Analyzer.Packet {
        .init(frame: f, events: [], suggestion: nil, costMS: 1)
    }

    private func image() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8,
                                              bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        return try XCTUnwrap(context.makeImage())
    }

    func testCropUsesExactDisplayedFrameEvenWhenTelemetryHasAdvanced() throws {
        let shown = frame(1), later = frame(1.05, x: 0.7)
        let preview = LivePreview(image: try image(), frame: shown, aspect: 2)
        func crop(_ trace: [AnalysisFrame], track: Int? = 7, time: Double = 1.05,
                  aspect: CGFloat = 2) -> LiveCropSnapshot? {
            LiveCropSnapshot(preview: preview, selected: track, trace: trace, time: time,
                             aspect: aspect, viewport: CGSize(width: 240, height: 115))
        }
        let snapshot = try XCTUnwrap(crop([later]))
        XCTAssertTrue(snapshot.preview.image === preview.image)
        XCTAssertEqual(snapshot.preview.frame.time, 1)
        XCTAssertEqual(snapshot.face.box.minX, 0.2)
        let projected = snapshot.crop.picture
        XCTAssertEqual((snapshot.crop.reticle.minX - projected.minX) / projected.width, 0.2, accuracy: 0.0001)
        XCTAssertFalse(snapshot.face.hasLandmarks)
        XCTAssertNil(crop([later], track: nil))
        XCTAssertNil(crop([later], track: 6))
        XCTAssertNil(crop([later], aspect: 1))
        XCTAssertNil(crop([later], time: 1.36))
        XCTAssertNil(crop([frame(0.9)]))
        XCTAssertNil(crop([frame(1.05, epoch: 2)]))
        XCTAssertNil(crop([.init(time: 1.02, faces: [], sourceEpoch: 1), later]))
    }

    func testFocusSpendsOnePreviewSlotEarlyAndRepaysIt() {
        let box = LiveMailbox()
        XCTAssertTrue(box.wantsPreview(frame(1), after: -1))
        box.focus(on: 8)
        XCTAssertFalse(box.wantsPreview(frame(1.04), after: 1))
        box.focus(on: 7)
        XCTAssertFalse(box.wantsPreview(frame(1.01), after: 1))
        XCTAssertTrue(box.wantsPreview(frame(1.05), after: 1))
        box.focus(on: nil)
        box.focus(on: 7)
        XCTAssertFalse(box.wantsPreview(frame(1.1), after: 1.05))
        XCTAssertFalse(box.wantsPreview(frame(1.19), after: 1.05))
        XCTAssertTrue(box.wantsPreview(frame(1.2), after: 1.05))
        var last = 1.2, count = 0
        for index in 1...300 {
            box.focus(on: nil)
            box.focus(on: 7)
            let time = 1.2 + Double(index) / 30
            if box.wantsPreview(frame(time), after: last) { last = time; count += 1 }
        }
        XCTAssertEqual(count, 100)
        box.close()
        XCTAssertFalse(box.wantsPreview(frame(15), after: last))
    }

    func testMailboxRejectsLateImagesAcrossCutsAndAccountsForClosure() throws {
        let box = LiveMailbox()
        let pixels = try image()
        let before = frame(1), after = frame(1.03, epoch: 2)
        let old = Analyzer.Packet(frame: before, events: [], suggestion: "old", costMS: 1)
        box.send(old, aspect: 2, preview: pixels)
        box.send(packet(after), aspect: 2)
        box.sendPreview(pixels, for: before, aspect: 2)
        let entry = try XCTUnwrap(box.take())
        guard case .replace(nil) = entry.preview else { return XCTFail("Stale preview survived") }
        XCTAssertTrue(entry.packet.clearCaption)
        XCTAssertNil(entry.caption)
        box.sendPreview(pixels, for: after, aspect: 2)
        box.sendPreview(nil, for: before, aspect: 2)
        guard case .replace(let pair?) = try XCTUnwrap(box.takePreview()) else {
            return XCTFail("Late failure replaced current picture")
        }
        XCTAssertEqual(pair.frame.time, after.time)
        box.sendPreview(nil, for: frame(1.08, epoch: 2), aspect: 2)
        box.sendPreview(pixels, for: after, aspect: 2)
        guard case .replace(nil) = try XCTUnwrap(box.takePreview()) else {
            return XCTFail("A delayed image crossed a newer conversion failure")
        }
        box.send(packet(frame(1.1, epoch: 2)), aspect: 2)
        XCTAssertTrue(box.stats().balanced)
        box.close()
        box.close()
        XCTAssertEqual(box.stats().offered, 3)
        XCTAssertEqual(box.stats().replaced, 1)
        XCTAssertEqual(box.stats().received, 1)
        XCTAssertEqual(box.stats().stale, 1)
        XCTAssertTrue(box.stats().balanced)
        XCTAssertNil(box.take())
        XCTAssertNil(box.takePreview())
    }

    func testResizeEqualDensityScreenMoveAndBlankRecoveryDeadline() {
        let first = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let second = first.offsetBy(dx: first.width, dy: 0)
        var watch = CaptureWatch(size: size, scale: 2, now: 0, screen: first)
        let resized = CGSize(width: 128, height: 72)
        func check(_ time: Double, _ dims: CGSize, _ screen: CGRect,
                   visible: Bool = true, received: Bool = true, authorized: Bool = true) -> CaptureWatch.Action {
            watch.observe(size: dims, scale: 2, visible: visible, authorized: authorized,
                          received: received, now: time, screen: screen)
        }
        XCTAssertEqual(check(1, size, first), .keep)
        XCTAssertEqual(check(2, size, second), .reconfigure)
        XCTAssertEqual(check(3, resized, second), .reconfigure)
        XCTAssertEqual(check(60, resized, second), .keep)
        XCTAssertEqual(check(61, resized, second, received: false), .keep)
        XCTAssertEqual(check(73, resized, second, received: false), .timeout)
        XCTAssertEqual(check(74, resized, second, visible: false), .hidden)
        XCTAssertEqual(check(200, resized, second), .reconfigure)
        XCTAssertEqual(check(201, resized, second, visible: false, authorized: false), .lostPermission)
        let blocker: [String: Any] = [kCGWindowLayer as String: 0,
                                      kCGWindowOwnerPID as String: pid_t(2),
                                      kCGWindowBounds as String: first.dictionaryRepresentation]
        XCTAssertFalse(CaptureGeometry.uncovered(first, stack: [blocker], ownPID: 1))
        XCTAssertTrue(CaptureGeometry.uncovered(second, stack: [blocker], ownPID: 1))
    }

    @MainActor
    func testSleepDetachesLiveSessionAndStaleNotificationCannotEndRestart() async throws {
        let source = LiveSource()
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Local test")
        XCTAssertNil(session.rollingReplay)
        let replay = RollingReplay(appAudio: true, microphone: false)
        session.rollingReplay = replay
        replay.appendAppAudio([0.2], at: 1)
        let box = LiveMailbox()
        box.send(packet(frame(1)), aspect: 2, preview: try image())
        session.receive(try XCTUnwrap(box.take()))
        session.selected = 7
        let history = session.participantHistory
        XCTAssertFalse(history.window(track: 7, at: 1).segments(for: HUDSignal.centerX).isEmpty)
        let onSleep = source.sleepHandler { session.stopLive(reason: $0) }
        onSleep()
        XCTAssertTrue(session.liveEnded)
        XCTAssertNil(session.selected)
        XCTAssertNil(session.livePreview)
        XCTAssertTrue(session.trace.isEmpty)
        history.append([frame(2)])
        XCTAssertTrue(history.window(track: 7, at: 2).segments(for: HUDSignal.centerX).isEmpty)
        XCTAssertEqual(replay.retainedByteCount, 0)
        XCTAssertNil(session.rollingReplay)
        session.beginLiveReview(title: "Restart")
        onSleep()
        XCTAssertFalse(session.liveEnded)
        XCTAssertNil(session.livePreview)
        XCTAssertNil(session.rollingReplay)
        session.stopLive()
    }

    func testOneReplayOwnerRevocationAndTerminalPurge() {
        let replay = RollingReplay(appAudio: true, microphone: true)
        let first = UUID(), second = UUID()
        let cancelled = DispatchSemaphore(value: 0)
        XCTAssertTrue(replay.claimPlayback(first, sound: .both) { cancelled.signal() })
        XCTAssertFalse(replay.claimPlayback(second, sound: .app) { XCTFail() })
        replay.disable(.mic)
        XCTAssertEqual(cancelled.wait(timeout: .now()), .success)
        XCTAssertFalse(replay.claimPlayback(first, sound: .mic) { XCTFail() })
        XCTAssertTrue(replay.claimPlayback(second, sound: .app) { cancelled.signal() })
        replay.releasePlayback(first)
        XCTAssertFalse(replay.claimPlayback(first, sound: .muted) { XCTFail() })
        replay.stop()
        replay.stop()
        XCTAssertEqual(cancelled.wait(timeout: .now()), .success)
        XCTAssertEqual(cancelled.wait(timeout: .now()), .timedOut)
        XCTAssertFalse(replay.claimPlayback(first, sound: .muted) { XCTFail() })
        XCTAssertEqual(replay.channels, [.muted])
        XCTAssertEqual(replay.retainedByteCount, 0)
    }

    private func video(_ seconds: Int64) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        let result = CVPixelBufferCreate(nil, 64, 32, kCVPixelFormatType_32BGRA, nil, &pixel)
        XCTAssertEqual(result, kCVReturnSuccess)
        let image = try XCTUnwrap(pixel)
        var description: CMVideoFormatDescription?
        let format = CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                                  formatDescriptionOut: &description)
        XCTAssertEqual(format, noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMTime(value: seconds, timescale: 1),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image,
            formatDescription: try XCTUnwrap(description), sampleTiming: &timing, sampleBufferOut: &sample)
        XCTAssertEqual(status, noErr)
        return try XCTUnwrap(sample)
    }

    private func pcm() throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let count = 160
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: nil, asbd: format.streamDescription,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &description)
        XCTAssertEqual(status, noErr)
        let length = count * MemoryLayout<Float>.stride
        var block: CMBlockBuffer?
        let allocated = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
            blockLength: length, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: 0, blockBufferOut: &block)
        XCTAssertEqual(allocated, noErr)
        let data = try XCTUnwrap(block)
        XCTAssertEqual(CMBlockBufferFillDataBytes(with: 0, blockBuffer: data,
                                                  offsetIntoDestination: 0, dataLength: length), noErr)
        var sample: CMSampleBuffer?
        let created = CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: data,
            formatDescription: try XCTUnwrap(description), sampleCount: count,
            presentationTimeStamp: CMTime(value: 4, timescale: 1), packetDescriptions: nil, sampleBufferOut: &sample)
        XCTAssertEqual(created, noErr)
        return try XCTUnwrap(sample)
    }

    func testMinimizationDropsQueuedMediaAndBoundsEachProductionLane() async throws {
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let audio: ([Float], Double) -> Void = { _, _ in
            entered.signal()
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
        }
        let sink = WindowOutput(frame: { _, _, analyzed in
            entered.signal()
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            analyzed()
        }, audio: audio, microphone: audio, failure: { _ in XCTFail() })
        let app = try XCTUnwrap(sink.audio), mic = try XCTUnwrap(sink.microphone)
        let block = try pcm(), sample = try video(4)
        sink.video.configure(window: size, pixels: size)
        sink.receiveScreen(sample, status: .complete, content: nil, at: 4)
        app.offer(block, at: 0)
        mic.offer(block, at: 0)
        for _ in 0..<3 { XCTAssertEqual(entered.wait(timeout: .now() + 5), .success) }
        for index in 1...12 {
            sink.receiveScreen(sample, status: .complete, content: nil, at: 4)
            for input in [app, mic] { input.offer(block, at: Double(index) / 100) }
        }
        for input in [app, mic] {
            let stats = input.packets.snapshot()
            XCTAssertTrue(stats.balanced)
            XCTAssertEqual(stats.inFlight, 8)
            XCTAssertEqual(stats.busyDrops, 5)
        }
        let initial = sink.video.audioEpoch
        sink.video.setVisible(false)
        XCTAssertNil(sink.video.audioEpoch)
        XCTAssertFalse(sink.video.canDisplay(0))
        for input in [app, mic] { input.offer(block, at: 0.2) }
        sink.video.configure(window: size, pixels: size)
        XCTAssertNil(sink.video.audioEpoch)
        XCTAssertTrue(sink.video.admit(1, pixels: size, content: nil))
        XCTAssertNotEqual(sink.video.audioEpoch, initial)
        for _ in 0..<3 { resume.signal() }
        await sink.drain()
        XCTAssertEqual(sink.clock.stats().input, 13)
        XCTAssertEqual(sink.clock.stats().dropped, 12)
        let metrics = sink.timing.snapshot(at: CACurrentMediaTime())
        XCTAssertEqual(metrics.peakVideoInFlight, 1)
        XCTAssertEqual(metrics.videoInFlight, 0)
        XCTAssertEqual(metrics.workerCompletions, 1)
        for input in [app, mic] {
            let stats = input.packets.snapshot()
            XCTAssertTrue(stats.balanced)
            XCTAssertEqual(stats.inFlight, 0)
            XCTAssertEqual(stats.offered, 13)
            XCTAssertEqual(stats.delivered, 1)
            XCTAssertEqual(stats.skipped, 7)
        }
        sink.receiveScreen(sample, status: .suspended, content: nil, at: 6)
        XCTAssertNil(sink.video.audioEpoch)
        XCTAssertFalse(sink.video.receivedVideo)
        XCTAssertFalse(sink.video.canDisplay(1))
        XCTAssertTrue(sink.video.stop())
        XCTAssertFalse(sink.video.stop())
        sink.receiveScreen(sample, status: .complete, content: nil, at: 7)
        XCTAssertEqual(sink.clock.stats().input, 13)
    }

    @MainActor
    func testHiddenConfigurationDisablesBothInputsAndNeverRestoresRevokedMic() async {
        let source = LiveSource()
        let sink = WindowOutput(frame: { _, _, _ in XCTFail() }, audio: { _, _ in XCTFail() },
                                microphone: { _, _ in XCTFail() }, failure: { _ in XCTFail() })
        let paused = source.configuration(size, 1, sink, visible: false)
        XCTAssertFalse(paused.capturesAudio)
        if #available(macOS 15, *) { XCTAssertFalse(paused.captureMicrophone) }
        sink.microphone?.disable()
        let resumed = source.configuration(size, 1, sink, visible: true)
        XCTAssertTrue(resumed.capturesAudio)
        if #available(macOS 15, *) { XCTAssertFalse(resumed.captureMicrophone) }
    }
}
