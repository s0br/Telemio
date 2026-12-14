import AVFoundation
import ScreenCaptureKit
import XCTest
@testable import Telemio

/// Exercise the real delivery queues with in-memory CoreMedia samples. No
/// SCStream, picker, audio device, authorization request or network access.
final class LiveContractTests: XCTestCase {
    private let size = CGSize(width: 64, height: 32)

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

    @MainActor func testConfigurationTracksEnabledInputsWithoutStartingCapture() async {
        let source = LiveSource()
        let output = WindowOutput(frame: { _, _, _ in XCTFail() }, audio: { _, _ in XCTFail() },
                                  microphone: { _, _ in XCTFail() }, failure: { _ in XCTFail() })
        let config = source.configuration(size, 2, output)
        XCTAssertEqual(config.width, 128)
        XCTAssertEqual(config.height, 64)
        XCTAssertTrue(config.capturesAudio)
        XCTAssertTrue(config.excludesCurrentProcessAudio)
        XCTAssertEqual(config.channelCount, 1)
        XCTAssertEqual(config.sampleRate, 48_000)
        XCTAssertEqual(config.queueDepth, 3)
        XCTAssertEqual(config.minimumFrameInterval, CMTime(value: 1, timescale: 30))
        XCTAssertFalse(config.showsCursor)
        XCTAssertTrue(config.preservesAspectRatio)
        if #available(macOS 15.0, *) { XCTAssertTrue(config.captureMicrophone) }
        output.audio?.disable()
        output.microphone?.disable()
        let silent = source.configuration(.zero, .nan, output)
        XCTAssertFalse(silent.capturesAudio)
        XCTAssertEqual(silent.width, 2)
        if #available(macOS 15.0, *) { XCTAssertFalse(silent.captureMicrophone) }
        XCTAssertNil(source.overlayTiming)
        XCTAssertNil(source.metrics())
        XCTAssertFalse(source.inCurrentGeometry(0))
        source.stop()
        source.stop()
    }

    func testScreenGapsClearGeometryAndBusyDropIsNotAReceipt() async throws {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let stopped = expectation(description: "Stopped status was delivered")
        let output = WindowOutput(frame: { _, time, analyzed in
            if time == 0 {
                entered.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                analyzed()
            }
        }, audio: nil, microphone: nil, failure: { detail in
            XCTAssertFalse(detail.isEmpty)
            stopped.fulfill()
        })
        output.video.configure(window: size, pixels: size)
        let frame = try video(5), next = try video(6), third = try video(7)
        let start = CACurrentMediaTime()
        output.receive(frame, of: .screen, at: start) // missing ScreenCaptureKit metadata
        output.receiveScreen(frame, status: .complete, content: nil, at: start)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        output.receiveScreen(next, status: .complete, content: nil, at: start)
        release.signal()
        await output.drain()
        XCTAssertEqual(output.clock.stats().input, 2)
        XCTAssertEqual(output.clock.stats().dropped, 1)
        XCTAssertTrue(output.video.canDisplay(0))
        XCTAssertNotNil(output.timing.receive(0, host: CACurrentMediaTime()))
        XCTAssertNil(output.timing.receive(1, host: CACurrentMediaTime()))
        output.receiveScreen(next, status: .idle, content: nil, at: start)
        output.receiveScreen(next, status: .blank, content: nil, at: start)
        XCTAssertFalse(output.video.canDisplay(0))
        output.receiveScreen(next, status: .suspended, content: nil, at: start)
        output.receiveScreen(next, status: .complete, content: CGRect(x: 0, y: 0, width: 1, height: 1), at: start)
        output.receiveScreen(third, status: .complete, content: nil, at: start)
        await output.drain()
        XCTAssertTrue(output.video.canDisplay(2))
        let stats = output.timing.snapshot(at: CACurrentMediaTime())
        XCTAssertEqual(stats.workerCompletions, 2)
        XCTAssertEqual(stats.timedReceipts, 1)
        XCTAssertEqual(stats.omissions?.invalidSamples, 1)
        XCTAssertEqual(stats.omissions?.blankOrSuspended, 2)
        XCTAssertEqual(stats.omissions?.inactiveOrIdle, 1)
        XCTAssertEqual(stats.omissions?.admissionRejected, 1)
        XCTAssertEqual(stats.omissions?.missingAnalysis, 1)
        XCTAssertEqual(stats.omissions?.timestampGapsOver100MS, 2)
        output.receiveScreen(third, status: .stopped, content: nil, at: start)
        await fulfillment(of: [stopped], timeout: 5)
        XCTAssertFalse(output.video.active)
        output.receive(frame, of: .screen, at: start)
        XCTAssertEqual(output.clock.stats().input, 4)
    }

