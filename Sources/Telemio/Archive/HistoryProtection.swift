import CryptoKit
import Foundation
import Security
import Darwin
import SwiftUI

enum HistoryFailure: LocalizedError, Equatable {
    case locked, missing, invalid, oversized, database(Int32), pendingCleanup
    var errorDescription: String? {
        switch self {
        case .pendingCleanup: "Finish the encrypted migration in History before deleting saved data."
        case .locked: "Local history is locked or its key is unavailable. Unlock this Mac and retry."
        case .missing: "The saved local history is unavailable."
        case .invalid: "Local history could not be verified. The previous review was preserved."
        case .oversized: "The local history exceeds the local storage limit."
        case .database(let code): "Local history could not be updated (SQLite \(code))."
        }
    }
}

/// Only a brand-new archive may request creation. A missing key cannot be
/// replaced silently when the archive already contains authenticated records.
enum HistoryProtection {
    static func key(create: Bool, service: String = "dev.lietome.app.participant-history") throws -> SymmetricKey {
        #if DEBUG
        guard NSClassFromString("XCTestCase") == nil, !ProcessInfo.processInfo.processName.contains("xctest"),
              Bundle.main.bundleIdentifier != "dev.telemio.journey" else { throw HistoryFailure.locked }
        #endif
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "local-v1"
        ]
        var lookup = item
        lookup[kSecReturnData as String] = true
        var value: CFTypeRef?
        let code = SecItemCopyMatching(lookup as CFDictionary, &value)
        if code == errSecSuccess, let bytes = value as? Data, bytes.count == 32 {
            return SymmetricKey(data: bytes)
        }
        guard code == errSecItemNotFound, create else { throw HistoryFailure.locked }
        let fresh = SymmetricKey(size: .bits256)
        var insert = item
        insert[kSecValueData as String] = fresh.withUnsafeBytes { Data($0) }
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(insert as CFDictionary, nil)
        if status == errSecDuplicateItem { return try key(create: false, service: service) }
        guard status == errSecSuccess else { throw HistoryFailure.locked }
        return fresh
    }

    /// The enclosing row's complete identity is authenticated as well as the data.
    static func seal(_ bytes: Data, with key: SymmetricKey, context: String) throws -> Data {
        guard key.bitCount == 256 else { throw HistoryFailure.locked }
        guard let sealed = try AES.GCM.seal(bytes, using: key, authenticating: Data(context.utf8)).combined
        else { throw HistoryFailure.invalid }
        return sealed
    }

    static func open(_ sealed: Data, with key: SymmetricKey, context: String) throws -> Data {
        guard key.bitCount == 256,
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let bytes = try? AES.GCM.open(box, using: key, authenticating: Data(context.utf8))
        else { throw HistoryFailure.invalid }
        return bytes
    }
}

/// Acquire this lock before the ParticipantStore database lock. A save owns
/// staging, publishing and pruning together. Disk reads never use a stale
/// in-memory list to authorize cleanup or delayed chart writes.
enum HistoryAccess {
    static let lock = NSLock()
}

struct ProtectedArchive: Sendable {
    enum State: Sendable, Equatable { case plain, pendingCleanup, encrypted }
    enum Kind: String, CaseIterable, Sendable {
        case reviews, searches
        var title: String { self == .reviews ? "Reviews" : "Saved searches" }
        var limit: Int { self == .reviews ? 64 * 1024 * 1024 : 786432 }
        var service: String { "dev.telemio.local.\(rawValue).v1" }
    }
    typealias Stage = @Sendable (Data, URL) throws -> Void
    let kind: Kind
    let directory: URL
    let provider: ParticipantStore.Provider
    let stage: Stage
    var original: URL { directory.appending(path: kind.rawValue + ".json") }
    var sealed: URL { directory.appending(path: kind.rawValue + ".encrypted") }
    private var marker: URL { directory.appending(path: kind.rawValue + ".protection") }
    private var tag: Data { Data(kind.service.utf8) }

    init(_ kind: Kind, in directory: URL, keyProvider: ParticipantStore.Provider? = nil,
         stage: @escaping Stage = { try $0.write(to: $1, options: .withoutOverwriting) }) {
        self.kind = kind
        self.directory = directory
        self.provider = keyProvider ?? { try HistoryProtection.key(create: $0, service: kind.service) }
        self.stage = stage
    }

    /// The second marker prevents fallback to an obsolete plaintext backup
    /// if the active ciphertext is lost or moved.
    func state() throws -> State {
        let protected = try PrivateArchive.exists(sealed)
        let flag = try PrivateArchive.read(marker, maxBytes: 128)
        guard protected || flag == nil, flag == nil || flag == tag else { throw HistoryFailure.invalid }
        guard protected else { return .plain }
        let backup = try PrivateArchive.exists(original)
        return backup || flag == nil ? .pendingCleanup : .encrypted
    }

    private func unpack() throws -> (contents: Data, originalHash: Data, key: SymmetricKey) {
        guard let bytes = try PrivateArchive.read(sealed, maxBytes: kind.limit + 128) else { throw HistoryFailure.missing }
        let key = try provider(false)
        let plain = try HistoryProtection.open(bytes, with: key, context: kind.service)
        guard plain.count > 32, plain.count <= kind.limit + 32 else { throw HistoryFailure.invalid }
        return (Data(plain.dropFirst(32)), Data(plain.prefix(32)), key)
    }

