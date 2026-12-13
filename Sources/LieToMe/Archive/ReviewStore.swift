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

    var id: String { sourceID }
}

struct ReviewStore: Sendable {
    // Serialize the read-modify-write across windows and instances of the store.
    private static let lock = NSLock()
    private let file: URL

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "LieToMe")) {
        file = directory.appending(path: "reviews.json")
    }

    func history() throws -> [Review] {
        try Self.lock.withLock { try read().sorted { $0.updatedAt > $1.updatedAt } }
    }

    func save(_ review: Review) throws {
        var copy = review
        copy.updatedAt = Date()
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
            var reviews = try read().filter { $0.id != id }
            if let review { reviews.append(review) }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(reviews).write(to: file, options: .atomic)
        }
    }
}
