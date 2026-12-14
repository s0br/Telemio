import CoreGraphics
import CoreVideo
import XCTest
@testable import Telemio

final class RollingReplayTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0.0
        func read() -> Double { lock.withLock { value } }
        func advance(_ delta: Double) { lock.withLock { value += delta } }
    }

    private func buffer(width: Int = 64, height: Int = 32) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &result)
        XCTAssertEqual(status, kCVReturnSuccess)
        let image = try XCTUnwrap(result)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
        let row = CVPixelBufferGetBytesPerRow(image)
        for i in 0..<height {
            pixels.advanced(by: row * i).initializeMemory(as: UInt32.self,
                repeating: i < height/2 ? 0xffff0000 : 0xff0000ff, count: width)
        }
        return image
    }

    func testRealCompressionScalesAndPreservesTopLeftOrientationAndHUDClock() async throws {
        let replay = RollingReplay(appAudio: false, microphone: false)
        let image = try buffer(width: 1280, height: 720)
        let face = FaceSample(id: 7, box: .init(x: 0.2, y: 0.3, width: 0.2, height: 0.1),
                              points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
        replay.append(image, analysis: .init(time: 2.1, faces: [face]))
        // The original buffer is immediately reusable by ScreenCaptureKit.
        XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
        memset(CVPixelBufferGetBaseAddress(image), 0, CVPixelBufferGetBytesPerRow(image) * 720)
        CVPixelBufferUnlockBaseAddress(image, [])
        await replay.drain()
        XCTAssertNil(replay.frame(at: 2.099))
        let frame = try XCTUnwrap(replay.frame(at: 2.11))
        XCTAssertEqual(frame.time, 2.1)
        XCTAssertEqual(frame.analysis.faces.first?.id, 7)
        XCTAssertNil(replay.frame(at: 2.46))
        let decoded = try XCTUnwrap(frame.image())
        XCTAssertEqual(decoded.width, 960)
        XCTAssertEqual(decoded.height, 540)
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: 4, height: 4))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[0], 200)
        XCTAssertLessThan(bytes[2], 50)
        XCTAssertGreaterThan(bytes[50], 200)
        replay.stop()
    }

    @MainActor
    func testDeliveryReplayTargetsLeadingEdgeAndRespectsOptIn() async throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.beginLiveReview(title: "Generated replay")
        s.replayRecentDelivery()
        XCTAssertNil(s.replayTarget)
        let replay = RollingReplay(appAudio: true, microphone: true, clock: { 0 })
        s.rollingReplay = replay
        let image = try buffer()
        for time in [3.0, 12.0, 17.9] {
            replay.append(image, analysis: .init(time: time, faces: []))
            await replay.drain()
        }
        s.replayRecentDelivery()
        XCTAssertEqual(s.sheet, .replay)
        XCTAssertEqual(s.replayTarget, 4.5)
        s.stopLive()
        XCTAssertNil(replay.window())
    }

    func testRetentionCadenceAndNoLookaheadAcrossStalls() async throws {
        let clock = Clock()
        let replay = RollingReplay(appAudio: true, microphone: false, clock: { clock.read() })
        let image = try buffer()
        for time in [0.0, 0.03, 0.101, 2.0, 3.0, 14.8, 15.2, 15.1] {
            replay.append(image, analysis: .init(time: time, faces: []))
            await replay.drain()
        }
        let window = try XCTUnwrap(replay.window())
        XCTAssertEqual(window.count, 4)
        XCTAssertEqual(window.range, 2...15.2)
        XCTAssertNil(replay.frame(at: 0.101))
        XCTAssertEqual(replay.history(at: 15).map(\.time), [14.8])
        XCTAssertNil(replay.frame(at: 15.19))
        replay.appendAppAudio([0.9], at: 15.2)
        clock.advance(16)
        XCTAssertNil(replay.window())
        XCTAssertEqual(replay.audio(.app, at: 15.2, count: 1), [0])
        replay.stop()
    }

    func testContinuousCaptureKeepsOnlyLatestFifteenSecondsOnSharedClock() async throws {
        let replay = RollingReplay(appAudio: true, microphone: true, clock: { 0 })
        let image = try buffer()
        let app = [Float](repeating: 0.25, count: 1600)
        let mic = [Float](repeating: 0.50, count: 1600)
        for i in 0..<240 {
            let t = Double(i) / 10
            replay.append(image, analysis: .init(time: t, faces: []))
            replay.appendAppAudio(app, at: t)
            replay.appendMicrophone(mic, at: t)
            await replay.drain()
        }
        let window = try XCTUnwrap(replay.window())
        XCTAssertEqual(window.range, 9...24)
        XCTAssertEqual(window.count, 150)
        XCTAssertNil(replay.frame(at: 8.99))
        XCTAssertEqual(replay.frame(at: 9)?.time, 9)
        XCTAssertEqual(replay.audio(.both, at: 8.99, count: 1), [0])
        XCTAssertEqual(replay.audio(.both, at: 9, count: 1), [0.375])
        XCTAssertEqual(replay.history(at: 23.9).count, 30)
        replay.stop()
    }

    func testConsentBlocksUnselectedInputsAndInvalidPackets() {
        let replay = RollingReplay(appAudio: false, microphone: true, clock: { 0 })
        XCTAssertEqual(replay.channels, [.muted, .mic])
        replay.appendMicrophone([0.75, 2, -.infinity], at: 1)
        replay.appendAppAudio([1], at: 30)
        replay.appendMicrophone([1], at: -.infinity)
        replay.appendMicrophone([1], at: -1)
        replay.appendMicrophone([1], at: 1e30)
        XCTAssertNil(replay.audio(.app, at: 1, count: 3))
        XCTAssertNil(replay.audio(.both, at: 1, count: 3))
        XCTAssertNil(replay.audio(.muted, at: 1, count: 3))
        XCTAssertNil(replay.audio(.mic, at: .nan, count: 1))
        XCTAssertNil(replay.audio(.mic, at: 1, count: Int.max))
        XCTAssertEqual(replay.audio(.mic, at: 1, count: 3), [0.75, 1, 0])
        replay.stop()
    }

    func testLateIncreasingPacketDoesNotRestartRetention() {
        let clock = Clock()
        let replay = RollingReplay(appAudio: true, microphone: false, clock: { clock.read() })
        replay.appendAppAudio(Array(repeating: 0.5, count: 1600), at: 0)
        clock.advance(14)
        replay.appendAppAudio(Array(repeating: 0.25, count: 1600), at: 0.1)
        XCTAssertEqual(replay.audio(.app, at: 0, count: 1), [0.5])
        clock.advance(2)
        XCTAssertEqual(replay.audio(.app, at: 0, count: 1), [0])
        XCTAssertEqual(replay.audio(.app, at: 0.1, count: 1), [0])
    }

    func testSeparateAudioOffsetsOverlappingPacketsGapsAndPruning() {
        let replay = RollingReplay(appAudio: true, microphone: true, clock: { 0 })
        let interval = 1.0 / Double(RollingReplay.sampleRate)
        replay.appendAppAudio([0.1, 0.2, 0.3], at: 2)
        replay.appendAppAudio([0.8, 0.4], at: 2 + 2 * interval)
        replay.appendMicrophone([0.2, 0.6], at: 2 + 4 * interval)
        XCTAssertEqual(replay.audio(.app, at: 2, count: 7), [0.1, 0.2, 0.3, 0.4, 0, 0, 0])
        XCTAssertEqual(replay.audio(.mic, at: 2, count: 7), [0, 0, 0, 0, 0.2, 0.6, 0])
        XCTAssertEqual(replay.audio(.both, at: 2, count: 7), [0.05, 0.1, 0.15, 0.2, 0.1, 0.3, 0])
        replay.appendAppAudio([1], at: 17 + 1.25 * interval)
        XCTAssertEqual(replay.audio(.app, at: 2, count: 4), [0, 0, 0, 0.4])
        replay.appendMicrophone([1], at: 100)
        XCTAssertEqual(replay.audio(.both, at: 2, count: 7), [0, 0, 0, 0, 0, 0, 0])
        replay.stop()
    }

    func testTerminalStopPurgesAudioAndRejectsInFlightFrames() async throws {
        let replay = RollingReplay(appAudio: true, microphone: true)
        let image = try buffer(width: 1920, height: 1080)
        replay.appendAppAudio([0.4], at: 1)
        replay.appendMicrophone([0.2], at: 1)
        replay.append(image, analysis: .init(time: 1, faces: []))
        replay.stop()
        replay.appendAppAudio([0.9], at: 2)
        replay.append(image, analysis: .init(time: 2, faces: []))
        await replay.drain()
        XCTAssertFalse(replay.isActive)
        XCTAssertNil(replay.window())
        XCTAssertNil(replay.frame(at: 1))
        XCTAssertNil(replay.frame(at: 2))
        XCTAssertNil(replay.audio(.both, at: 1, count: 1))
        XCTAssertNil(replay.audio(.app, at: 2, count: 1))
        replay.stop()
    }
}
