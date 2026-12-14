import Foundation
import XCTest
@testable import Telemio

final class SourceIdentityTests: XCTestCase {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testSameNameReplacementAndByteIdenticalCopies() async throws {
        let url = root.appending(path: "same.mov")
        var bytes = Data(repeating: 4, count: 3 << 20)
        try bytes.write(to: url)
        let original = try await SourceIdentity.verify(.local(url))
        let copy = root.appending(path: "renamed.mov")
        try FileManager.default.moveItem(at: url, to: copy)
        let renamed = try await SourceIdentity.verify(.local(copy), expected: original.id)
        XCTAssertEqual(renamed.id, original.id)
        try FileManager.default.copyItem(at: copy, to: url)
        let copied = try await SourceIdentity.verify(.local(url))
        XCTAssertEqual(copied.id, original.id)
        bytes[1 << 20] = 9
        try bytes.write(to: url, options: .atomic)
        XCTAssertNotEqual(try SourceIdentity.Stamp(url), copied.stamp)
        let changed = try await SourceIdentity.verify(.local(url))
        XCTAssertNotEqual(changed.id, original.id)
        do {
            _ = try await SourceIdentity.verify(.local(url), expected: original.id)
            XCTFail("Replacement reopened")
        } catch SourceIdentity.Failure.changed {}
        let task = Task { try await SourceIdentity.verify(.local(url)) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation ignored") }
        catch is CancellationError {}
    }

    func testScopedMeetingCannotCrossServersEvenWithSameMedia() async throws {
        let url = root.appending(path: "meeting.mov")
        try Data([5, 6]).write(to: url)
        let a = MeetingsClient(baseURL: "http://localhost:8797/")
        let b = MeetingsClient(baseURL: "http://127.0.0.1:8798", fetch: { _ in
            XCTFail("Unexpected service access"); return Data()
        })
        let id = try a.scope(id: "m1")
        XCTAssertEqual(id, try MeetingsClient().scope(id: "m1"))
        let first = try await SourceIdentity.verify(.init(title: "Clip", url: url, sourceID: id))
        let second = try await SourceIdentity.verify(.init(title: "Clip", url: url, sourceID: b.scope(id: "m1")))
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertTrue(SourceIdentity.canLink("meetings:m1", to: first.id))
        XCTAssertFalse(SourceIdentity.canLink("meetings:m2", to: first.id))
        do {
            _ = try await b.recording(id: "m1", expectedReview: first.id)
            XCTFail("Accepted a different service")
        } catch SourceIdentity.Failure.service {}
    }

    func testStaleAndAmbiguousAnchorsAndTranscriptVersions() throws {
        let original = TranscriptLine(start: 0, end: 1, speaker: "A", text: "Yes")
        let anchor = SalesAnchor(original)
        XCTAssertEqual(anchor.match(in: []), .unavailable)
        XCTAssertEqual(anchor.match(in: [original, original]), .ambiguous)
        XCTAssertNil(anchor.resolve(in: [original, original]))
        XCTAssertEqual(anchor.match(in: [original]), .found(original))
        for line in [TranscriptLine(start: 0, end: 1, speaker: "B", text: "Yes"),
                     TranscriptLine(start: 0, end: 1, speaker: "A", text: "No"),
                     TranscriptLine(start: 0.2, end: 1, speaker: "A", text: "Yes")] {
            XCTAssertEqual(anchor.match(in: [line]), .stale)
            XCTAssertNotEqual(SourceIdentity.transcript([original]), SourceIdentity.transcript([line]))
            XCTAssertNotEqual(SourceIdentity.transcript([original]), SourceIdentity.transcript([original, line]))
        }
    }

    func testLegacyMigrationKeepsConfirmedAnchorsAndRejectsCollisionOrFailedWrite() throws {
        let old = root.appending(path: "LieToMe")
        let store = ReviewStore(directory: old)
        let line = TranscriptLine(start: 1, end: 2, speaker: "Sensitive", text: "Private phrase")
        let legacy = Review(sourceID: "file:" + SourceIdentity.digest("local-path"), title: "Two",
                            commitment: SalesCommitment(stage: .accepted, action: "Review quote", evidence: [SalesAnchor(line)], verified: true))
        try store.save(legacy)
        let prior = try XCTUnwrap(store.history().first)
        let location = ReviewStore.reviewDirectory(in: root)
        let file = location.appending(path: "reviews.json")
        let data = try Data(contentsOf: file)
        let id = "file:v2:" + SourceIdentity.digest("bytes")
        for error in [CocoaError.Code.fileWriteOutOfSpace, .userCancelled] {
            let failing = ReviewStore(directory: location, write: { _, _ in throw CocoaError(error) })
            XCTAssertThrowsError(try failing.relink(prior, to: id))
            XCTAssertEqual(try Data(contentsOf: file), data)
        }
        try store.save(.init(sourceID: id, title: "Two"))
        XCTAssertThrowsError(try store.relink(prior, to: id))
        XCTAssertEqual(try store.history().count, 2)
        try store.delete(id: id)
        try store.relink(prior, to: id)
        let reopened = try XCTUnwrap(store.history().first)
        XCTAssertEqual(reopened.sourceID, id)
        XCTAssertEqual(reopened.firstSavedAt, prior.firstSavedAt)
        XCTAssertEqual(reopened.commitment, prior.commitment)
        XCTAssertEqual(reopened.commitment?.evidence.first?.resolve(in: [line]), line)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("Private phrase"))
        try store.delete(id: id)
        XCTAssertThrowsError(try store.relink(prior, to: id))
        XCTAssertTrue(try store.history().isEmpty)
    }
}
