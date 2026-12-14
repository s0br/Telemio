import Foundation
import CryptoKit
import SQLite3

/// The JSON review points to exactly one immutable generation. Stage first,
/// atomically replace the JSON, then prune. On startup, reconcile only after
/// successfully decoding the entire authoritative archive, under its write lock.
struct ParticipantStore: HistoryContract {
    typealias Provider = @Sendable (_ allowCreation: Bool) throws -> SymmetricKey
    private static let lock = NSLock()
    static let cacheLimit = 32 * 1024 * 1024
    let file: URL
    private let keyProvider: Provider

    init(directory: URL, keyProvider: @escaping Provider = { try HistoryProtection.key(create: $0) }) {
        file = directory.appending(path: "participants.sqlite")
        self.keyProvider = keyProvider
    }

    #if DEBUG
    // Explicit opt-in only, for transient isolated QA archives. Production
    // callers never silently downgrade to an ephemeral key on keychain failure.
    private static let testKey = SymmetricKey(size: .bits256)
    static func testing(directory: URL) -> Self {
        Self(directory: directory, keyProvider: { _ in testKey })
    }
    #endif

    private func checkKey(_ db: HistoryDatabase, create: Bool) throws -> SymmetricKey {
        let context = "participant-history-v1"
        guard try db.integer("SELECT count(*) FROM metadata") <= 1 else { throw HistoryFailure.invalid }
        var tag: Data?
        try db.execute("SELECT tag FROM metadata LIMIT 1") { tag = try HistoryDatabase.bytes($0) }
        if let tag {
            let key = try keyProvider(false)
            guard (try? HistoryProtection.open(tag, with: key, context: context)) == Data([1])
            else { throw HistoryFailure.locked }
            return key
        }
        guard create, try db.integer("SELECT count(*) FROM generations") == 0,
              try db.integer("SELECT count(*) FROM charts") == 0 else { throw HistoryFailure.locked }
        let key = try keyProvider(true)
        let sealed = try HistoryProtection.seal(Data([1]), with: key, context: context)
        try db.execute("INSERT INTO metadata VALUES(?)", [.bytes(sealed)])
        return key
    }

    private func hash(_ source: String) throws -> String {
        guard !source.isEmpty, !source.hasPrefix("live:") else { throw HistoryFailure.invalid }
        return SourceIdentity.digest(source)
    }

    private func payload(_ input: ReactionReview) throws -> Data {
        // Do not save suggestions, the utterance's words or unreviewed context.
        let review = ReactionReview(edits: input.edits.filter { $0.decision != .suggested }, links: input.links)
        guard review.edits.count <= 10_000, review.links.count <= 10_000,
              review.edits.allSatisfy({ $0.valid }),
              Set(review.edits.map(\.id)).count == review.edits.count,
              Set(review.links.map(\.anchor)).count == review.links.count,
              review.links.allSatisfy({ $0.track > 0 && $0.sampleTime.isFinite && $0.sampleTime >= 0 })
        else { throw HistoryFailure.invalid }
        let bytes = try JSONEncoder().encode(review)
        guard bytes.count <= 8 * 1024 * 1024 else { throw HistoryFailure.oversized }
        return bytes
    }

    func stage(_ review: ReactionReview, source: String) throws -> String {
        try stage(review, source: source, history: nil)
    }

    func stage(_ review: ReactionReview, source: String, history: ParticipantHistory?) throws -> String {
        let id = try hash(source)
        let bytes = try payload(review)
        let generation = UUID().uuidString
        try Self.lock.withLock {
            let db = try HistoryDatabase(file: file, create: true)
            try db.transaction {
                let key = try checkKey(db, create: true)
                let sealed = try HistoryProtection.seal(bytes, with: key, context: "r1|\(id)|\(generation)")
                try db.execute("INSERT INTO generations VALUES(?,?,?)", [.text(id), .text(generation), .bytes(sealed)])
            }
        }
        // A failed or interrupted graph export must not lose reviewed decisions.
        if let history { try? cache(history: history, source: source, generation: generation) }
        return generation
    }

