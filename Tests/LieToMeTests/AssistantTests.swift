import XCTest
import CryptoKit
@testable import LieToMe

final class AssistantTests: XCTestCase {
    let model = AssistantModel(slug: "example", display_name: "Example", visibility: "list",
                               supported_reasoning_levels: [.init(effort: "medium"), .init(effort: "low")])

    func testBoundedTranscriptAndExactRequest() throws {
        let older = TranscriptLine(start: 0, end: 2, speaker: "A", text: "old")
        let current = TranscriptLine(start: 29, end: 30, speaker: "B", text: "A quote")
        let ongoing = TranscriptLine(start: 28, end: 31, speaker: "C", text: "hidden")
        let broken = TranscriptLine(start: .nan, end: 29, speaker: "D", text: "missing")
        let excerpt = AssistantExcerpt([ongoing, current, older, broken], through: 30, seconds: 10)
        XCTAssertEqual(excerpt.lines, [current])
        XCTAssertEqual(excerpt.citations("See [L1] [L1] [L2] [L0] [L100000]."), [0])
        XCTAssertThrowsError(try excerpt.request(model: model, effort: "high", question: "topic"))
        XCTAssertThrowsError(try excerpt.request(model: model, effort: "", question: "  "))
        let request = try excerpt.request(model: model, effort: "medium", question: "topic")
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertNil(body["tools"])
        XCTAssertEqual((body["reasoning"] as? [String: String])?["effort"], "medium")
        let json = try XCTUnwrap((body["input"] as? [[String:String]])?.first?["content"])
        XCTAssertTrue(json.contains("A quote"))
        XCTAssertFalse(json.contains("hidden"))
        XCTAssertFalse(json.contains("old"))
    }

    func testLongSelectionAndTextCaps() throws {
        let lines = (0..<400).map { i in
            TranscriptLine(start: Double(i), end: Double(i + 1), speaker: "A", text: "\(i)")
        }
        let excerpt = AssistantExcerpt(lines, through: 400, seconds: 0)
        XCTAssertTrue(excerpt.clipped)
        XCTAssertEqual(excerpt.lines, Array(lines.suffix(300)))
        XCTAssertTrue(AssistantExcerpt(lines, through: .nan, seconds: 0).lines.isEmpty)
        let huge = TranscriptLine(start: 0, end: 1, speaker: "A", text: String(repeating: "x", count: 48001))
        let limited = AssistantExcerpt([huge], through: 2, seconds: 0)
        XCTAssertTrue(limited.clipped)
        XCTAssertTrue(limited.lines.isEmpty)
        XCTAssertThrowsError(try excerpt.request(model: model, effort: "", question: String(repeating: "a", count: 4097)))
    }

