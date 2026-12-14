import AppKit
import CryptoKit
import Network
import Security

enum AssistantError: String, LocalizedError {
    case login = "Couldn’t complete sign-in. Please try again."
    case callback = "The sign-in response was invalid or expired."
    case permission = "ChatGPT plan access was declined or unavailable."
    case keychain = "Can’t access Telemio’s login in Keychain."
    case expired = "Please sign in again to refresh ChatGPT access."
    case unavailable = "Couldn’t reach OpenAI. Check the connection and try again."
    case limit = "Request limit reached. Check your ChatGPT usage."
    case request = "OpenAI declined the request. Try another model or reasoning level."
    case response = "OpenAI didn’t return a complete answer."
    case citation = "The answer referred to evidence outside your selection. No reference was opened."
    case wording = "The model did not return verifiable wording for the selected turns and topic. Nothing was added."
    case context = "Select a shorter excerpt and a question to continue."
    var errorDescription: String? { rawValue }
}

extension Data {
    fileprivate var web64: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    fileprivate init?(web64: String) {
        let base = web64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))
    }
}

struct LoginAttempt {
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let dynamicClient = "dynamic_agent_client"
    static let permission = "chatgpt.tokens.use.direct"
    private static func random() -> String {
        Data((0..<32).map { _ in UInt8.random(in: 0...255) }).web64
    }
    let state = random()
    let nonce = random()
    let verifier = random()
    let hostID: String
    let existing: ChatGPTAccount?

    func authorization(_ callback: String) throws -> URL {
        var components = URLComponents(string: Self.issuer + "/api/accounts/authorize")!
        var fields = [
            "client_id": existing?.id ?? Self.dynamicClient,
            "response_type": "code", "redirect_uri": callback,
            "scope": "openid profile email offline_access resource.invoke " + Self.permission,
            "resource": Self.resource, "ext_agent_host_id": hostID,
            "state": state, "nonce": nonce, "code_challenge_method": "S256",
            "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).web64
        ]
        if let existing {
            fields["id_token_hint"] = existing.tokens?.idToken
        } else {
            fields["agent_name_hint"] = "Telemio"
        }
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw AssistantError.login }
        return url
    }

    struct Grant { let id, code, callback: String }

    func validate(_ request: String, port: UInt16) throws -> Grant {
        let header = request.components(separatedBy: "\r\n")
        let start = header[0].split(separator: " ")
        let hosts = header.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        guard hosts.count == 1, hosts[0].dropFirst(5).trimmingCharacters(in: .whitespaces) == "127.0.0.1:\(port)",
              start.count == 3, start[0] == "GET", start[1].hasPrefix("/auth/callback?"),
              let items = URLComponents(string: String(start[1]))?.queryItems,
              Set(items.map(\.name)).count == items.count else { throw AssistantError.callback }
        func field(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard field("state") == state else { throw AssistantError.callback }
        if field("error") != nil { throw AssistantError.permission }
        guard let code = field("code"), !code.isEmpty,
              let id = field("client_id") ?? existing?.id, !id.isEmpty, id != Self.dynamicClient,
              existing == nil || id == existing?.id else { throw AssistantError.callback }
        return Grant(id: id, code: code, callback: "http://127.0.0.1:\(port)/auth/callback")
    }
}

// All callbacks run on the main queue. The listener accepts IPv4 loopback only,
// lives for one authorization attempt, and never writes request URLs to logs.
@MainActor
final class BrowserLogin {
    private var listener: NWListener?
    private var active: [ObjectIdentifier: NWConnection] = [:]
    private var continuation: CheckedContinuation<LoginAttempt.Grant, Error>?
    private var timeout: Task<Void, Never>?