    func read(source: String, generation: String) throws -> ReactionReview {
        guard UUID(uuidString: generation)?.uuidString == generation else { throw HistoryFailure.invalid }
        let id = try hash(source)
        return try Self.lock.withLock {
            let db = try HistoryDatabase(file: file, create: false)
            let key = try checkKey(db, create: false)
            var value: Data?
            try db.execute("SELECT payload FROM generations WHERE source=? AND generation=?",
                           [.text(id), .text(generation)]) { value = try HistoryDatabase.bytes($0) }
            guard let value else { throw HistoryFailure.missing }
            let data = try HistoryProtection.open(value, with: key, context: "r1|\(id)|\(generation)")
            let result = try JSONDecoder().decode(ReactionReview.self, from: data)
            _ = try payload(result)
            guard result.edits.allSatisfy({ $0.decision != .suggested }) else { throw HistoryFailure.invalid }
            return result
        }
    }

    func discard(source: String, generation: String) throws {
        let id = try hash(source)
        try Self.lock.withLock {
            let db = try HistoryDatabase(file: file, create: false)
            try db.execute("DELETE FROM generations WHERE source=? AND generation=?", [.text(id), .text(generation)])
        }
    }

    func prune(source: String, keeping generation: String?) throws {
        guard try PrivateArchive.exists(file), !source.hasPrefix("live:") else { return }
        let id = try hash(source)
        try Self.lock.withLock {
            let db = try HistoryDatabase(file: file, create: false)
            try db.transaction {
                if let generation {
                    let args: [HistoryDatabase.Value] = [.text(id), .text(generation)]
                    guard try db.integer("SELECT count(*) FROM generations WHERE source=? AND generation=?", args) == 1
                    else { throw HistoryFailure.missing }
                    try db.execute("DELETE FROM generations WHERE source=? AND generation<>?", args)
                } else {
                    try db.execute("DELETE FROM generations WHERE source=?", [.text(id)])
                }
            }
        }
    }

    /// Never invoke after a partial load or from a stale in-memory history.
    func reconcile(keeping pointers: [String: String]) throws {
        guard try PrivateArchive.exists(file) else {
            if !pointers.isEmpty { throw HistoryFailure.missing }
            return
        }
        var keep: [String: String] = [:]
        for (source, generation) in pointers { keep[try hash(source)] = generation }
        try Self.lock.withLock {
            let db = try HistoryDatabase(file: file, create: false)
            try db.transaction {
                var stale: [(String,String)] = []
                var matched = 0
                try db.execute("SELECT source,generation FROM generations") { stmt in
                    let id = try HistoryDatabase.text(stmt, 0), gen = try HistoryDatabase.text(stmt, 1)
                    if keep[id] == gen { matched += 1 }
                    else { stale.append((id,gen)) }
                }
                guard matched == keep.count else { throw HistoryFailure.missing }
                guard !stale.isEmpty else { return }
                // A corrupted pointer or damaged authenticated payload must
                // never cause the last valid generation to be swept.
                if !keep.isEmpty {
                    let key = try checkKey(db, create: false)
                    for (id, gen) in keep {
                        try db.execute("SELECT payload FROM generations WHERE source=? AND generation=?",
                                       [.text(id),.text(gen)]) { row in
                            let bytes = try HistoryProtection.open(HistoryDatabase.bytes(row), with: key,
                                                                   context: "r1|\(id)|\(gen)")
                            let accepted = try JSONDecoder().decode(ReactionReview.self, from: bytes)
                            _ = try payload(accepted)
                            guard accepted.edits.allSatisfy({ $0.decision != .suggested }) else {
                                throw HistoryFailure.invalid
                            }
                        }
                    }
                }
                for (id, gen) in stale {
                    try db.execute("DELETE FROM generations WHERE source=? AND generation=?", [.text(id),.text(gen)])
                }
            }
        }
    }

    /// Graphs are an optional cache. Delete without decrypting durable decisions.
    func removeCache(source: String) throws {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let id = try hash(source)
        try Self.lock.withLock {
            let db = try HistoryDatabase(file: file, create: false)
            try db.execute("DELETE FROM charts WHERE source=?", [.text(id)])
        }
    }

