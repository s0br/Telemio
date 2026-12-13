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

    /// Older archives used a free-text outcome. Preserve their storage format.
    var salesOutcome: SalesOutcome {
        get { SalesOutcome(rawValue: outcome) ?? .unknown }
        set { outcome = newValue == .unknown ? "" : newValue.rawValue }
    }

    var id: String { sourceID }
}

struct ReviewStore: Sendable {
    // Serialize the read-modify-write across windows and instances of the store.
    private static let lock = NSLock()
    private let file: URL

    // Continue using an existing archive in place, without copying private reviews.
    // A Telemio archive wins if both versions have been used on this Mac.
    static func reviewDirectory(in support: URL) -> URL {
        let current = support.appending(path: "Telemio")
        let previous = support.appending(path: "LieToMe")
        let manager = FileManager.default
        if !manager.fileExists(atPath: current.appending(path: "reviews.json").path),
           manager.fileExists(atPath: previous.appending(path: "reviews.json").path) {
            return previous
        }
        return current
    }

    init(directory: URL = ReviewStore.reviewDirectory(in: .applicationSupportDirectory)) {
        file = directory.appending(path: "reviews.json")
    }

    func history() throws -> [Review] {
        try Self.lock.withLock { try read().sorted { $0.updatedAt > $1.updatedAt } }
    }

    func save(_ review: Review) throws {
        var copy = review
        copy.updatedAt = Date()
        // An automatic suggestion is a draft until the reviewer approves it.
        if copy.commitment?.verified != true { copy.commitment = nil }
        // Evidence can contain transcript excerpts. Only persist the opted-in markers.
        copy.milestones = review.milestones.map {
            Milestone(time: $0.time, label: $0.label, evidence: "", level: $0.level)
        }
        try replace(id: copy.id, with: copy)
    }

    func delete(id: String) throws {
        try replace(id: id, with: nil)
    }

    private func read() throws -> [Review] {
        do {
            return try JSONDecoder().decode([Review].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    private func replace(id: String, with review: Review?) throws {
        try Self.lock.withLock {
            var reviews = try read()
            let previous = reviews.first { $0.id == id }
            reviews.removeAll { $0.id == id }
            if var review {
                review.firstSavedAt = previous?.firstSavedAt ?? previous?.updatedAt ?? review.updatedAt
                reviews.append(review)
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(reviews).write(to: file, options: .atomic)
        }
    }
}
