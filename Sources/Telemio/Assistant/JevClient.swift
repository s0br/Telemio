import CryptoKit
import Darwin
import Foundation
import Security

struct JevVault: Sendable {
    let read: @Sendable () throws -> String
    let save: @Sendable (String) throws -> Void
    let remove: @Sendable () throws -> Void

    static func normalized(_ value: String) throws -> String {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...1_024).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw JevError.key }
        return key
    }

    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.lietome.app.typesafe",
         kSecAttrAccount as String: "jev"]
    }

    static let local = Self(read: {
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { throw JevError.keychain }
        return try normalized(value)
    }, save: { key in
        let update = [kSecValueData as String: Data(try normalized(key).utf8)]
        var status = SecItemUpdate(item as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var query = item
            query[kSecValueData as String] = update[kSecValueData as String]
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw JevError.keychain }
    }, remove: {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw JevError.keychain }
    })
}

/// The ledger contains only settings, a random configuration revision and
/// aggregate counters. Never persist key material, prompts, hashes or results.
struct JevUsage: Codable, Sendable, Equatable {
    static let dailyOptions = [1, 5, 10, 25, 50, 100]
    static let monthlyOptions = [10_000, 50_000, 100_000, 500_000, 1_000_000]
    var revision = UUID()
    var configured = false
    var enabled = false
    var daily = 10
    var monthly = 100_000
    var day = 0, month = 0
    var attempts = 0, tokens = 0, held = 0
    var total: Int { tokens + held }

    mutating func advance(_ now: Date) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let nextDay = Int(now.timeIntervalSince1970 / 86_400)
        let nextMonth = calendar.component(.year, from: now) * 12 + calendar.component(.month, from: now)
        guard day <= nextDay, month <= nextMonth,
              Self.dailyOptions.contains(daily), Self.monthlyOptions.contains(monthly),
              (0...100).contains(attempts), (0...1_000_000_000).contains(tokens),
              (0...1_000_000).contains(held), !enabled || configured else { throw JevError.storage }
        if day != nextDay { attempts = 0; day = nextDay }
        if month != nextMonth { tokens = 0; held = 0; month = nextMonth }
    }

    func check(_ review: JevReview) throws {
        guard configured && enabled else { throw JevError.setup }
        guard attempts < daily, total + review.reserve <= monthly else { throw JevError.budget }
    }
}

struct JevLedger: Sendable {
    let directory: URL
    static let local = Self(directory: URL.applicationSupportDirectory.appending(path: "Telemio/Jev"))

    /// Reserve across simultaneous Telemio instances, including different builds.
    func transact(now: Date, _ change: (inout JevUsage) throws -> Void = { _ in }) throws -> JevUsage {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let fd = open(directory.appending(path: "usage.lock").path,
                          O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw JevError.storage }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw JevError.busy }
            let url = directory.appending(path: "usage.json")
            var usage: JevUsage
            do { usage = try JSONDecoder().decode(JevUsage.self, from: Data(contentsOf: url)) }
            catch let e as CocoaError where e.code == .fileReadNoSuchFile { usage = JevUsage() }
            let old = usage
            try usage.advance(now)
            try change(&usage)
            if old != usage {
                try JSONEncoder().encode(usage).write(to: url, options: .atomic)
            }
            return usage
        } catch let error as JevError { throw error }
          catch { throw JevError.storage }
    }
}

actor JevClient {
    static let shared = JevClient()
    private let ledger: JevLedger
    private let vault: JevVault
    private let clock: @Sendable () -> Date
    private let send: @Sendable (URLRequest) async throws -> Data
    private var running = false
    private struct CacheKey: Hashable {
        let settings: UUID
        let source: UUID
        let digest: Data
    }
    private var cache = [CacheKey: JevReview.Result]()

    init(ledger: JevLedger = .local, vault: JevVault = .local,
         clock: @escaping @Sendable () -> Date = { Date() },
         send: @escaping @Sendable (URLRequest) async throws -> Data = { try await AIHTTP.read($0) }) {
        self.ledger = ledger
        self.vault = vault
        self.clock = clock
        self.send = send
    }

    func usage() throws -> JevUsage { try ledger.transact(now: clock()) }

    func configure(revision: UUID, key: String, enabled: Bool, daily: Int, monthly: Int,
                   remove: Bool = false) throws -> JevUsage {
        guard !running else { throw JevError.busy }
        guard JevUsage.dailyOptions.contains(daily), JevUsage.monthlyOptions.contains(monthly)
        else { throw JevError.setup }
        let next = try ledger.transact(now: clock()) { current in
            guard current.revision == revision else { throw JevError.setup }
            if remove {
                try vault.remove()
                current.configured = false
                current.enabled = false
            } else {
                if !key.isEmpty {
                    try vault.save(JevVault.normalized(key))
                    current.configured = true
                }
                guard !enabled || current.configured else { throw JevError.key }
                current.enabled = enabled
                current.daily = daily
                current.monthly = monthly
            }
            current.revision = UUID()
        }
        cache.removeAll()
        return next
    }

    struct Receipt: Sendable {
        let result: JevReview.Result
        let cached: Bool
    }

    func cached(_ review: JevReview, revision: UUID, source: UUID) -> Receipt? {
        guard let config = try? usage(), config.enabled, config.revision == revision,
              let result = cache[CacheKey(settings: revision, source: source, digest: review.digest)]
        else { return nil }
        return Receipt(result: result, cached: true)
    }

    /// The immutable bytes in the approved preview are the bytes sent. No
    /// polling, automatic retries, background requests or fallback providers.
    func classify(_ review: JevReview, revision: UUID, source: UUID, consent: Bool) async throws -> Receipt {
        guard consent else { throw JevError.setup }
        try Task.checkCancellation()
        let config = try usage()
        guard config.enabled, config.revision == revision else { throw JevError.setup }
        let id = CacheKey(settings: revision, source: source, digest: review.digest)
        if let result = cache[id] { return Receipt(result: result, cached: true) }
        guard !running else { throw JevError.busy }
        try config.check(review)
        running = true
        defer { running = false }
        var request = URLRequest(url: JevReview.endpoint)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.httpBody = review.body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + (try JevVault.normalized(vault.read())), forHTTPHeaderField: "Authorization")
        try Task.checkCancellation()
        let reserved = try ledger.transact(now: clock()) { current in
            guard current.revision == revision else { throw JevError.setup }
            try current.check(review)
            current.attempts += 1
            current.held += review.reserve
        }
        let data: Data
        do { data = try await send(request) }
        catch AssistantError.limit { throw JevError.limit }
        catch AssistantError.permission, AssistantError.expired, AssistantError.request { throw JevError.rejected }
        catch { throw JevError.failed }
        let result = try review.parse(data)
        let settled = try ledger.transact(now: clock()) { current in
            guard current.month == reserved.month else { return }
            guard current.held >= review.reserve else { throw JevError.storage }
            current.held -= review.reserve
            current.tokens += result.tokens
        }
        guard settled.revision == revision else { throw JevError.setup }
        if cache.count >= 64, let first = cache.keys.first { cache[first] = nil }
        cache[id] = result
        return Receipt(result: result, cached: false)
    }
}
