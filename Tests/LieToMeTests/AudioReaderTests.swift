import AVFoundation
import XCTest
@testable import LieToMe

final class AudioReaderTests: XCTestCase {
    private func tone(frames: Int, rate: Double = 48_000, channels: UInt32 = 2) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData)
        for index in 0..<frames {
            let signal = Float(0.4 * sin(Double(index) * 2 * Double.pi * 200 / rate))
            for channel in 0..<Int(channels) { samples[channel][index] = signal }
        }
        return buffer
    }

    private func writeTone() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        let pcm = try tone(frames: 48_000)
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey:kAudioFormatLinearPCM, AVSampleRateKey:48_000, AVNumberOfChannelsKey:2,
            AVLinearPCMBitDepthKey:16, AVLinearPCMIsFloatKey:false, AVLinearPCMIsBigEndianKey:false,
            AVLinearPCMIsNonInterleaved:false
        ])
        try file.write(from: pcm)
        return url
    }

    func testBoundedMono16kDeliveryOnPresentationTimeline() async throws {
        let url = try writeTone()
        defer { try? FileManager.default.removeItem(at: url) }
        var all: [Float] = []
        try await AudioReader.read(url) { samples, start in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertLessThanOrEqual(samples.count, 4096)
            XCTAssertEqual(start, Double(all.count) / 16_000, accuracy: 0.002)
            all += samples
        }
        XCTAssertEqual(Double(all.count), 16_000, accuracy: 32)
        let rising = zip(all, all.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
        XCTAssertEqual(Double(rising), 200, accuracy: 2)
    }

    func testCancelledReadDoesNotDeliverMoreAudio() async throws {
        let url = try writeTone()
        defer { try? FileManager.default.removeItem(at: url) }
        let task = Task {
            var deliveries = 0
            do {
                try await AudioReader.read(url) { _, _ in
                    deliveries += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
            return deliveries
        }
        let seen = try await task.value
        XCTAssertEqual(seen, 1)
    }

    func testAsyncConsumerPropagatesFailure() async throws {
        enum ConsumerError: Error { case stop }
        let url = try writeTone()
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try await AudioReader.readPCM(url) { _, _ in
                await Task.yield()
                throw ConsumerError.stop
            }
            XCTFail("Expected consumer failure")
        } catch ConsumerError.stop {}
    }

    func testLiveResamplingAndDiscontinuity() throws {
        let converter = LivePCMConverter()
        let stereo = try tone(frames: 480)
        var count = 0
        for i in 0..<50 {
            if let chunk = try converter.convert(stereo, at: Double(i) / 100) {
                XCTAssertEqual(chunk.time, Double(count) / 16_000, accuracy: 0.0001)
                XCTAssertTrue(chunk.samples.allSatisfy(\.isFinite))
                count += chunk.samples.count
            }
        }
        XCTAssertEqual(Double(count), 8000, accuracy: 64)
        let gap = try XCTUnwrap(converter.convert(stereo, at: 3))
        XCTAssertEqual(gap.time, 3, accuracy: 0.0001)
        let mono = try tone(frames: 441, rate: 44_100, channels: 1)
        let switched = try XCTUnwrap(converter.convert(mono, at: 3.01))
        XCTAssertEqual(switched.time, 3.01, accuracy: 0.0001)
        XCTAssertEqual(Double(switched.samples.count), 160, accuracy: 40)
    }

    func testNegativePrerollIsTrimmedAndGapsPreserved() throws {
        XCTAssertNil(AudioReader.trimmed([1], at: -2))
        XCTAssertNil(AudioReader.trimmed([1], at: .nan))
        let trimmed = try XCTUnwrap(AudioReader.trimmed([1, 2, 3], at: -1.0 / 16_000))
        XCTAssertEqual(trimmed.samples, [2, 3])
        XCTAssertEqual(trimmed.time, 0)
        XCTAssertEqual(AudioReader.trimmed([1, 2], at: 3.25)?.time, 3.25)
    }

    func testCaptureClockAdvancesOnAudioWithoutCountingItAsVideo() {
        let clock = CaptureClock()
        XCTAssertNil(clock.elapsed())
        XCTAssertEqual(clock.observe(100, screenAccepted: true), 0)
        XCTAssertEqual(clock.observe(100.5, screenAccepted: false), 0.5)
        XCTAssertEqual(clock.observe(104), 4)
        XCTAssertEqual(clock.observe(103), 3)
        XCTAssertEqual(clock.elapsed(), 4)
        XCTAssertEqual(clock.stats().input, 2)
        XCTAssertEqual(clock.stats().dropped, 1)
    }
}
