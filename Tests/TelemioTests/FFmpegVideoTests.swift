import AVFoundation
import XCTest
@testable import Telemio

final class FFmpegVideoTests: XCTestCase {
    func testHeaderRequiresTimingDimensionsAndCompleteFrames() throws {
        var parser = FFmpegVideo.Header()
        let packet = "0, 0, 3003, 1001, 16, 0x00000000"
        XCTAssertThrowsError(try parser.parse(packet))
        XCTAssertThrowsError(try parser.parse("#tb 0: 1/0"))
        XCTAssertThrowsError(try parser.parse("#dimensions 0: 9999999x9999999"))
        XCTAssertNil(try parser.parse("#tb 0: 1/30000"))
        XCTAssertNil(try parser.parse("#dimensions 0: 2x2"))
        XCTAssertThrowsError(try parser.parse("0, 0, 3003, 1001, 8, 0"))
        XCTAssertEqual(try XCTUnwrap(parser.parse(packet)), 0.1001, accuracy: 1e-9)
    }

    func testInvalidInputsNeverProduceFrames() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not a movie".utf8).write(to: url)
        for helper in [nil, FFmpegAudio.installed] {
            XCTAssertThrowsError(try FFmpegVideo.decode(url, executable: helper) { _, _ in
                XCTFail("Malformed movies must fail")
            })
        }
        let remote = try XCTUnwrap(URL(string: "https://example.org/video.mp4"))
        XCTAssertThrowsError(try FFmpegVideo.decode(remote) { _, _ in XCTFail("Expected a local file") })
    }

    func testVariableRateVideoWithBFramesAndLateStart() async throws {
        guard let ffmpeg = FFmpegAudio.installed else { throw XCTSkip("Optional FFmpeg unavailable") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let encoder = Process()
        encoder.executableURL = ffmpeg
        encoder.arguments = [
            "-nostdin", "-loglevel", "error", "-itsoffset", "0.5", "-f", "lavfi", "-i",
            "color=c=red:size=130x82:rate=10:duration=1", "-f", "lavfi", "-i",
            "sine=frequency=200:sample_rate=16000:duration=2",
            "-vf", #"select=eq(n\,0)+eq(n\,1)+eq(n\,4)+eq(n\,8)"#,
            "-map", "0:v", "-map", "1:a", "-c:v", "mpeg4", "-bf", "2", "-fps_mode", "passthrough",
            "-c:a", "aac", url.path
        ]
        try encoder.run()
        encoder.waitUntilExit()
        XCTAssertEqual(encoder.terminationStatus, 0)
        var times: [Int] = []
        try FFmpegVideo.decode(url) { frame, time in
            XCTAssertEqual(CVPixelBufferGetWidth(frame), 130)
            XCTAssertEqual(CVPixelBufferGetHeight(frame), 82)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame), kCVPixelFormatType_32BGRA)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(frame, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let stride = CVPixelBufferGetBytesPerRow(frame)
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame))
            // Inspect the last pixel of the last row so stride errors are visible.
            let bgra = pixels.advanced(by: 81 * stride + 129 * 4).assumingMemoryBound(to: UInt8.self)
            XCTAssertLessThan(bgra[0], 10)
            XCTAssertGreaterThan(bgra[2], 240)
            times.append(Int((time * 1000).rounded()))
        }
        XCTAssertEqual(times, [500, 600, 900, 1300])
        var actual: [Int] = []
        try await Analyzer.scan(url) { batch in
            actual += batch.frames.map { Int(($0.time * 1000).rounded()) }
            XCTAssertEqual(batch.maxFaces, 0)
            XCTAssertTrue(batch.events.isEmpty)
        }
        XCTAssertEqual(actual, times)

        enum Stop: Error { case early }
        var count = 0
        do {
            try await VideoReader.read(url) { _, _, _, _ in
                count += 1
                throw Stop.early
            }
            XCTFail("Expected consumer error")
        } catch Stop.early {}
        XCTAssertEqual(count, 1)
    }
}

extension FFmpegVideoTests {
    func testPacketAndPlayerAgreeAtExactSeekBoundary() throws {
        var parser = FFmpegVideo.Header()
        _ = try parser.parse("#tb 0: 1/12800")
        _ = try parser.parse("#dimensions 0: 2x2")
        XCTAssertEqual(try parser.parse("0,0,17920,512,16,0"), 1.4)
        XCTAssertEqual(try parser.parse("0,0,17921,512,16,0"), 17921.0 / 12800)
    }
}
