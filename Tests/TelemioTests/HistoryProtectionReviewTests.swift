import CryptoKit
import SwiftUI
import XCTest
@testable import Telemio

/// The tests supply a fresh folder and an in-memory key. No credentials,
/// user recordings or actual application support files are used as fixtures.
final class HistoryProtectionReviewTests: XCTestCase {
    private let provider: ParticipantStore.Provider = { _ in SymmetricKey(data: Data(repeating: 27, count: 32)) }

    private func directory() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func annotation(_ text: String) -> ReactionReview {
        ReactionReview(edits: [ReactionEvent(id: UUID().uuidString, start: 0, end: 1,
                                             label: .curious, topic: text, evidence: .reviewer,
                                             anchor: nil, decision: .accepted)])
    }

    func testReviewScopeUsesItsOwnSearchArchiveAndNeverEnablesDisabledSessions() throws {
        let root = try directory()
        let desk = ReviewStore(directory: root, keyProvider: provider)
        let store = try XCTUnwrap(desk.searches)
        let item = SearchPreset(text: "blink", window: 1, pitch: 12, level: 5, quiet: 0.4,
                                direction: .before, role: nil, audio: nil)
        XCTAssertEqual(try store.save(item), [item])
        XCTAssertEqual(try SavedSearchStore(directory: root).load(), [item])
        XCTAssertTrue(try desk.history().isEmpty)
        XCTAssertEqual(try desk.protectionState(), .plain)
        XCTAssertTrue(try store.delete(item.id).isEmpty)
        XCTAssertNil(ReviewStore.disabled.searches)
        XCTAssertThrowsError(try ReviewStore.disabled.protectionState())
        XCTAssertThrowsError(try ReviewStore.disabled.protect())
        XCTAssertThrowsError(try ReviewStore.disabled.removeLegacyCopy())
        XCTAssertThrowsError(try ReviewStore.disabled.commit(.init(sourceID: "fixture", title: "Disabled"),
                                                            participants: nil, changes: nil, expected: nil))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testAuthorizedChartWritesOnlyForTheCurrentGenerationAndAudioTrack() throws {
        let folder = try directory()
        let desk = ReviewStore(directory: folder, keyProvider: provider)
        let people = ParticipantStore(directory: folder, keyProvider: provider)
        let id = "file:v2:" + SourceIdentity.digest("demo")
        let draft = Review(sourceID: id, title: "Example", audioTrackIndex: 1)
        try desk.protect()
        let saved = try desk.commit(draft, participants: people, changes: annotation("first"), expected: nil).review
        let first = try XCTUnwrap(saved.participantGeneration)
        let graph = ParticipantHistory()
        defer { graph.close() }
        let face = FaceSample(id: 7, box: CGRect(x: 0.1, y: 0.2, width: 0.1, height: 0.2),
                              points: [CGPoint(x: 0.15, y: 0.25)], quality: 0.9, brow: 13, eye: 1, mouth: 1)
        graph.append([AnalysisFrame(time: 0.5, faces: [face])])
        try people.cache(history: graph, source: id, generation: first, archive: desk)
        let result = try people.window(source: id, generation: first, track: 7, at: 1, seconds: 1, columns: 30)
        XCTAssertEqual(result.segments(for: .brow).first?.first?.y, 13)

        var wrong = saved
        wrong.audioTrackIndex = 0
        XCTAssertThrowsError(try desk.commit(wrong, participants: people, changes: annotation("wrong"), expected: saved.updatedAt)) {
            guard case SourceIdentity.Failure.changed = $0 else { return XCTFail("Expected a track mismatch") }
        }
        XCTAssertEqual(try desk.history().first?.participantGeneration, first)
        XCTAssertEqual(try people.read(source: id, generation: first).edits.first?.topic, "first")
        let updated = try desk.commit(saved, participants: people, changes: annotation("next"), expected: saved.updatedAt).review
        XCTAssertNotEqual(updated.participantGeneration, first)
        XCTAssertThrowsError(try people.cache(history: graph, source: id, generation: first, archive: desk))
        XCTAssertThrowsError(try people.read(source: id, generation: first))
        let cleared = try desk.commit(updated, participants: people, changes: ReactionReview(), expected: updated.updatedAt)
        XCTAssertFalse(cleared.cleanupPending)
        XCTAssertNil(cleared.review.participantGeneration)
        XCTAssertEqual(try desk.protectionState(), .encrypted)
    }

    func testForeignParticipantDirectoryAndLiveChangesCannotPublish() throws {
        let folder = try directory(), other = try directory()
        let desk = ReviewStore(directory: folder, keyProvider: provider)
        let foreign = ParticipantStore(directory: other, keyProvider: provider)
        let local = ParticipantStore(directory: folder, keyProvider: provider)
        let row = Review(sourceID: "recorded", title: "Example")
        let live = Review(sourceID: "live:" + UUID().uuidString, title: "Live")
        let change = annotation("private")
        XCTAssertThrowsError(try desk.commit(row, participants: foreign, changes: change, expected: nil))
        XCTAssertThrowsError(try desk.commit(row, participants: nil, changes: change, expected: nil))
        XCTAssertThrowsError(try desk.commit(live, participants: local, changes: change, expected: nil))
        XCTAssertTrue(try desk.history().isEmpty)
        try desk.save(row)
        XCTAssertThrowsError(try desk.open(participants: foreign))
        XCTAssertFalse(FileManager.default.fileExists(atPath: foreign.file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.file.path))
        XCTAssertThrowsError(try desk.authorizeCache(source: row.id, generation: UUID().uuidString,
                                                     file: foreign.file) { XCTFail("Unauthorized publication") })
        XCTAssertEqual(try desk.open(participants: nil).rows.first?.id, row.id)
    }

    func testInvalidSnapshotAndOversizedPayloadCannotBeginMigrationOrReplaceCiphertext() throws {
        let root = try directory()
        let archive = ProtectedArchive(.searches, in: root, keyProvider: provider)
        let old = Data("[]".utf8)
        try archive.write(old)
        XCTAssertThrowsError(try archive.protect(validated: old, prior: Data("stale".utf8)))
        XCTAssertEqual(try archive.state(), .plain)
        XCTAssertEqual(try archive.read(), old)
        let oversized = Data(repeating: 0, count: archive.kind.limit + 1)
        XCTAssertThrowsError(try archive.protect(validated: oversized, prior: old))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.sealed.path))
        try archive.protect(validated: old, prior: old)
        let cipher = try Data(contentsOf: archive.sealed)
        XCTAssertThrowsError(try archive.protect(validated: old, prior: old))
        XCTAssertThrowsError(try archive.write(oversized))
        XCTAssertEqual(try Data(contentsOf: archive.sealed), cipher)
        XCTAssertEqual(try Data(contentsOf: archive.original), old)
        try FileManager.default.removeItem(at: root.appending(path: "searches.protection"))
        XCTAssertEqual(try archive.state(), .pendingCleanup)
        try archive.removeOriginal()
        try archive.removeOriginal()
        XCTAssertEqual(try archive.state(), .encrypted)
        XCTAssertEqual(try archive.read(), old)
    }

    func testFormatAndKeyBoundaryBeforeAnyFileWrite() throws {
        let raw = Data("review data".utf8)
        let key = try provider(false)
        let invalid = SymmetricKey(data: Data(repeating: 12, count: 16))
        XCTAssertThrowsError(try HistoryProtection.seal(raw, with: invalid, context: "reviews"))
        let bytes = try HistoryProtection.seal(raw, with: key, context: "reviews")
        XCTAssertThrowsError(try HistoryProtection.open(bytes, with: invalid, context: "reviews"))
        XCTAssertThrowsError(try HistoryProtection.open(bytes, with: key, context: "searches"))
        XCTAssertThrowsError(try HistoryProtection.open(Data(bytes.dropLast()), with: key, context: "reviews"))
        XCTAssertEqual(try HistoryProtection.open(bytes, with: key, context: "reviews"), raw)
        XCTAssertEqual(ProtectedArchive.Kind.allCases.map(\.title), ["Reviews", "Saved searches"])
        XCTAssertNotEqual(ProtectedArchive.Kind.searches.service, ProtectedArchive.Kind.reviews.service)
    }

    @MainActor
    func testPrivacyControlsCanRenderWithoutMigratingOrReadingKeys() throws {
        let dir = try directory()
        let desk = ReviewStore(directory: dir, keyProvider: { _ in
            XCTFail("Viewing privacy settings must not request a key")
            throw HistoryFailure.locked
        })
        for store in [desk, ReviewStore.disabled] {
            let view = ArchivePrivacyControls(store: store, updated: { XCTFail("Rendering applied an action") })
                .frame(width: 480, height: 180, alignment: .topLeading)
                .background(HUDStyle.panel).transaction { $0.disablesAnimations = true }
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 480)
            XCTAssertEqual(image.height, 180)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }
}
