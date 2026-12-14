import Foundation
import Security

struct ChatGPTAccount: Codable, Identifiable {
    struct Tokens: Codable {
        let access, refresh, idToken, scope: String
        let expiry: Date
    }
    let id, subject, email: String
    var tokens: Tokens?
    var label: String { "\(email.isEmpty ? "ChatGPT" : email) · \(id.suffix(6))" }

    struct TokenReply: Decodable {
        let access_token: String
        let token_type: String
        let expires_in: Int
        let scope, refresh_token, id_token: String?

        func validated(previous: Tokens? = nil) throws -> Tokens {
            guard let scope = scope ?? previous?.scope,
                  scope.split(separator: " ").contains(Substring(LoginAttempt.permission)) else {
                throw AssistantError.permission
            }
            guard !access_token.isEmpty, token_type.lowercased() == "bearer", expires_in > 0,
                  let refresh = refresh_token ?? previous?.refresh, !refresh.isEmpty,
                  let identity = previous?.idToken ?? id_token, !identity.isEmpty else { throw AssistantError.login }
            return Tokens(access: access_token, refresh: refresh, idToken: identity, scope: scope,
                          expiry: Date().addingTimeInterval(Double(expires_in)))
        }
    }
}

struct AccountBook: Codable {
    var host = "urn:uuid:" + UUID().uuidString.lowercased()
    var accounts: [ChatGPTAccount] = []
    var active = ""
    var current: ChatGPTAccount? { accounts.first { $0.id == active } }

    func connected(_ id: String) throws -> ChatGPTAccount {
        guard !id.isEmpty, let selected = accounts.first(where: { $0.id == id }),
              selected.tokens != nil else { throw AssistantError.expired }
        return selected
    }

    private static var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         // Keep the original service name so upgrades can use the existing login.
         kSecAttrService as String: "dev.lietome.app.chatgpt",
         kSecAttrAccount as String: "local-registrations"]
    }

    static func load() throws -> Self {
        var query = key
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return Self() }
        guard status == errSecSuccess, let data = result as? Data,
              let book = try? JSONDecoder().decode(Self.self, from: data) else { throw AssistantError.keychain }
        return book
    }

    func save() throws {
        let value = [kSecValueData as String: try JSONEncoder().encode(self)]
        var status = SecItemUpdate(Self.key as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.key
            item[kSecValueData as String] = value[kSecValueData as String]
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AssistantError.keychain }
    }

    mutating func replace(_ account: ChatGPTAccount) throws {
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            guard accounts[index].subject == account.subject else { throw AssistantError.login }
            accounts[index] = account
        } else {
            accounts.append(account)
        }
        active = account.id
    }
}

// Credentials live only in this actor's operations and a dedicated local Keychain item.
actor ChatGPTAccess {
    static let shared = ChatGPTAccess()
    private var busy = false
    private let loadBook: @Sendable () throws -> AccountBook
    private let persistBook: @Sendable (AccountBook) throws -> Void
    private let revoke: @Sendable (String, String) async -> Bool

    init(load: @escaping @Sendable () throws -> AccountBook = { try AccountBook.load() },
         persist: @escaping @Sendable (AccountBook) throws -> Void = { try $0.save() },
         revoke: @escaping @Sendable (String, String) async -> Bool = { await ChatGPTAccess.revokeRemote(id: $0, refresh: $1) }) {
        loadBook = load
        persistBook = persist
        self.revoke = revoke
    }

    private let endpoint = URL(string: LoginAttempt.issuer + "/api/accounts/oauth/token")!

    struct Profile: Identifiable {
        let id, label: String
        let connected: Bool
    }

    func profiles() throws -> ([Profile], String) {
        let book = try loadBook()
        return (book.accounts.map { Profile(id: $0.id, label: $0.label, connected: $0.tokens != nil) }, book.active)
    }

    func signIn(id: String?) async throws {
        guard !busy else { throw AssistantError.login }
        busy = true
        defer { busy = false }
        var book = try loadBook()
        try persistBook(book)
        let previous = book.accounts.first { $0.id == id }
        if id != nil && previous == nil { throw AssistantError.login }
        let attempt = LoginAttempt(hostID: book.host, existing: previous)
        let grant = try await BrowserLogin().signIn(attempt)
        let post = AIHTTP.form(endpoint, ["client_id": grant.id, "grant_type": "authorization_code",
                                          "code": grant.code, "redirect_uri": grant.callback,
                                          "code_verifier": attempt.verifier, "resource": LoginAttempt.resource])
        let reply: ChatGPTAccount.TokenReply = try await AIHTTP.decode(post)
        let tokens = try reply.validated()
        let jwks = URL(string: LoginAttempt.issuer + "/.well-known/jwks.json")!
        let keys: OpenAIIdentity.Keys = try await AIHTTP.decode(URLRequest(url: jwks))
        let claims = try OpenAIIdentity.verify(tokens.idToken, client: grant.id, nonce: attempt.nonce, keys: keys)
        try Task.checkCancellation()
        try book.replace(ChatGPTAccount(id: grant.id, subject: claims.sub, email: claims.email ?? "", tokens: tokens))
        try persistBook(book)
    }

    func access(id: String) async throws -> String {
        try Task.checkCancellation()
        guard !busy else { throw AssistantError.login }
        busy = true
        defer { busy = false }
        var book = try loadBook()
        var account = try book.connected(id)
        guard var tokens = account.tokens else { throw AssistantError.expired }
        if tokens.expiry.timeIntervalSinceNow < 90 {
            let post = AIHTTP.form(endpoint, ["client_id": id, "grant_type": "refresh_token",
                                               "refresh_token": tokens.refresh, "resource": LoginAttempt.resource])
            let reply: ChatGPTAccount.TokenReply = try await AIHTTP.decode(post)
            tokens = try reply.validated(previous: tokens)
            account.tokens = tokens
            try book.replace(account)
            try persistBook(book)
        } else if book.active != id {
            book.active = id
            try persistBook(book)
        }
        return tokens.access
    }

    func signOut(id: String) async throws -> Bool {
        guard !busy else { throw AssistantError.login }
        busy = true
        defer { busy = false }
        var book = try loadBook()
        guard let index = book.accounts.firstIndex(where: { $0.id == id }),
              let refresh = book.accounts[index].tokens?.refresh else { throw AssistantError.expired }
        // Commit local sign-out before waiting for a remote service. A failed
        // Keychain write leaves the session explicit and does not start I/O.
        book.accounts[index].tokens = nil
        try persistBook(book)
        return await revoke(id, refresh)
    }

    static func revokeRemote(id: String, refresh: String) async -> Bool {
        struct Discovery: Decodable { let issuer: String; let revocation_endpoint: URL }
        let discovery = URL(string: LoginAttempt.issuer + "/.well-known/openid-configuration")!
        var revoked = false
        for step in 0...1 {
            do {
                if step > 0 { try await Task.sleep(for: .seconds(1)) }
                let info: Discovery = try await AIHTTP.decode(URLRequest(url: discovery))
                let url = info.revocation_endpoint
                guard info.issuer == LoginAttempt.issuer, url.scheme == "https",
                      url.host == "auth.openai.com", url.port == nil, url.user == nil else { break }
                let request = AIHTTP.form(url, ["client_id": id, "token": refresh, "token_type_hint": "refresh_token"])
                _ = try await AIHTTP.read(request)
                revoked = true
                break
            } catch { if Task.isCancelled { break } }
        }
        return revoked
    }
}
