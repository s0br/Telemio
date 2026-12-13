import XCTest
@testable import LieToMe

final class FFmpegAudioTests: XCTestCase {
    func testMissingHelperAndInvalidMovieNeverInvokeConsumer() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not a movie".utf8).write(to: url)
        for helper in [nil, FFmpegAudio.installed] {
            do {
                try await FFmpegAudio.decode(url, executable: helper) { _ in XCTFail("Unexpected output") }
                XCTFail("Expected a decode error")
            } catch AudioReader.Failure.unsupported {}
        }
    }

    func testCancelledBeforeOpening() async throws {
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await FFmpegAudio.decode(URL(fileURLWithPath: "/missing.mov")) { _ in XCTFail("Unexpected decode") }
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }.value
    }

    func testLocalAACFallbackPreservesOffsetAndRemovesTemporaryPCM() async throws {
        guard let helper = FFmpegAudio.installed else { throw XCTSkip("Optional FFmpeg unavailable") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let generator = Process()
        generator.executableURL = helper
        generator.arguments = ["-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
            "color=c=black:size=128x72:rate=10:duration=2", "-itsoffset", "0.5", "-f", "lavfi",
            "-i", "sine=frequency=200:sample_rate=48000:duration=1",
            "-map", "0:v", "-map", "1:a", "-c:v", "mpeg4", "-c:a", "aac", url.path]
        try generator.run()
        generator.waitUntilExit()
        XCTAssertEqual(generator.terminationStatus, 0)
        var temporary: URL?
        enum Stop: Error { case afterCheck }
        do {
            try await FFmpegAudio.decode(url) { pcm in
                temporary = pcm
                var start: Double?
                try await AudioReader.read(pcm) { _, time in if start == nil { start = time } }
                // Allow one AAC priming packet (about 21 ms).
                XCTAssertEqual(try XCTUnwrap(start), 0.5, accuracy: 0.03)
                throw Stop.afterCheck
            }
            XCTFail("Consumer error must propagate")
        } catch Stop.afterCheck {}
        let directory = try XCTUnwrap(temporary).deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}