    private static func chartContext(_ id: String, _ gen: String, _ track: Int, _ ms: Int,
                                     _ start: Double, _ finish: Double, _ scene: Double) -> String {
        "g1|\(id)|\(gen)|\(track)|\(ms)|\(start.bitPattern)|\(finish.bitPattern)|\(scene.bitPattern)"
    }

    /// Call off the main actor. Snapshot, aggregate and encrypt outside the
    /// database lock so a deleted or superseded generation cannot be revived.
    func cache(history: ParticipantHistory, source: String, generation: String, archive: ReviewStore? = nil) throws {
        let id = try hash(source)
        let key = try Self.lock.withLock {
            try checkKey(HistoryDatabase(file: file, create: false), create: false)
        }
        var staged: [[HistoryDatabase.Value]] = []
        var size = 0
        for item in history.archiveChunks() {
            try Task.checkCancellation()
            for ms in [100,1_000,10_000] {
                let context = Self.chartContext(id,generation,item.track,ms,item.start,item.finish,item.scene)
                let sealed = try HistoryProtection.seal(item.encoded(strideMS: ms), with: key, context: context)
                size += sealed.count
                guard size <= Self.cacheLimit, staged.count < 32_768 else { throw HistoryFailure.oversized }
                staged.append([.text(id),.text(generation),.int(item.track),.int(ms),.real(item.start),
                               .real(item.finish),.real(item.scene),.bytes(sealed)])
            }
        }
        guard !staged.isEmpty else { return }
        func publish() throws {
            try Task.checkCancellation()
            try Self.lock.withLock {
                let db = try HistoryDatabase(file: file, create: false)
                try db.transaction {
                    let args: [HistoryDatabase.Value] = [.text(id),.text(generation)]
                    guard try db.integer("SELECT count(*) FROM generations WHERE source=? AND generation=?", args) == 1
                    else { throw HistoryFailure.missing }
                    try db.execute("DELETE FROM charts WHERE source=? AND generation=?",args)
                    for row in staged {
                        try Task.checkCancellation()
                        try db.execute("INSERT INTO charts VALUES(?,?,?,?,?,?,?,?)",row)
                    }
                }
            }
        }
        if let archive {
            try archive.authorizeCache(source: source, generation: generation, file: file, publish: publish)
        } else { try publish() }
    }

    static let rangeSQL = """
        SELECT start,finish,scene,payload FROM charts
        WHERE source=? AND generation=? AND track=? AND stride=?
          AND start>=? AND start<=? AND finish>=?
        ORDER BY start
        """

    func window(source: String, generation: String, track: Int, at time: Double, seconds: Double,
                columns: Int, anchor: Double? = nil) throws -> ParticipantHistory.Window {
        guard track > 0, time.isFinite, time >= 0, seconds.isFinite, seconds > 0, seconds <= 86400,
              (1...4096).contains(columns) else { throw HistoryFailure.invalid }
        let id = try hash(source)
        let lower = max(0,time - seconds)
        let width = seconds / Double(columns)
        let ms = width >= 10 ? 10_000 : width >= 1 ? 1_000 : 100
        var chunks: [ParticipantHistory.ArchiveChunk] = []
        try Self.lock.withLock {
            let db = try HistoryDatabase(file: file, create: false)
            let key = try checkKey(db, create: false)
            // The bound uses the maximum duration of a contiguous page.
            // Pages with true gaps split at write time.
            let args: [HistoryDatabase.Value] = [.text(id),.text(generation),.int(track),.int(ms),
                                                 .real(max(0,lower - 77)),.real(time),.real(lower)]
            try db.execute(Self.rangeSQL,args) { stmt in
                let start = sqlite3_column_double(stmt,0), finish = sqlite3_column_double(stmt,1)
                let scene = sqlite3_column_double(stmt,2)
                let context = Self.chartContext(id,generation,track,ms,start,finish,scene)
                let data = try HistoryProtection.open(HistoryDatabase.bytes(stmt,3),with:key,context:context)
                guard chunks.count < 4096 else { throw HistoryFailure.oversized }
                chunks.append(try ParticipantHistory.ArchiveChunk.decode(data,track:track,scene:scene,
                                                                          start:start,finish:finish))
            }
        }
        return ParticipantHistory.archivedWindow(chunks,start:lower,end:time,columns:columns,anchor:anchor)
    }
}
