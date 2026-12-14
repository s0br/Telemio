import Darwin
import Foundation

struct Review: Codable, Identifiable, Sendable {
    var sourceID: String
    var title: String
    var goal = ""
    var outcome = ""
    var notes = ""
    var lastPlayed: Double = 0
    var updatedAt = Date()
    var milestones: [Milestone] = []
    var agreed: Bool? = nil
    // Optional for compatibility with reviews saved before bookmarks.
    var bookmarks: [MomentMark]? = nil
    var commitment: SalesCommitment? = nil
    var firstSavedAt: Date? = nil
    // Never persist sidecar paths or raw lines. Older reviews retain their per-turn digests.
    var participantGeneration: String? = nil
    var transcriptDigest: Data? = nil
    var additionalActions: [SalesCommitment]? = nil
    var criterion: GoalCriterion? = nil
    var followUp: SalesFollowUp? = nil
    var feedback: [SalesFeedback]? = nil
    /// Zero-based stream selected for the saved evidence. Legacy reviews used the first stream.
    var audioTrackIndex: Int? = nil
    var goalFeedback: [GoalCorrection]? = nil
    var coachingFeedback: [CoachFeedback]? = nil

    var evidenceTrack: Int? {
        guard participantGeneration != nil || transcriptDigest != nil || !steps.isEmpty ||
                !milestones.isEmpty || coachingFeedback?.isEmpty == false else { return nil }
        return audioTrackIndex ?? 0
    }

    /// Older archives used a free-text outcome. Preserve their storage format.
    var salesOutcome: SalesOutcome {
        get { SalesOutcome(rawValue: outcome) ?? .unknown }
        set { outcome = newValue == .unknown ? "" : newValue.rawValue }
    }

    var id: String { sourceID }
}

struct ReviewStore: Sendable {
    private let archive: ProtectedArchive?
    var participantDirectory: URL? { archive?.directory }

    static func reviewDirectory(in support: URL) -> URL {
        let current = support.appending(path: "Telemio")
        let previous = support.appending(path: "LieToMe")
        func exists(_ url: URL) -> Bool {
            ["reviews.json", "reviews.encrypted", "reviews.protection"].contains { name in
                var info = stat()
                return lstat(url.appending(path: name).path, &info) == 0 || errno != ENOENT
            }
        }
        return !exists(current) && exists(previous) ? previous : current
    }

    static let disabled = ReviewStore(directory: nil)

    init(directory: URL? = ReviewStore.reviewDirectory(in: .applicationSupportDirectory),
         keyProvider: ParticipantStore.Provider? = nil,
         write: @escaping ProtectedArchive.Stage = { try $0.write(to: $1, options: .withoutOverwriting) }) {
        archive = directory.map { ProtectedArchive(.reviews, in: $0, keyProvider: keyProvider, stage: write) }
    }

    var searches: SavedSearchStore? {
        guard let directory = participantDirectory else { return nil }
        if directory == Self.reviewDirectory(in: .applicationSupportDirectory) { return SavedSearchStore() }
        return SavedSearchStore(directory: directory)
    }

    func protectionState() throws -> ProtectedArchive.State {
        try HistoryAccess.lock.withLock {
            guard let archive else { throw HistoryFailure.missing }
            return try archive.state()
        }
    }

    func protect() throws {
        try HistoryAccess.lock.withLock {
            guard let archive else { throw HistoryFailure.missing }
            let prior = try archive.read()
            let rows = try decode(prior)
            let data = try JSONEncoder().encode(rows.map(sanitized))
            _ = try decode(data)
            try archive.protect(validated: data, prior: prior)
        }
    }

    func removeLegacyCopy() throws {
        try HistoryAccess.lock.withLock {
            guard let archive else { throw HistoryFailure.missing }
            _ = try read()
            try archive.removeOriginal()
        }
    }

    func history() throws -> [Review] {
        try HistoryAccess.lock.withLock { try read().sorted { $0.updatedAt > $1.updatedAt } }
    }

    /// Reconcile against a fresh, complete, validated committed archive only.
    /// A missing file does not authorize sweeping independently owned data.
    func open(participants: ParticipantStore?) throws -> (rows: [Review], cleanupPending: Bool) {
        try HistoryAccess.lock.withLock {
            guard let archive, let bytes = try archive.read() else { return ([], false) }
            let rows = try decode(bytes).sorted { $0.updatedAt > $1.updatedAt }
            guard let participants else { return (rows, false) }
            guard participants.file.deletingLastPathComponent().standardizedFileURL.path ==
                    archive.directory.standardizedFileURL.path else { throw HistoryFailure.invalid }
            var pointers: [String: String] = [:]
            for row in rows { pointers[row.id] = row.participantGeneration }
            do {
                try participants.reconcile(keeping: pointers)
                return (rows, false)
            } catch {
                // The index remains useful when the optional graph is unavailable.
                return (rows, true)
            }
        }
    }

    /// A stale cache task must prove its generation is still authoritative
    /// even if an earlier deletion could not prune the database.
    func authorizeCache(source: String, generation: String, file: URL, publish: () throws -> Void) throws {
        try HistoryAccess.lock.withLock {
            guard let archive, archive.directory.appending(path: "participants.sqlite") == file,
                  try read().first(where: { $0.id == source })?.participantGeneration == generation else {
                throw HistoryFailure.missing
            }
            try publish()
        }
    }

