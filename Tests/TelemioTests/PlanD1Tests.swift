import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import Telemio

final class PlanD1Tests: XCTestCase {
    private let key: ParticipantStore.Provider = { _ in SymmetricKey(data: Data(repeating: 9, count: 32)) }
    private let source = "file:v2:" + SourceIdentity.digest("media")
    private let preset = SearchPreset(text: "“private budget” + blink", window: 2, pitch: 10,
                                      level: 8, quiet: 0.5, direction: .after, role: .buyer, audio: nil)
    private func folder() throws -> URL {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func sample(_ topic: String = "private label") -> ReactionReview {
        let event = ReactionEvent(id: "personal name", start: 1, end: 2, label: .interested, topic: topic,
                                  evidence: .reviewer, anchor: nil, decision: .accepted)
        return ReactionReview(edits: [event])
    }

    func testOptInMigrationPreservesOriginalAndDeletesAllCurrentDataAfterRestart() throws {
        let support = try folder(), dir = support.appending(path: "LieToMe")
        let desk = ReviewStore(directory: dir, keyProvider: key)
        let searches = SavedSearchStore(directory: dir, keyProvider: key)
        let original = dir.appending(path: "reviews.json"), terms = dir.appending(path: "searches.json")
        let line = TranscriptLine(start: 1, end: 2, speaker: "Private speaker", text: "Private quotation")
        let item = Review(sourceID: source, title: "Private meeting", notes: "/private/sensitive/file.mov",
                          milestones: [.init(time: 2, label: "Stated need", evidence: line.text, level: 1, turn: SalesAnchor(line))])
        try desk.save(item)
        _ = try searches.save(preset)
        let old = try Data(contentsOf: original), oldTerms = try Data(contentsOf: terms)
        XCTAssertEqual(try desk.protectionState(), .plain)
        try desk.protect()
        try searches.protect()
        XCTAssertEqual(try desk.protectionState(), .pendingCleanup)
        XCTAssertEqual(try Data(contentsOf: original), old)
        XCTAssertEqual(try Data(contentsOf: terms), oldTerms)
        XCTAssertThrowsError(try desk.delete(id: source))
        XCTAssertThrowsError(try searches.delete(preset.id))
        XCTAssertEqual(try desk.history().first?.milestones.first?.turn?.resolve(in: [line]), line)
        XCTAssertEqual(try searches.load(), [preset])
        try desk.removeLegacyCopy()
        try searches.removeLegacyCopy()
        XCTAssertEqual(ReviewStore.reviewDirectory(in: support), dir)
        XCTAssertEqual(SavedSearchStore.searchDirectory(in: support), dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: terms.path))
        let fresh = ReviewStore(directory: dir, keyProvider: key)
        let queries = SavedSearchStore(directory: dir, keyProvider: key)
        XCTAssertEqual(try fresh.protectionState(), .encrypted)
        XCTAssertEqual(try queries.protectionState(), .encrypted)
        XCTAssertEqual(try fresh.history().first?.title, item.title)
        XCTAssertEqual(try queries.load().first, preset)
        for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            let raw = try Data(contentsOf: file)
            for forbidden in [item.title, item.notes, line.speaker, line.text, "private budget", source] {
                XCTAssertNil(raw.range(of: Data(forbidden.utf8)))
            }
        }
        XCTAssertFalse(try fresh.delete(id: source))
        XCTAssertTrue(try queries.delete(preset.id).isEmpty)
        XCTAssertTrue(try ReviewStore(directory: dir, keyProvider: key).history().isEmpty)
        XCTAssertTrue(try SavedSearchStore(directory: dir, keyProvider: key).load().isEmpty)
        XCTAssertEqual(try fresh.protectionState(), .encrypted)
        XCTAssertEqual(try queries.protectionState(), .encrypted)
    }

    func testKeyLossDamageAndMissingCiphertextNeverRevertToAnOldCopy() throws {
        let dir = try folder()
        let desk = ReviewStore(directory: dir, keyProvider: key)
        let searches = SavedSearchStore(directory: dir, keyProvider: key)
        try desk.save(Review(sourceID: source, title: "Original"))
        _ = try searches.save(preset)
        try desk.protect()
        try searches.protect()
        let encrypted = dir.appending(path: "reviews.encrypted")
        let original = try Data(contentsOf: encrypted)
        let lost: ParticipantStore.Provider = { create in
            XCTAssertFalse(create)
            throw HistoryFailure.locked
        }
        let locked = ReviewStore(directory: dir, keyProvider: lost)
        XCTAssertThrowsError(try locked.history())
        XCTAssertThrowsError(try locked.save(.init(sourceID: source, title: "New")))
        XCTAssertThrowsError(try locked.removeLegacyCopy())
        XCTAssertThrowsError(try SavedSearchStore(directory: dir, keyProvider: lost).load())
        XCTAssertEqual(try Data(contentsOf: encrypted), original)
        let wrongDomain = try Data(contentsOf: dir.appending(path: "searches.encrypted"))
        try wrongDomain.write(to: encrypted)
        XCTAssertThrowsError(try desk.history())
        XCTAssertThrowsError(try desk.removeLegacyCopy())
        try FileManager.default.removeItem(at: encrypted)
        XCTAssertThrowsError(try desk.save(.init(sourceID: source, title: "Invalid")))
        XCTAssertThrowsError(try desk.history())
        try original.write(to: encrypted)
        XCTAssertEqual(try desk.history().first?.title, "Original")
        let different = Data("unrelated copy".utf8)
        let backup = dir.appending(path: "reviews.json")
        try different.write(to: backup)
        XCTAssertThrowsError(try desk.removeLegacyCopy())
        XCTAssertEqual(try Data(contentsOf: backup), different)
    }

    func testPartialEncryptedMigrationAndFailedCommitKeepTheLastPublishedRecords() throws {
        let dir = try folder()
        let desk = ReviewStore(directory: dir, keyProvider: key)
        let people = ParticipantStore(directory: dir, keyProvider: key)
        let saved = try desk.commit(Review(sourceID: source, title: "Example"), participants: people,
                                    changes: sample(), expected: nil).review
        let oldGeneration = try XCTUnwrap(saved.participantGeneration)
        let old = try Data(contentsOf: dir.appending(path: "reviews.json"))
        let full = ReviewStore(directory: dir, keyProvider: key, write: { bytes, url in
            try bytes.prefix(7).write(to: url)
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertThrowsError(try full.protect())
        XCTAssertEqual(try desk.protectionState(), .plain)
        XCTAssertThrowsError(try full.commit(saved, participants: people, changes: sample("new"),
                                             expected: saved.updatedAt))
        XCTAssertEqual(try Data(contentsOf: dir.appending(path: "reviews.json")), old)
        XCTAssertEqual(try people.read(source: source, generation: oldGeneration), sample())
        let db = try HistoryDatabase(file: people.file, create: false)
        XCTAssertEqual(try db.integer("SELECT count(*) FROM generations"), 1)
    }

    func testRestartReconcilesOnlyAfterACompleteValidIndexAndAuthenticatedPointer() throws {
        let dir = try folder()
        let desk = ReviewStore(directory: dir, keyProvider: key)
        let people = ParticipantStore(directory: dir, keyProvider: key)
        let item = try desk.commit(Review(sourceID: source, title: "Example"), participants: people,
                                   changes: sample(), expected: nil).review
        let current = try XCTUnwrap(item.participantGeneration)
        let old = try people.stage(sample("abandoned"), source: source)
        let pointer = dir.appending(path: "reviews.json")
        let good = try Data(contentsOf: pointer)
        try Data("[".utf8).write(to: pointer)
        XCTAssertThrowsError(try desk.open(participants: people))
        XCTAssertEqual(try people.read(source: source, generation: old), sample("abandoned"))
        try good.write(to: pointer)
        let wrong = ParticipantStore(directory: dir) { _ in SymmetricKey(size: .bits256) }
        XCTAssertTrue(try desk.open(participants: wrong).cleanupPending)
        XCTAssertEqual(try people.read(source: source, generation: old), sample("abandoned"))
        let reopened = try ReviewStore(directory: dir, keyProvider: key).open(participants: people)
        XCTAssertFalse(reopened.cleanupPending)
        XCTAssertEqual(reopened.rows.first?.participantGeneration, current)
        XCTAssertEqual(try people.read(source: source, generation: current), sample())
        XCTAssertThrowsError(try people.read(source: source, generation: old))
    }

    func testDeleteWithFailedCleanupRejectsLateCacheAndStaleSaveBeforeNextOpen() throws {
        let dir = try folder()
        let desk = ReviewStore(directory: dir, keyProvider: key)
        let people = ParticipantStore(directory: dir, keyProvider: key)
        let item = try desk.commit(Review(sourceID: source, title: "Example"), participants: people,
                                   changes: sample(), expected: nil).review
        let generation = try XCTUnwrap(item.participantGeneration)
        let graph = ParticipantHistory()
        let face = FaceSample(id: 1, box: CGRect(x: 0.1, y: 0.3, width: 0.2, height: 0.3),
                              points: [.zero], quality: 0.96, brow: 5, eye: 4, mouth: 2)
        graph.append([AnalysisFrame(time: 1, faces: [face])])
        let offline = dir.appending(path: "offline")
        try FileManager.default.moveItem(at: people.file, to: offline)
        try FileManager.default.createDirectory(at: people.file, withIntermediateDirectories: false)
        XCTAssertTrue(try desk.delete(id: source))
        try FileManager.default.removeItem(at: people.file)
        try FileManager.default.moveItem(at: offline, to: people.file)
        XCTAssertEqual(try people.read(source: source, generation: generation), sample())
        XCTAssertThrowsError(try people.cache(history: graph, source: source, generation: generation, archive: desk))
        XCTAssertThrowsError(try desk.commit(item, participants: people, changes: sample("late"), expected: item.updatedAt))
        let fresh = try ReviewStore(directory: dir, keyProvider: key).open(participants: people)
        XCTAssertTrue(fresh.rows.isEmpty)
        XCTAssertFalse(fresh.cleanupPending)
        XCTAssertThrowsError(try people.read(source: source, generation: generation))
        let db = try HistoryDatabase(file: people.file, create: false)
        XCTAssertEqual(try db.integer("SELECT count(*) FROM generations"), 0)
        XCTAssertEqual(try db.integer("SELECT count(*) FROM charts"), 0)
    }

    func testSimultaneousEditorsCannotReplaceTheWinningGeneration() async throws {
        let dir = try folder()
        let desk = ReviewStore(directory: dir, keyProvider: key)
        let people = ParticipantStore(directory: dir, keyProvider: key)
        let item = try desk.commit(Review(sourceID: source, title: "Example"), participants: people,
                                   changes: sample(), expected: nil).review
        let a = sample("first"), b = sample("second")
        let jobs = [a,b].map { draft in
            Task.detached {
                try? desk.commit(item, participants: people, changes: draft, expected: item.updatedAt).review
            }
        }
        var winners = [Review]()
        for job in jobs { if let result = await job.value { winners.append(result) } }
        XCTAssertEqual(winners.count, 1)
        let pointer = try XCTUnwrap(winners.first?.participantGeneration)
        XCTAssertEqual(try desk.history().first?.participantGeneration, pointer)
        let saved = try people.read(source: source, generation: pointer)
        XCTAssertTrue(saved == a || saved == b)
        XCTAssertEqual(try HistoryDatabase(file: people.file, create: false).integer("SELECT count(*) FROM generations"), 1)
    }

    func testInterruptedConversionRejectsChangedInputAndNeverClobbersLateDestination() throws {
        let dir = try folder()
        let input = dir.appending(path: "meeting.webm"), output = dir.appending(path: "meeting.mp4")
        let workspace = try PrivateWorkspace(.conversion, in: dir)
        let partial = workspace.file
        let initial = Data([1,2,3,4])
        try initial.write(to: input)
        let stamp = try SourceIdentity.Stamp(input)
        try Data().write(to: partial)
        XCTAssertThrowsError(try WebMImport.publish(partial, from: input, stamp: stamp, to: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        try initial.write(to: partial)
        try Data([5,6,7,8]).write(to: input, options: .atomic)
        XCTAssertThrowsError(try WebMImport.publish(partial, from: input, stamp: stamp, to: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let other = Data([8,9,10])
        try other.write(to: output)
        XCTAssertThrowsError(try WebMImport.publish(partial, from: input, stamp: SourceIdentity.Stamp(input), to: output))
        workspace.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.directory.path))
        XCTAssertEqual(try Data(contentsOf: output), other)
    }

    func testForcedDecoderShutdownLeavesNoRegisteredTemporaryMedia() async throws {
        let dir = try folder()
        let workspace = try PrivateWorkspace(.conversion, in: dir)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.currentDirectoryURL = workspace.directory
        process.arguments = ["-c", "trap '' TERM; printf partial > movie.mp4; exec /bin/sleep 8"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { ConversionProcess.stop(process); workspace.finish() }
        do {
            try await ConversionProcess.wait(process, output: workspace.file, stall: .milliseconds(300))
            XCTFail("Expected the stalled child to stop")
        } catch ConversionProcess.Failure.stalled {}
        XCTAssertFalse(process.isRunning)
        workspace.finish()
        PrivateWorkspace.sweep(in: dir)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    func testMalformedMeetingScopeAndPrivateCaptionCannotEnterReports() throws {
        let digest = SourceIdentity.digest("media")
        for remote in ["../call", "a/b", "A:123", ""] {
            XCTAssertNil(SourceIdentity.remoteID("meetings:v2:\(digest):\(remote):\(digest)"))
        }
        let invalid = String(repeating: "z", count: 64)
        XCTAssertNil(SourceIdentity.remoteID("meetings:v2:\(invalid):valid:\(digest)"))
        XCTAssertNil(SourceIdentity.remoteID("meetings:v2:\(digest):valid:\(invalid)"))
        XCTAssertFalse(SourceIdentity.canLink("file:" + digest, to: "file:v2:" + invalid))
        let line = TranscriptLine(start: 0.2, end: 1, speaker: "PRIVATE_NAME", text: "PRIVATE_QUOTE /Users/" + "private/movie.mov")
        let index = CorrelationEngine(lines: [line], events: [], voice: [], milestones: [])
        let query = CorrelationQuery("“PRIVATE_QUOTE”")
        let report = CorrelationReport(index.search(query), query: query)
        XCTAssertFalse(report.matches.isEmpty)
        for data in [try report.json(), report.csv()] {
            for excluded in [line.speaker, "PRIVATE_QUOTE", "/Users/", "movie.mov"] {
                XCTAssertNil(data.range(of: Data(excluded.utf8)))
            }
        }
    }
    func testSwappedAuthenticatedPayloadNeverReassignsEvidenceOrRemovesPriorGeneration() throws {
        let dir = try folder()
        let desk = ReviewStore(directory: dir, keyProvider: key)
        let people = ParticipantStore(directory: dir, keyProvider: key)
        let item = try desk.commit(Review(sourceID: source, title: "Example"), participants: people,
                                   changes: sample(), expected: nil).review
        let current = try XCTUnwrap(item.participantGeneration)
        let remaining = try people.stage(sample("unrelated"), source: source)
        do {
            let db = try HistoryDatabase(file: people.file, create: false)
            try db.execute("UPDATE generations SET payload=(SELECT payload FROM generations WHERE generation=?) WHERE generation=?",
                           [.text(remaining),.text(current)])
        }
        XCTAssertThrowsError(try people.read(source: source, generation: current))
        XCTAssertTrue(try desk.open(participants: people).cleanupPending)
        XCTAssertEqual(try people.read(source: source, generation: remaining), sample("unrelated"))
        XCTAssertEqual(try desk.history().first?.participantGeneration, current)
    }
}
