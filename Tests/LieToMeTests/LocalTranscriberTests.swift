import XCTest
@testable import LieToMe

final class LocalTranscriberTests: XCTestCase {
    func testLongAudioIsBoundedAndKeepsPresentationTime() throws {
        var chunks = LocalTranscriber.Chunks()
        let samples = [Float](repeating: 0.1, count: 97 * 16_000)
        var blocks: [LocalTranscriber.Chunk] = []
        for offset in stride(from: 0, to: samples.count, by: 4096) {
            let packet = Array(samples[offset..<min(samples.count, offset + 4096)])
            blocks += chunks.append(packet, at: 2.25 + Double(offset) / 16_000)
        }
        blocks.append(try XCTUnwrap(chunks.finish()))
        XCTAssertEqual(blocks.map(\.start), [2.25, 47.25, 92.25])
        XCTAssertEqual(blocks.map(\.duration), [45, 45, 7])
        XCTAssertNil(chunks.finish())
    }

    func testSplitPrefersQuietBoundaryAndKeepsEachSampleOnce() throws {
        var chunks = LocalTranscriber.Chunks()
        var samples = [Float](repeating: 0.5, count: 45 * 16_000)
        samples.replaceSubrange(42 * 16_000 ..< 43 * 16_000, with: repeatElement(0, count: 16_000))
        let first = try XCTUnwrap(chunks.append(samples, at: 0).first)
        let last = try XCTUnwrap(chunks.finish())
        XCTAssertTrue((42...43).contains(first.duration))
        XCTAssertEqual(first.duration, last.start)
        XCTAssertEqual(first.samples + last.samples, samples)
    }

    func testAudioGapsUseNewTimeBase() throws {
        var chunks = LocalTranscriber.Chunks()
        XCTAssertTrue(chunks.append([0.1], at: .nan).isEmpty)
        XCTAssertTrue(chunks.append([0.1, 0.2], at: 4).isEmpty)
        let first = try XCTUnwrap(chunks.append([0.3], at: 12).first)
        XCTAssertEqual(first.start, 4)
        XCTAssertEqual(first.samples, [0.1, 0.2])
        XCTAssertEqual(chunks.finish()?.start, 12)
    }

    func testCaptionsUseMovieTimeAndDoNotAssignSpeakers() {
        let lines = LocalTranscriber.captions([
            .init(start: 0.5, duration: 0.2, text: " Yes "),
            .init(start: 0.75, duration: 0.25, text: "please."),
            .init(start: 1.1, duration: 0.4, text: "Tomorrow"),
            .init(start: 3, duration: 5, text: "morning")
        ], offset: 90, duration: 4)
        XCTAssertEqual(lines, [
            TranscriptLine(start: 90.5, end: 91, speaker: "", text: "Yes please."),
            TranscriptLine(start: 91.1, end: 91.5, speaker: "", text: "Tomorrow"),
            TranscriptLine(start: 93, end: 94, speaker: "", text: "morning")
        ])
    }

    func testMissingTimingsDoNotInventCaptions() {
        XCTAssertTrue(LocalTranscriber.captions([
            .init(start: -1, duration: 1, text: "negative"),
            .init(start: 0, duration: 0, text: "empty"),
            .init(start: .nan, duration: 1, text: "bad clock"),
            .init(start: 3, duration: 0.4, text: "   "),
            .init(start: 4, duration: .infinity, text: "bad end"),
            .init(start: 6, duration: 1, text: "after audio")
        ], offset: 50, duration: 6).isEmpty)
    }

    func testRejectsRemoteSourceBeforeAuthorization() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/recording.mov"))
        do {
            _ = try await LocalTranscriber.transcribe(url)
            XCTFail("A remote source should fail before requesting permission")
        } catch LocalTranscriber.Failure.badSource {}
    }

    func testEarlyCancellationPrecedesAuthorization() async throws {
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await LocalTranscriber.transcribe(URL(fileURLWithPath: "/missing.mov"))
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }.value
    }
}