    func testAppAudioBackpressureDoesNotBlockMicAndRevocationDiscardsQueuedPCM() async throws {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let other = DispatchSemaphore(value: 0)
        let sink = WindowOutput(frame: { _, _, _ in XCTFail() }, audio: { samples, time in
            XCTAssertEqual(time, 0)
            XCTAssertEqual(samples.count, 160)
            XCTAssertTrue(samples.allSatisfy { $0 == 0 })
            entered.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }, microphone: { samples, _ in
            XCTAssertEqual(samples.count, 160)
            other.signal()
        }, failure: { _ in XCTFail() })
        let sample = try pcm()
        let app = try XCTUnwrap(sink.audio)
        sink.receive(sample, of: .audio, at: 4)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        for _ in 0..<8 { sink.receive(sample, of: .audio, at: 4) }
        if #available(macOS 15, *) {
            sink.receive(sample, of: .microphone, at: 4)
            XCTAssertEqual(other.wait(timeout: .now() + 5), .success)
        }
        XCTAssertEqual(app.packets.snapshot().inFlight, 8)
        app.disable()
        sink.receive(sample, of: .audio, at: 4)
        release.signal()
        await sink.drain()
        let packets = app.packets.snapshot()
        XCTAssertEqual(packets.offered, 9)
        XCTAssertEqual(packets.inFlight, 0)
        XCTAssertEqual(packets.delivered, 1)
        XCTAssertEqual(packets.skipped, 7)
        XCTAssertEqual(packets.busyDrops, 1)
        XCTAssertEqual(sink.clock.stats().input, 0)
    }

    func testInvalidPCMDisablesOnlyItsOwnInput() async throws {
        let sink = WindowOutput(frame: { _, _, _ in XCTFail() }, audio: { _, _ in XCTFail() },
                                microphone: { _, _ in XCTFail() }, failure: { _ in XCTFail() })
        let sample = try video(2)
        sink.receive(sample, of: .audio, at: 2)
        await sink.drain()
        XCTAssertEqual(sink.audio?.packets.snapshot().skipped, 1)
        XCTAssertEqual(sink.audio?.enabled, false)
        XCTAssertEqual(sink.microphone?.enabled, true)
        CMSampleBufferInvalidate(sample)
        sink.receive(sample, of: .screen, at: 2)
        XCTAssertEqual(sink.timing.snapshot(at: 2).omissions?.invalidSamples, 1)
    }

    func testSummaryOmitsUnavailableClockAndSeparatesPresentationFromCallback() throws {
        let timing = CaptureTiming()
        timing.input(frame: 0, host: 10)
        let early = try XCTUnwrap(timing.receive(0, host: 10.01))
        XCTAssertFalse(early.summary.contains("Frame PTS"))
        XCTAssertFalse(early.summary.contains("FPS"))
        timing.input(frame: 1, host: 11, presentation: 10.8)
        timing.processed(host: 11.01)
        let measured = try XCTUnwrap(timing.receive(1, host: 11.02))
        XCTAssertTrue(measured.summary.contains("Frame PTS"))
        XCTAssertTrue(measured.summary.contains("FPS"))
        XCTAssertTrue(measured.summary.contains("Thermal state"))
        XCTAssertGreaterThan(try XCTUnwrap(measured.sourceAgeMS), measured.ageMS)
    }

    @MainActor func testMissingSpeechUsageDescriptionFailsBeforeAuthorization() async {
        guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") == nil else { return }
        do {
            _ = try await LiveTranscriber.start(onLines: { _ in XCTFail() }, onError: { _ in XCTFail() })
            XCTFail("Unbundled speech should be unavailable")
        } catch {
            XCTAssertEqual(error as? LocalTranscriber.Failure, .unbundled)
        }
    }
}