    func save(_ review: Review) throws {
        try HistoryAccess.lock.withLock {
            var copy = review
            copy.updatedAt = Date()
            _ = try replace(id: copy.id, with: copy)
        }
    }

    /// Stage and publish as one serialized operation. The expected version
    /// guards against a second window saving or deleting the open draft.
    func commit(_ review: Review, participants: ParticipantStore?, changes: ReactionReview?,
                expected: Date?) throws -> (review: Review, cleanupPending: Bool) {
        try HistoryAccess.lock.withLock {
            guard let archive else { throw HistoryFailure.missing }
            let raw = try archive.read()
            let previous = try decode(raw).first { $0.id == review.id }
            guard previous?.updatedAt == expected, previous?.participantGeneration == review.participantGeneration
            else { throw SourceIdentity.Failure.changed }
            var copy = review
            copy.updatedAt = Date()
            let old = previous?.participantGeneration
            if let changes {
                guard let participants, !review.id.hasPrefix("live:"),
                      participants.file == archive.directory.appending(path: "participants.sqlite") else {
                    throw HistoryFailure.invalid
                }
                // Establish a fresh empty index before first staging so even
                // interruption of the very first save has a safe recovery root.
                if raw == nil { try archive.write(Data("[]".utf8)) }
                copy.participantGeneration = changes.isEmpty ? nil : try participants.stage(changes, source: review.id)
            }
            do {
                guard let saved = try replace(id: copy.id, with: copy) else { throw HistoryFailure.invalid }
                if changes != nil {
                    do { try participants?.prune(source: copy.id, keeping: copy.participantGeneration) }
                    catch { return (saved, true) }
                }
                return (saved, false)
            } catch {
                if changes != nil, let staged = copy.participantGeneration, staged != old {
                    try? participants?.discard(source: copy.id, generation: staged)
                }
                throw error
            }
        }
    }

    private func sanitized(_ review: Review) -> Review {
        var copy = review
        // An automatic suggestion is a draft until the reviewer approves it.
        func valid(_ step: SalesCommitment) -> Bool {
            step.verified && !step.action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if copy.commitment.map(valid) != true { copy.commitment = nil }
        let confirmed = (copy.additionalActions ?? []).filter(valid)
        copy.additionalActions = confirmed.isEmpty ? nil : confirmed
        // Evidence can contain transcript excerpts. Only persist the opted-in markers.
        copy.milestones = review.milestones.map {
            Milestone(time: $0.time, label: $0.label, evidence: "", level: $0.level, turn: $0.turn)
        }
        return copy
    }

    @discardableResult
    func delete(id: String) throws -> Bool {
        try HistoryAccess.lock.withLock {
            guard let archive else { throw CocoaError(.fileWriteNoPermission) }
            _ = try replace(id: id, with: nil)
            do {
                try ParticipantStore(directory: archive.directory).prune(source: id, keeping: nil)
                return false
            } catch { return true }
        }
    }

    private func read() throws -> [Review] { try decode(archive?.read()) }

    private func decode(_ bytes: Data?) throws -> [Review] {
        guard let bytes else { return [] }
        let reviews = try JSONDecoder().decode([Review].self, from: bytes)
        guard Set(reviews.map(\.id)).count == reviews.count,
              reviews.allSatisfy({ row in
                  guard !row.id.isEmpty, row.lastPlayed.isFinite, row.lastPlayed >= 0,
                        (row.audioTrackIndex ?? 0) >= 0 else { return false }
                  guard let pointer = row.participantGeneration else { return true }
                  return !row.id.hasPrefix("live:") && UUID(uuidString: pointer)?.uuidString == pointer
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return reviews
    }

    /// Human-confirmed legacy links can move unbound notes only. An encrypted
    /// generation authenticated for a different source cannot be reassigned.
    func relink(_ original: Review, to id: String) throws {
        guard SourceIdentity.canLink(original.id, to: id) else { throw SourceIdentity.Failure.changed }
        try HistoryAccess.lock.withLock {
            guard var copy = try read().first(where: { $0.id == original.id }),
                  copy.updatedAt == original.updatedAt, copy.participantGeneration == nil else {
                throw SourceIdentity.Failure.unavailable
            }
            copy.sourceID = id
            _ = try replace(id: original.id, with: copy, expectedUpdate: original.updatedAt)
        }
    }

    /// Call only under HistoryAccess.lock.
    private func replace(id: String, with review: Review?, expectedUpdate: Date? = nil) throws -> Review? {
        guard let archive else { throw CocoaError(.fileWriteNoPermission) }
        var reviews = try read()
        let previous = reviews.first { $0.id == id }
        if let expectedUpdate {
            guard previous?.updatedAt == expectedUpdate else { throw SourceIdentity.Failure.unavailable }
            guard !reviews.contains(where: { $0.id == review?.id }) else { throw SourceIdentity.Failure.collision }
        }
        reviews.removeAll { $0.id == id }
        if var review {
            review.firstSavedAt = previous?.firstSavedAt ?? previous?.updatedAt ?? review.updatedAt
            if expectedUpdate == nil {
                if let bound = previous?.evidenceTrack, review.evidenceTrack != nil, review.evidenceTrack != bound {
                    throw SourceIdentity.Failure.changed
                }
                review = sanitized(review)
                review.recordFeedback(from: previous)
            }
            reviews.append(review)
        }
        let data = try JSONEncoder().encode(reviews.map(sanitized))
        _ = try decode(data)
        try archive.write(data, deleting: review == nil)
        return review == nil ? nil : reviews.last
    }
}