    func read() throws -> Data? {
        if try state() == .plain { return try PrivateArchive.read(original, maxBytes: kind.limit) }
        return try unpack().contents
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func write(_ data: Data, deleting: Bool = false) throws {
        guard data.count <= kind.limit else { throw HistoryFailure.oversized }
        let mode = try state()
        if deleting && mode == .pendingCleanup { throw HistoryFailure.pendingCleanup }
        try ensureDirectory()
        if mode == .plain {
            try PrivateArchive.write(data, to: original, stage: stage)
        } else {
            let stored = try unpack()
            let protected = try HistoryProtection.seal(stored.originalHash + data, with: stored.key, context: kind.service)
            try PrivateArchive.write(protected, to: sealed, stage: stage)
        }
    }

    /// Callsites first decode and validate the complete old file. Preserve it
    /// byte for byte until the user explicitly approves removal. Never create
    /// a new key for an existing encrypted file, even on a retry.
    func protect(validated: Data, prior: Data?) throws {
        guard try state() == .plain, try read() == prior, validated.count <= kind.limit else {
            throw HistoryFailure.invalid
        }
        try ensureDirectory()
        let fingerprint = Data(SHA256.hash(data: prior ?? Data()))
        let key = try provider(true)
        let payload = try HistoryProtection.seal(fingerprint + validated, with: key, context: kind.service)
        guard try HistoryProtection.open(payload, with: key, context: kind.service) == fingerprint + validated,
              try read() == prior else { throw HistoryFailure.invalid }
        try PrivateArchive.write(payload, to: sealed, stage: stage)
        guard try unpack().contents == validated else { throw HistoryFailure.invalid }
        try PrivateArchive.write(tag, to: marker)
    }

    func removeOriginal() throws {
        guard try state() == .pendingCleanup else { return }
        let bound = try unpack()
        let prior = try PrivateArchive.read(original, maxBytes: kind.limit)
        guard prior == nil || Data(SHA256.hash(data: prior ?? Data())) == bound.originalHash else {
            throw SourceIdentity.Failure.changed
        }
        if try PrivateArchive.exists(marker) == false { try PrivateArchive.write(tag, to: marker) }
        if let prior {
            guard try PrivateArchive.read(original, maxBytes: kind.limit) == prior,
                  unlink(original.path) == 0 else { throw HistoryFailure.invalid }
        }
    }
}

/// Explicit two-step migration. Show residual cleartext until its removal
/// succeeds, including after a restart between migration and cleanup.
struct ArchivePrivacyControls: View {
    let store: ReviewStore
    let updated: () -> Void
    @State private var expanded = false
    @State private var reviews: ProtectedArchive.State?
    @State private var searches: ProtectedArchive.State?
    @State private var pending: ProtectedArchive.Kind?
    @State private var busy = false
    @State private var notice = ""

    var body: some View {
        if store.participantDirectory != nil {
            DisclosureGroup("Local history privacy", isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 7) {
                    controls(.reviews, mode: reviews)
                    controls(.searches, mode: searches)
                    Text("Reviewed reactions are encrypted separately. The Keychain keys stay on this Mac. Losing a key can make its data unreadable.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !notice.isEmpty { Text(notice).foregroundStyle(HUDStyle.gold) }
                }.font(.callout).padding(.top, 5)
            }
            .task { refresh() }
            .accessibilityIdentifier("history.privacy")
            .alert("Change local history protection?", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { kind in
                let removing = mode(for: kind) == .pendingCleanup
                Button(removing ? "Remove original" : "Encrypt", role: removing ? .destructive : nil) {
                    apply(kind, removing: removing)
                }
                Button("Cancel", role: .cancel) {}
            } message: { kind in
                if mode(for: kind) == .pendingCleanup {
                    Text("\(kind.title) already use an encrypted file. Verify it and remove the old unencrypted copy. This cannot erase copies in backups.")
                } else {
                    Text("\(kind.title) will use an encrypted file and a key in this Mac’s Keychain. Existing unencrypted data stays intact until you choose Remove original. There is no automatic key recovery.")
                }
            }
        }
    }

    private func mode(for kind: ProtectedArchive.Kind) -> ProtectedArchive.State? {
        kind == .reviews ? reviews : searches
    }

    private func controls(_ kind: ProtectedArchive.Kind, mode: ProtectedArchive.State?) -> some View {
        HStack {
            Text(kind.title).bold()
            Spacer()
            switch mode {
            case .plain:
                Text("Unencrypted")
                Button("Encrypt…") { pending = kind }
            case .pendingCleanup:
                Text("Remove plaintext before deleting records").foregroundStyle(HUDStyle.gold)
                Button("Remove original…") { pending = kind }
            case .encrypted:
                Label("Encrypted", systemImage: "lock.fill")
            case nil:
                Button("Check again") { refresh() }
            }
        }.disabled(busy)
    }

    private func refresh() {
        reviews = try? store.protectionState()
        searches = try? store.searches?.protectionState()
        if reviews == nil || searches == nil { notice = "An archive is unavailable. Its contents have been preserved." }
    }

    private func apply(_ kind: ProtectedArchive.Kind, removing: Bool) {
        busy = true
        notice = ""
        let archive = store
        Task {
            defer { busy = false; refresh(); updated() }
            do {
                try await Task.detached(priority: .userInitiated) {
                    switch kind {
                    case .reviews:
                        if removing { try archive.removeLegacyCopy() } else { try archive.protect() }
                    case .searches:
                        guard let store = archive.searches else { throw HistoryFailure.missing }
                        if removing { try store.removeLegacyCopy() } else { try store.protect() }
                    }
                }.value
            } catch { notice = error.localizedDescription }
        }
    }
}
