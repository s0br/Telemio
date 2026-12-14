import Foundation
import XCTest
@testable import Telemio

final class ArchiveTests: XCTestCase {
    private let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testSidecars() throws {
        let srt = directory.appending(path: "clip.SRT")
        try "1\r\n00:00:05,250 --> 00:00:08,000\r\nAda: Hello\r\nagain\r\n".write(to: srt, atomically: true, encoding: .utf8)
        XCTAssertEqual(try TranscriptParser.parse(srt), [TranscriptLine(start: 5.25, end: 8, speaker: "Ada", text: "Hello again")])
        let vtt = directory.appending(path: "clip.vtt")
        let text = """
        WEBVTT

        NOTE ignore this
        00:00.100 --> 00:01.000
        Ignore

        cue
        00:02.125 --> 00:03.500 align:start
        <v Bea><i>Yes</i></v>

        00:05.500 --> 00:03.500
        Reversed
        """
        try text.write(to: vtt, atomically: true, encoding: .utf8)
        XCTAssertEqual(try TranscriptParser.parse(vtt), [TranscriptLine(start: 2.125, end: 3.5, speaker: "Bea", text: "Yes")])
        let json = directory.appending(path: "clip.json")
        try #"{"segments":[{"s":1,"e":2,"t":"Hi","sp":"A"},{"s":3,"e":5,"t":"No","q":"silence"}]}"#
            .write(to: json, atomically: true, encoding: .utf8)
        XCTAssertEqual(try TranscriptParser.parse(json), [TranscriptLine(start: 1, end: 2, speaker: "A", text: "Hi")])
        try "{}".write(to: json, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try TranscriptParser.parse(json))
    }

    func testReviewUpsertRedactionAndDeletion() throws {
        let store = ReviewStore(directory: directory)
        XCTAssertTrue(try store.history().isEmpty)
        var review = Review(sourceID: "a", title: "Clip", goal: "Connect", outcome: "Done", notes: "Check in",
                            lastPlayed: 12, milestones: [.init(time: 6, label: "Next steps", evidence: "private phrase", level: 1)],
                            agreed: true)
        try store.save(review)
        try store.save(Review(sourceID: "b", title: "Other"))
        review.lastPlayed = 15
        try store.save(review)
        let history = try ReviewStore(directory: directory).history()
        XCTAssertEqual(history.map(\.id), ["a", "b"])
        XCTAssertEqual(history.first?.lastPlayed, 15)
        XCTAssertEqual(history.first?.agreed, true)
        XCTAssertEqual(history.first?.milestones.first?.evidence, "")
        let file = directory.appending(path: "reviews.json")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("private phrase"))
        try store.delete(id: "a")
        XCTAssertEqual(try store.history().map(\.id), ["b"])
        try Data("invalid".utf8).write(to: file)
        XCTAssertThrowsError(try store.save(review))
        XCTAssertEqual(try Data(contentsOf: file), Data("invalid".utf8))
    }

    func testLocalOnly() async {
        for address in ["https://example.org", "http://127.0.0.1@example.org", "http://localhost:8797/path"] {
            let client = MeetingsClient(baseURL: address, fetch: { _ in XCTFail("Unexpected request"); return Data() })
            do {
                _ = try await client.list()
                XCTFail("Accepted invalid address")
            } catch MeetingsClient.Failure.address {} catch { XCTFail(error.localizedDescription) }
        }
    }

    func testClockNeedsConfirmedSync() async throws {
        let file = directory.appending(path: "clock.mov")
        for synced in [false, true] {
            let client = MeetingsClient(fetch: { url in
                if url.path == "/api/transcripts/t" {
                    XCTAssertTrue(synced)
                    return Data(#"{"segments":[{"s":3601,"e":3604,"t":"Hi","sp":"Lee"}]}"#.utf8)
                }
                let sync = synced ? #"{"offset":3600}"# : "null"
                return Data("""
                {"title":"Clock","videos":[{"fileId":"f","name":"clip.mov","size":1,"playable":true,
                 "isDefault":true,"offset":0,"transcriptId":"t"}],"sync":\(sync),"syncSuggestion":{"offset":42},
                 "transcripts":[{"id":"t","timeBase":"clock","offset":0}]}
                """.utf8)
            }, download: { _ in
                try Data([1]).write(to: file)
                return file
            })
            let recording = try await client.recording(id: "clock")
            defer { MeetingsClient.cleanup(recording) }
            XCTAssertEqual(recording.transcript, synced ? [.init(start: 1, end: 4, speaker: "Lee", text: "Hi")] : [])
        }
    }

    func testOversizedVideoSkipsDownload() async {
        let client = MeetingsClient(fetch: { _ in
            Data("""
            {"title":"Big","videos":[{"fileId":"f","name":"clip.mov","size":8589934593,"playable":true,
             "isDefault":true,"offset":0}],"transcripts":[]}
            """.utf8)
        }, download: { _ in XCTFail("Unexpected download"); throw MeetingsClient.Failure.invalid })
        do {
            _ = try await client.recording(id: "large")
            XCTFail("Accepted oversized file")
        } catch MeetingsClient.Failure.tooLarge {} catch { XCTFail(error.localizedDescription) }
    }

    func testRoutesTimingAndCleanup() async throws {
        let file = directory.appending(path: "source.mp4")
        let client = MeetingsClient(baseURL: "http://localhost:8999/", fetch: { url in
            XCTAssertEqual(url.host, "127.0.0.1")
            XCTAssertEqual(url.port, 8999)
            switch url.path {
            case "/api/library":
                return Data(#"{"meetings":[{"id":"a","title":"A","date":"2026-01-01","has":{"video":false,"transcript":true}},{"id":"b","title":"B","date":"2026-02-01","duration":65.5,"has":{"video":true,"transcript":true}}]}"#.utf8)
            case "/api/meetings/b":
                return Data(#"{"title":"B","videos":[{"fileId":"_f","name":"m.mp4","size":3,"playable":true,"isDefault":true,"offset":12}],"primaryTranscript":"t","transcripts":[{"id":"t","timeBase":"offset","offset":2}]}"#.utf8)
            case "/api/transcripts/t":
                return Data(#"{"segments":[{"s":0,"e":5,"t":"Before"},{"s":9,"e":11,"t":"Hello","sp":"Lee"},{"s":13,"e":14.5,"t":"Hi","sp":"A"}]}"#.utf8)
            default: throw MeetingsClient.Failure.invalid
            }
        }, download: { url in
            XCTAssertEqual(url.path, "/media/_f")
            try Data("abc".utf8).write(to: file)
            return file
        })
        let list = try await client.list()
        XCTAssertEqual(list.map(\.id), ["b"])
        XCTAssertEqual(list.first?.duration, 65.5)
        let recording = try await client.recording(id: "b")
        XCTAssertEqual(recording.sourceID, "meetings:v2:" + SourceIdentity.digest("http://127.0.0.1:8999") + ":b")
        XCTAssertEqual(recording.transcript, [.init(start: 0, end: 1, speaker: "Lee", text: "Hello"),
                                              .init(start: 3, end: 4.5, speaker: "A", text: "Hi")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.url.path))
        MeetingsClient.cleanup(recording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.url.path))
    }
}
