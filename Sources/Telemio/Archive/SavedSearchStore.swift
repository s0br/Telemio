import Foundation

/// Only explicitly saved, typed query text and controls. No matching cues,
/// speaker names, path, transcript rows, recording identifiers or media.
struct SearchPreset: Identifiable, Equatable, Codable, Sendable {
    var id = UUID()
    let text: String
    let window, pitch, level, quiet: Double
    let direction: CorrelationQuery.Direction
    let role: SearchRole?
    let audio: SearchAudio?

    var query: CorrelationQuery {
        CorrelationQuery(text, seconds: window, pitch: pitch, level: level, quiet: quiet,
                         direction: direction, role: role, audio: audio)
    }
    var valid: Bool {
        text.count <= 360 && text.utf8.count <= 2048 && (0.1...30).contains(window) &&
            (5...100).contains(pitch) && (3...100).contains(level) && (0.2...30).contains(quiet)
    }
}

struct SavedSearchStore: Sendable {
    private enum Failure: String, LocalizedError {
        case invalid = "Check the search text and filter settings."
        case full = "Delete one of the 48 saved searches before adding another."
        var errorDescription: String? { rawValue }
    }
    private let archive: ProtectedArchive
    static let capacity = 48

    static func searchDirectory(in support: URL) -> URL {
        let current = support.appending(path: "Telemio"), old = support.appending(path: "LieToMe")
        func present(_ directory: URL) -> Bool {
            ["searches.json", "searches.encrypted", "searches.protection"].contains { file in
                (try? PrivateArchive.exists(directory.appending(path: file))) != false
            }
        }
        return !present(current) && present(old) ? old : current
    }

    init(directory: URL = SavedSearchStore.searchDirectory(in: .applicationSupportDirectory),
         keyProvider: ParticipantStore.Provider? = nil,
         write: @escaping ProtectedArchive.Stage = { try $0.write(to: $1, options: .withoutOverwriting) }) {
        archive = ProtectedArchive(.searches, in: directory, keyProvider: keyProvider, stage: write)
    }

    func load() throws -> [SearchPreset] { try HistoryAccess.lock.withLock { try read() } }

    func protectionState() throws -> ProtectedArchive.State {
        try HistoryAccess.lock.withLock { try archive.state() }
    }

    func protect() throws {
        try HistoryAccess.lock.withLock {
            let prior = try archive.read()
            let rows = try decode(prior)
            let encoded = try JSONEncoder().encode(rows)
            _ = try decode(encoded)
            try archive.protect(validated: encoded, prior: prior)
        }
    }

    func removeLegacyCopy() throws {
        try HistoryAccess.lock.withLock {
            _ = try read()
            try archive.removeOriginal()
        }
    }

    private func decode(_ bytes: Data?) throws -> [SearchPreset] {
        guard let bytes else { return [] }
        let rows = try JSONDecoder().decode([SearchPreset].self, from: bytes)
        guard rows.count <= Self.capacity, Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy(\.valid) else { throw CocoaError(.fileReadCorruptFile) }
        return rows
    }

    private func read() throws -> [SearchPreset] { try decode(archive.read()) }

    func save(_ item: SearchPreset) throws -> [SearchPreset] {
        guard item.valid, item.query.unsupported == nil else { throw Failure.invalid }
        return try replace(item.id, with: item)
    }

    func delete(_ id: UUID) throws -> [SearchPreset] { try replace(id, with: nil) }

    private func replace(_ id: UUID, with item: SearchPreset?) throws -> [SearchPreset] {
        try HistoryAccess.lock.withLock {
            var rows = try read()
            guard item != nil || rows.contains(where: { $0.id == id }) else { return rows }
            rows.removeAll { $0.id == id }
            if let item { rows.insert(item, at: 0) }
            guard rows.count <= Self.capacity else { throw Failure.full }
            if rows.isEmpty, try archive.state() == .plain {
                try FileManager.default.removeItem(at: archive.original)
            } else {
                // Keep an authenticated empty collection after the last
                // deletion so a later save never silently returns to cleartext.
                try archive.write(JSONEncoder().encode(rows), deleting: item == nil)
            }
            return rows
        }
    }
}