    func signIn(_ attempt: LoginAttempt) async throws -> LoginAttempt.Grant {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let server = try NWListener(using: parameters)
        listener = server
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                server.stateUpdateHandler = { [weak self] state in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        switch state {
                        case .ready:
                            guard let port = self.listener?.port?.rawValue,
                                  let url = try? attempt.authorization("http://127.0.0.1:\(port)/auth/callback"),
                                  NSWorkspace.shared.open(url) else {
                                self.finish(.failure(AssistantError.login))
                                return
                            }
                        case .failed: self.finish(.failure(AssistantError.login))
                        default: break
                        }
                    }
                }
                server.newConnectionHandler = { [weak self] connection in
                    MainActor.assumeIsolated {
                        guard let self, self.active.count < 8, self.continuation != nil else {
                            connection.cancel()
                            return
                        }
                        self.active[ObjectIdentifier(connection)] = connection
                        connection.start(queue: .main)
                        self.receive(connection, attempt, Data())
                    }
                }
                server.start(queue: .main)
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(180))
                    if !Task.isCancelled { self?.finish(.failure(AssistantError.callback)) }
                }
            }
        } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
    }

    private func receive(_ connection: NWConnection, _ attempt: LoginAttempt, _ partial: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let port = self.listener?.port?.rawValue else { connection.cancel(); return }
                let id = ObjectIdentifier(connection)
                let bytes = partial + (data ?? Data())
                guard error == nil, bytes.count <= 16384 else {
                    self.active.removeValue(forKey: id)?.cancel()
                    return
                }
                let request = String(decoding: bytes, as: UTF8.self)
                guard request.contains("\r\n\r\n") else {
                    if done { self.active.removeValue(forKey: id)?.cancel() }
                    else { self.receive(connection, attempt, bytes) }
                    return
                }
                self.active.removeValue(forKey: id)
                let result = Result { try attempt.validate(request, port: port) }
                let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nConnection: close\r\n\r\nReturn to Telemio to check sign-in."
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                if case .failure(AssistantError.callback) = result { return } // unrelated browser request
                self.finish(result)
            }
        }
    }

    private func finish(_ result: Result<LoginAttempt.Grant, Error>) {
        listener?.cancel()
        listener = nil
        active.values.forEach { $0.cancel() }
        active.removeAll()
        timeout?.cancel()
        continuation?.resume(with: result)
        continuation = nil
    }
}

enum OpenAIIdentity {
    struct Audience: Decodable {
        let clients: [String]

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let client = try? value.decode(String.self) { clients = [client] }
            else { clients = try value.decode([String].self) }
        }
    }

    struct Claims: Decodable {
        let iss, sub, nonce: String
        let aud: Audience
        let email, azp: String?
        let exp, iat: Double
        let nbf: Double?
    }
    struct Header: Decodable { let alg, kid: String }
    struct JWK: Decodable { let kty: String; let kid, use, alg, n, e: String? }
    struct Keys: Decodable { let keys: [JWK] }

    // Security expects a PKCS#1 RSAPublicKey sequence of two positive DER integers.
    static func publicKey(_ n: Data, _ e: Data) throws -> SecKey {
        func der(_ tag: UInt8, _ value: Data) -> Data {
            let size = value.count
            if size < 128 { return Data([tag, UInt8(size)]) + value }
            if size < 256 { return Data([tag, 0x81, UInt8(size)]) + value }
            return Data([tag, 0x82, UInt8(size >> 8), UInt8(size & 255)]) + value
        }
        func integer(_ value: Data) -> Data {
            der(2, value.first! >= 0x80 ? Data([0]) + value : value)
        }
        guard (256...1024).contains(n.count), (1...8).contains(e.count) else { throw AssistantError.login }
        let keyData = der(0x30, integer(n) + integer(e))
        let attributes = [kSecAttrKeyClass: kSecAttrKeyClassPublic, kSecAttrKeyType: kSecAttrKeyTypeRSA]
        guard let key = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, nil)
        else { throw AssistantError.login }
        return key
    }

    static func verify(_ token: String, client: String, nonce: String, keys: Keys,
                       now: Double = Date().timeIntervalSince1970) throws -> Claims {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let decoder = JSONDecoder()
        guard parts.count == 3, let header = Data(web64: parts[0]), let payload = Data(web64: parts[1]),
              let signature = Data(web64: parts[2]),
              let h = try? decoder.decode(Header.self, from: header), !h.kid.isEmpty, h.alg == "RS256"
        else { throw AssistantError.login }
        let matching = keys.keys.filter { $0.kid == h.kid }
        guard matching.count == 1, let jwk = matching.first, jwk.kty == "RSA",
              (jwk.use ?? "sig") == "sig", (jwk.alg ?? "RS256") == "RS256",
              let n = Data(web64: jwk.n ?? ""), let e = Data(web64: jwk.e ?? ""),
              SecKeyVerifySignature(try publicKey(n, e), .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((parts[0] + "." + parts[1]).utf8) as CFData, signature as CFData, nil),
              let identity = try? decoder.decode(Claims.self, from: payload),
              identity.iss == LoginAttempt.issuer, identity.nonce == nonce,
              identity.aud.clients.contains(client), (identity.azp ?? client) == client,
              identity.aud.clients.count == 1 || identity.azp == client, (identity.nbf ?? 0) <= now + 30,
              !identity.sub.isEmpty, identity.exp > now, identity.iat <= now + 30 else { throw AssistantError.login }
        return identity
    }
}
