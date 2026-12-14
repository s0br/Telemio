import XCTest
@testable import Telemio

final class MeetingsFixtureTests: XCTestCase {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private func service(clock: String, payload: String, file: URL?, wrongLength: Bool = false) -> MeetingsClient {
        MeetingsClient(fetch: { url in
            guard url.host == "127.0.0.1" else { XCTFail("Unexpected address"); throw MeetingsClient.Failure.address }
            switch url.path {
            case "/api/meetings/test":
                return Data("""
                {"title":"Fixture","videos":[{"fileId":"v","name":"call.mov","size":4,
                "playable":true,"isDefault":true,"offset":1,"transcriptId":"cue"}],
                "transcripts":[{"id":"cue","timeBase":"\(clock)","offset":1}],"sync":{"offset":20}}
                """.utf8)
            case "/api/transcripts/cue": return Data(payload.utf8)
            default: XCTFail("Unknown route"); throw MeetingsClient.Failure.invalid
            }
        }, download: { url in
            guard let file else { XCTFail("Unexpected download"); throw MeetingsClient.Failure.invalid }
            XCTAssertEqual(url.path, "/media/v")
            try Data(repeating: 1, count: wrongLength ? 3 : 4).write(to: file)
            return file
        })
    }

    func testMalformedMetadataAndUnapprovedIdentifiers() async throws {
        for body in ["{}", "[", #"{"meetings":[{"id":"../bad","title":"x","date":"","has":{"video":true,"transcript":false}}]}"#] {
            let client = MeetingsClient(fetch: { _ in Data(body.utf8) })
            do { _ = try await client.list(); XCTFail() }
            catch MeetingsClient.Failure.invalid {}
        }
        let client = MeetingsClient(fetch: { _ in XCTFail("Unexpected metadata request"); return Data() })
        for id in ["", "sub/path", "..", "with space", String(repeating: "x", count: 257)] {
            do { _ = try await client.recording(id: id); XCTFail() }
            catch MeetingsClient.Failure.invalid {}
        }
    }

    func testUnknownOrInconsistentTimeBasesStopBeforeDownload() async throws {
        for (clock, result) in [("unknown", "media"), ("clock", "offset"), ("offset", "wall")] {
            let client = service(clock: clock, payload: "{\"timeBase\":\"\(result)\",\"segments\":[]}", file: nil)
            do { _ = try await client.recording(id: "test"); XCTFail() }
            catch MeetingsClient.Failure.timeBase {}
        }
        let file = folder.appending(path: "caption.json")
        try Data(#"{"timeBase":"wall","segments":[{"s":1,"e":2,"t":"text"}]}"#.utf8).write(to: file)
        XCTAssertThrowsError(try TranscriptParser.parse(file))
    }

    func testAdvertisedAndChunkedMetadataBound() async throws {
        func bytes() -> AsyncStream<UInt8> {
            AsyncStream { c in c.yield(1); c.yield(2); c.finish() }
        }
        for expected in [-1, 2] {
            do { _ = try await MeetingsClient.metadata(bytes(), expected: Int64(expected), limit: 1); XCTFail() }
            catch MeetingsClient.Failure.oversizedMetadata {}
        }
        let valid = try await MeetingsClient.metadata(bytes(), expected: -1, limit: 2)
        XCTAssertEqual(valid, Data([1, 2]))
        let client = MeetingsClient(fetch: { _ in Data(repeating: 7, count: MeetingsClient.metadataLimit + 1) })
        do { _ = try await client.list(); XCTFail() }
        catch MeetingsClient.Failure.oversizedMetadata {}
    }

    func testCleanupAfterTruncationAndSuccess() async throws {
        let file = folder.appending(path: "temp")
        let payload = #"{"timeBase":"media","segments":[{"s":1,"e":2,"t":"text"}]}"#
        let bad = service(clock: "media", payload: payload, file: file, wrongLength: true)
        do { _ = try await bad.recording(id: "test"); XCTFail() }
        catch MeetingsClient.Failure.invalid {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let good = service(clock: "media", payload: payload, file: file)
        let movie = try await good.recording(id: "test")
        XCTAssertEqual(movie.transcript.first?.start, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.url.path))
        MeetingsClient.cleanup(movie)
        XCTAssertFalse(FileManager.default.fileExists(atPath: movie.url.path))
    }

    func testCancellationAfterDownloadRemovesTemporaryFile() async throws {
        let temp = folder.appending(path: "aborted")
        let client = MeetingsClient(fetch: { _ in
            Data(#"{"title":"Fixture","videos":[{"fileId":"v","name":"call.mov","size":2,"playable":true,"isDefault":true,"offset":1}],"transcripts":[]}"#.utf8)
        }, download: { _ in
            try Data([1, 2]).write(to: temp)
            withUnsafeCurrentTask { $0?.cancel() }
            return temp
        })
        let task = Task { try await client.recording(id: "test") }
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
    }
}
