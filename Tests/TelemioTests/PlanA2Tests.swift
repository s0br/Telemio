import XCTest
import SQLite3
import CryptoKit
@testable import Telemio

final class PlanA2Tests: XCTestCase {
    private func root() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func testStore(directory: URL) -> ParticipantStore {
        ParticipantStore(directory: directory) { _ in SymmetricKey(data: Data(repeating: 71, count: 32)) }
    }

    private let source = "file:v2:private-source-name"
    private func review(_ topic: String = "private subject") -> ReactionReview {
        let line = TranscriptLine(start: 2, end: 3, speaker: "Private speaker", text: "This quotation stays private")
        let anchor = SalesAnchor(line)
        let event = ReactionEvent(id: "private-id", start: 2, end: 3, label: .interested, topic: topic,
                                  evidence: .expressed, anchor: anchor, decision: .accepted)
        return ReactionReview(edits: [event], links: [
            TurnLink(anchor: anchor, track: 2, sampleTime: 2.5, box: CGRect(x: 0.5,y: 0,width: 0.25,height: 0.25))
        ])
    }

    func testEncryptedRestartAndInterruptedJSONCommit() throws {
        let dir = try root()
        let store = testStore(directory: dir)
        var input = review()
        var suggested = input.edits[0]
        suggested.decision = .suggested
        suggested.topic = "automatic"
        input.edits.append(suggested)
        let old = try store.stage(input, source: source)
        let staged = try store.stage(review("changed"), source: source)
        for _ in 0..<2 {
            let reopened = testStore(directory: dir)
            XCTAssertEqual(try reopened.read(source: source, generation: old), review())
        }
        // A crash between stage and JSON commit leaves the old pointer intact.
        XCTAssertThrowsError(try store.reconcile(keeping: [source: "corrupt"]))
        XCTAssertEqual(try store.read(source: source, generation: staged), review("changed"))
        try store.reconcile(keeping: [source: old])
        XCTAssertThrowsError(try store.read(source: source, generation: staged))
        XCTAssertThrowsError(try store.read(source: "other", generation: old))
        XCTAssertEqual(try store.read(source: source, generation: old), review())
        for url in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: url)
            for value in [source, "private subject", "Private speaker", "This quotation stays private", "private-id", "changed"] {
                XCTAssertNil(bytes.range(of: Data(value.utf8)))
            }
        }
    }

    func testFaultsDoNotOverwriteExistingRecordsOrLegacyArchive() throws {
        let dir = try root()
        let pointer = dir.appending(path: "reviews.json")
        let original = Data("[{}]".utf8)
        try original.write(to: pointer)
        let store = testStore(directory: dir)
        let generation = try store.stage(review(), source: source)
        let locked = ParticipantStore(directory: dir) { create in
            XCTAssertFalse(create)
            throw HistoryFailure.locked
        }
        XCTAssertThrowsError(try locked.stage(review(), source: source))
        XCTAssertThrowsError(try locked.read(source: source, generation: generation))
        let wrongKey = ParticipantStore(directory: dir) { _ in SymmetricKey(size: .bits256) }
        XCTAssertThrowsError(try wrongKey.stage(review(), source: source))
        XCTAssertThrowsError(try wrongKey.read(source: source, generation: generation))
        do {
            let db = try HistoryDatabase(file: store.file, create: false)
            XCTAssertThrowsError(try db.transaction { () throws -> Void in
                try db.execute("DELETE FROM generations")
                throw HistoryFailure.database(SQLITE_FULL)
            })
            let pages = try db.integer("PRAGMA page_count")
            try db.execute("PRAGMA max_page_count=\(pages)")
            XCTAssertThrowsError(try db.transaction {
                try db.execute("INSERT INTO generations VALUES('other','copy',zeroblob(200000))")
            })
        }
        XCTAssertEqual(try store.read(source: source, generation: generation), review())
        XCTAssertEqual(try Data(contentsOf: pointer), original)
    }

    private func frame(_ time: Double, _ value: Double?, epoch: UInt64 = 1) -> AnalysisFrame {
        let face = FaceSample(id: 2, box: CGRect(x: 0.5,y: 0,width: 0.25,height: 0.25),
                              points: [.zero], quality: 0.9, brow: value, eye: 1, mouth: 1)
        return AnalysisFrame(time: time, faces: value == nil ? [] : [face], sourceEpoch: epoch)
    }

    func testGraphRangesGapsAndCacheDeletion() throws {
        let store = testStore(directory: try root())
        let generation = try store.stage(review(), source: source)
        let history = ParticipantHistory()
        history.append([frame(0,1),frame(0.01,25),frame(0.02,-12),frame(0.03,3),
                        frame(0.04,nil),frame(0.05,10),frame(100,19),frame(100.1,7,epoch: 2)])
        try store.cache(history: history, source: source, generation: generation)
        for cols in [1,8,400] {
            let window = try store.window(source: source,generation: generation,track: 2,at: 12,seconds: 12,columns: cols)
            XCTAssertEqual(window.segments(for: .brow).map { $0.map(\.y) }, [[1,25,-12,3],[10]])
        }
        let earlier = try store.window(source: source,generation: generation,track: 2,at: 101,seconds: 2,columns: 10,anchor: 100)
        XCTAssertEqual(earlier.segments(for:.brow).first?.first?.y,19)
        let after = try store.window(source: source,generation: generation,track: 2,at: 101,seconds: 2,columns: 10)
        XCTAssertEqual(after.segments(for:.brow).first?.first?.y,7)
        do {
            let db = try HistoryDatabase(file: store.file,create:false)
            var plan = ""
            try db.execute("EXPLAIN QUERY PLAN " + ParticipantStore.rangeSQL) { row in
                plan += try HistoryDatabase.text(row,3)
            }
            XCTAssertTrue(plan.contains("SEARCH"),plan)
            XCTAssertTrue(plan.contains("PRIMARY KEY"),plan)
            XCTAssertLessThan(try db.integer("SELECT sum(length(payload)) FROM charts"),ParticipantStore.cacheLimit)
        }
        try store.removeCache(source: source)
        XCTAssertEqual(try store.read(source: source,generation: generation),review())
        try store.cache(history: history,source: source,generation: generation)
        try store.prune(source: source,keeping: nil)
        XCTAssertThrowsError(try store.read(source: source,generation: generation))
        XCTAssertThrowsError(try store.cache(history: history,source: source,generation: generation))
        do {
            let db = try HistoryDatabase(file: store.file,create:false)
            XCTAssertEqual(try db.integer("SELECT count(*) FROM charts"),0)
        }
        for suffix in ["-journal","-shm","-wal"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath:store.file.path + suffix))
        }
    }

    func testLiveNeverPersistsAndUnsafeDestinationIsRejected() throws {
        let dir = try root()
        let history = ParticipantHistory(live: true)
        history.append([frame(2, 18)])
        XCTAssertTrue(history.archiveChunks().isEmpty)
        let store = testStore(directory: dir)
        XCTAssertThrowsError(try store.stage(review(),source:"live:example"))
        XCTAssertFalse(FileManager.default.fileExists(atPath:store.file.path))
        let file = dir.appending(path: "existing")
        try Data("original".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: store.file, withDestinationURL: file)
        XCTAssertThrowsError(try store.stage(review(),source:source))
        XCTAssertEqual(try Data(contentsOf: file),Data("original".utf8))
    }

    func testSameBytesAtNewPathStillResolveGeneration() async throws {
        let dir = try root()
        let first = dir.appending(path: "before.mov"), second = dir.appending(path: "after.mov")
        try Data("media".utf8).write(to: first)
        let firstID = try await SourceIdentity.verify(Recording(title:"old", url:first)).id
        let store = testStore(directory:dir)
        let pointer = try store.stage(review(), source:firstID)
        try FileManager.default.moveItem(at: first,to:second)
        let secondID = try await SourceIdentity.verify(Recording(title:"new", url:second)).id
        XCTAssertEqual(try store.read(source:secondID,generation:pointer),review())
    }
}