    func testStreamingRequiresCompletionAndRejectsFailures() throws {
        var parser = AssistantStream()
        try parser.take("event: response.output_text.delta")
        try parser.take(#"data: {"type":"other.event","delta":{"value":"ignore"}}"#)
        try parser.take(#"data: {"type":"response.output_text.delta","delta":"Yes "}"#)
        try parser.take(#"data: {"type":"response.output_text.delta","delta":"[L1]"}"#)
        try parser.take("data: [DONE]")
        XCTAssertThrowsError(try parser.result())
        try parser.take(#"data: {"type":"response.completed"}"#)
        XCTAssertEqual(try parser.result(), "Yes [L1]")
        var bad = AssistantStream()
        XCTAssertThrowsError(try bad.take(#"data: {"type":"response.failed"}"#))
        XCTAssertThrowsError(try bad.take("data: malformed"))
        XCTAssertThrowsError(try bad.take(#"data: {"type":"response.incomplete"}"#))
    }

    func testAccountModelTuningAndFormEscaping() throws {
        let payload = Data(#"{"slug":"example","display_name":"Example","visibility":"list","supported_reasoning_levels":[{"effort":"high"},"medium","custom"]}"#.utf8)
        let available = try JSONDecoder().decode(AssistantModel.self, from: payload)
        XCTAssertEqual(available.efforts, ["medium", "high"])
        let form = AIHTTP.form(URL(fileURLWithPath: "/unused"), ["code": "a+b&=c"])
        XCTAssertEqual(String(decoding: try XCTUnwrap(form.httpBody), as: UTF8.self), "code=a%2Bb%26%3Dc")
        let audience = try JSONDecoder().decode(OpenAIIdentity.Audience.self, from: Data(#"["sample"]"#.utf8))
        XCTAssertEqual(audience.clients, ["sample"])
    }

    func testLoginRoundTripAndCallbackValidation() throws {
        let attempt = LoginAttempt(hostID: "urn:uuid:" + UUID().uuidString, existing: nil)
        let url = try attempt.authorization("http://127.0.0.1:54321/auth/callback")
        XCTAssertEqual(url.host, "auth.openai.com")
        let fields = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(fields.first { $0.name == "client_id" }?.value, "dynamic_agent_client")
        XCTAssertEqual(fields.first { $0.name == "code_challenge" }?.value, b64(Data(SHA256.hash(data: Data(attempt.verifier.utf8)))))
        XCTAssertFalse(url.absoluteString.contains(attempt.verifier))
        func validate(_ params: String, _ port: UInt16 = 54321) throws -> LoginAttempt.Grant {
            try attempt.validate("GET /auth/callback?\(params) HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n", port: port)
        }
        let valid = "code=sample&client_id=issued&state=\(attempt.state)"
        XCTAssertEqual(try validate(valid).id, "issued")
        XCTAssertThrowsError(try validate(valid, 43210))
        XCTAssertThrowsError(try validate(valid + "&state=other"))
        XCTAssertThrowsError(try validate("code=sample&state=\(attempt.state)"))
        XCTAssertThrowsError(try validate("code=sample&state=bad&client_id=issued"))
        XCTAssertThrowsError(try validate("error=access_denied&state=\(attempt.state)")) { error in
            XCTAssertEqual(error as? AssistantError, .permission)
        }
    }

    func testSeparateClientBindingsAndScopes() throws {
        let first = ChatGPTAccount(id: "one", subject: "a", email: "example@example.org", tokens: nil)
        let second = ChatGPTAccount(id: "two", subject: "a", email: first.email, tokens: nil)
        var book = AccountBook()
        try book.replace(first)
        try book.replace(second)
        XCTAssertEqual(book.accounts.count, 2)
        XCTAssertThrowsError(try book.replace(ChatGPTAccount(id: "one", subject: "b", email: first.email, tokens: nil)))
        let returning = LoginAttempt(hostID: book.host, existing: first)
        let url = try returning.authorization("http://127.0.0.1:54321/auth/callback")
        XCTAssertTrue(url.absoluteString.contains("client_id=one"))
        XCTAssertFalse(url.absoluteString.contains("agent_name_hint"))
        let callback = "GET /auth/callback?code=sample&state=\(returning.state)&client_id=two HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n"
        XCTAssertThrowsError(try returning.validate(callback, port: 54321))
        let denied = ChatGPTAccount.TokenReply(access_token: "a", token_type: "Bearer", expires_in: 3600,
                                                scope: "openid email", refresh_token: "b", id_token: "c")
        XCTAssertThrowsError(try denied.validated())
        let refreshed = ChatGPTAccount.TokenReply(access_token: "a", token_type: "bearer", expires_in: 3600,
                                                   scope: nil, refresh_token: "next", id_token: nil)
        let old = ChatGPTAccount.Tokens(access: "a", refresh: "prior", idToken: "c",
                                        scope: "openid chatgpt.tokens.use.direct", expiry: Date())
        XCTAssertEqual(try refreshed.validated(previous: old).refresh, "next")
    }

    private func b64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
    }

    func testOIDCProofAndClaimChecksWithSignedFixture() throws {
        // Generated once using an ephemeral RSA key. The fixture contains only a public modulus
        // and a signature for the synthetic header and payload below. No login or Keychain access.
        let modulus = "rm-RRknc5H8AlZJ4Id-axBstJ8axnUEnFCMI8Idg6Xccfh4NOdjvuUWELWP18HnVxvnTTjBul8w0SJ31DT7KRssb2OjRPqFkutQggwpfWH1I6SsKRVJsfimrWS_hIg5ZzW5FWq6ssJlEKG5b2fcMns_S7gSL-6uoa2G2zucnZlUwyFK2lNWXkwKGPRfBYrbMGYcWv7YoqMZ5jDWlxZmY5xfND64isXl75QXjG51wdyeRAp8xhDfPS94ANwz-LBV7yCG9WijXwZZWTxUssyrsWOlvfCp9Kq3GkDQQxqSTa8ufSwdhl9EtpxoB3o61S4qigMHP2tr7RX-WujnDPM-wVQ"
        let signature = "mue94YgnyVji64GPDFuGpDgn62A-79NhyGBbFt5jnFaL7vFwU4YGZjaxBDC6UoT031yatfsYkRXgxEvihOUC_y9ywmtMAN5hbD_vH-C2tOJnO3hSFTL2Wef3EOVj1o5iV1n8Ui75yEw9PsLghnhDdE0KI_90GiMGCQpFgXqrqA8IYM3IuFEZYsEMD7qMzgSNp3noOhNQYLtnMOIsY3FJV2ma5yd9MPSSLe6jsoK2eqQcGeIa2UmKzslBx6gpfWyxlFKma1uRhmLhDslz1fdcVKbyzTk0VzC1H2hWLPkFTV9txPJKBpMKR6yyTKHzy4CMrdJRl5OwkqptoxHIgsLiWg"
        let jwk = OpenAIIdentity.JWK(kty: "RSA", kid: "fixture", use: "sig", alg: "RS256",
                                     n: modulus, e: "AQAB")
        let keys = OpenAIIdentity.Keys(keys: [jwk])
        let header = b64(Data(#"{"alg":"RS256","kid":"fixture"}"#.utf8))
        let payload = b64(Data(#"{"iss":"https://auth.openai.com","sub":"subject","aud":"client","iat":50,"exp":200,"nonce":"abc"}"#.utf8))
        let input = header + "." + payload
        let token = input + "." + signature
        XCTAssertEqual(try OpenAIIdentity.verify(token, client: "client", nonce: "abc", keys: keys, now: 100).sub, "subject")
        XCTAssertThrowsError(try OpenAIIdentity.verify(token, client: "client", nonce: "other", keys: keys, now: 100))
        XCTAssertThrowsError(try OpenAIIdentity.verify(token, client: "other", nonce: "abc", keys: keys, now: 100))
        XCTAssertThrowsError(try OpenAIIdentity.verify(token, client: "client", nonce: "abc", keys: keys, now: 201))
        XCTAssertThrowsError(try OpenAIIdentity.verify(input + ".AA", client: "client", nonce: "abc", keys: keys, now: 100))
    }
}
