import XCTest
@testable import Telemio

/// Exercise the panel's real consent rules and the transport's response boundary
/// with memory-only fixtures. No sockets, credentials or views are needed.
final class IntegrationCoverageTests: XCTestCase {
    @MainActor
    func testPanelSelectionRedactsAndReindexesBeforeApproval() throws {
        typealias Selection = AssistantPanel.Selection
        let model = AssistantModel(slug: "fixture", display_name: "Test", visibility: "list",
                                   supported_reasoning_levels: [.init(effort: "medium")])
        func target(local: Bool, port: String = "8020", connected: Bool = true) -> AssistantApproval.Destination? {
            Selection.resolve(local: local, port: port, alias: "fixture",
                              profile: .init(id: "test-account", label: "Fixture", connected: connected),
                              model: model, effort: "medium")
        }
        let lines = [TranscriptLine(start: 0, end: 1, speaker: "A", text: "private-marker"),
                     TranscriptLine(start: 1, end: 2, speaker: "B", text: "approved-marker"),
                     TranscriptLine(start: 2, end: 3, speaker: "C", text: "future-marker")]
        let excerpt = AssistantExcerpt(lines, through: 2, seconds: 120)
        func selection(_ destination: AssistantApproval.Destination?, excluded: Set<Int> = [0],
                       question: String = "Summarize.", signals: AssistantSignals? = nil) -> Selection {
            Selection(excerpt: excerpt, excluded: excluded, cutoff: 2, signals: signals,
                      question: question, destination: destination)
        }
        let local = target(local: true, connected: false)
        let chosen = selection(local)
        XCTAssertEqual(chosen.label, "1 line")
        let approval = try XCTUnwrap(chosen.draft)
        XCTAssertEqual(approval.excerpt.lines, [lines[1]])
        XCTAssertTrue(approval.preview.contains("approved-marker"))
        XCTAssertFalse(approval.preview.contains("private-marker"))
        XCTAssertFalse(approval.preview.contains("future-marker"))
        try approval.validate("One reference [L1]")
        XCTAssertThrowsError(try approval.validate("[L2]"))
        XCTAssertFalse(chosen.canSend(approved: nil, busy: false))
        XCTAssertTrue(chosen.canSend(approved: approval, busy: false))
        XCTAssertFalse(chosen.canSend(approved: approval, busy: true))
        let remote = selection(target(local: false))
        XCTAssertEqual(try XCTUnwrap(remote.draft).account, "test-account")
        XCTAssertFalse(remote.canSend(approved: approval, busy: false))
        XCTAssertFalse(selection(local, question: "Other").canSend(approved: approval, busy: false))
        XCTAssertEqual(selection(local, excluded: []).label, "2 lines")
        XCTAssertFalse(selection(local, excluded: []).canSend(approved: approval, busy: false))
        XCTAssertNil(selection(target(local: true, port: "0")).draft)
        XCTAssertNil(selection(target(local: false, connected: false)).draft)
        XCTAssertNil(selection(local, question: "   ").draft)
        XCTAssertNil(selection(local, excluded: [0, 1]).draft)
        let signals = try XCTUnwrap(AssistantSignals(lines: [], completeSelection: false,
            events: [.init(track: 1, start: 1, end: 1.2, label: "Blink", change: 3)],
            voice: [], milestones: [], through: 2, seconds: 30, live: false))
        let onlySignals = selection(local, excluded: [0, 1], signals: signals)
        XCTAssertTrue(onlySignals.label.contains("signals"))
        let measured = try XCTUnwrap(onlySignals.draft)
        XCTAssertTrue(measured.excerpt.lines.isEmpty)
        try measured.validate("Movement [S1]")
        XCTAssertThrowsError(try measured.validate("[L1]"))
        XCTAssertFalse(chosen.canSend(approved: measured, busy: false))
    }

    @MainActor
    func testProviderFailuresUseFixedMessagesEvenWhenUnderlyingErrorsContainText() async throws {
        let untrusted = NSError(domain: "fixture", code: 7, userInfo: [NSLocalizedDescriptionKey: "private-marker"])
        XCTAssertEqual(AssistantPanel.failureMessage(untrusted, local: true), LocalModel.Failure.offline.localizedDescription)
        XCTAssertEqual(AssistantPanel.failureMessage(untrusted, local: false), AssistantError.unavailable.localizedDescription)
        XCTAssertEqual(AssistantPanel.failureMessage(LocalModel.Failure.setup, local: true),
                       LocalModel.Failure.setup.localizedDescription)
        for error in [AssistantError.context, .citation] {
            XCTAssertEqual(AssistantPanel.failureMessage(error, local: true), error.localizedDescription)
        }
        let cancellations: [Error] = [CancellationError(), URLError(.cancelled)]
        for error in cancellations {
            do { _ = try await LocalModel.complete { throw error }; XCTFail("Cancellation lost") }
            catch is CancellationError {}
        }
        do { _ = try await LocalModel.complete { throw AssistantError.response }; XCTFail() }
        catch LocalModel.Failure.incomplete {}
        do { _ = try await LocalModel.complete { throw untrusted }; XCTFail() }
        catch LocalModel.Failure.offline {}
    }

    func testInMemoryProfileReplacementCannotRebindSelectedIdentity() throws {
        var profiles = AccountBook()
        let original = ChatGPTAccount(id: "synthetic-123456", subject: "fixture-A", email: "", tokens: nil)
        try profiles.replace(original)
        XCTAssertEqual(profiles.current?.label, "ChatGPT · 123456")
        XCTAssertThrowsError(try profiles.connected(original.id))
        let different = ChatGPTAccount(id: original.id, subject: "fixture-B", email: "", tokens: nil)
        XCTAssertThrowsError(try profiles.replace(different))
        XCTAssertEqual(profiles.current?.subject, original.subject)
        let updated = ChatGPTAccount(id: original.id, subject: original.subject,
                                     email: "fixture@example.invalid", tokens: nil)
        try profiles.replace(updated)
        XCTAssertEqual(profiles.current?.email, updated.email)
        XCTAssertEqual(profiles.accounts.count, 1)
    }

    func testMeetingFailuresPresentOnlyFixedRecoveryMessages() {
        let cases: [(MeetingsClient.Failure, String)] = [
            (.address, "local Meetings address"), (.unavailable, "local server"),
            (.response(403), "403"), (.invalid, "Unexpected Meetings response"),
            (.noVideo, "No playable video"), (.tooLarge, "8 GiB"),
            (.oversizedMetadata, "too much metadata"), (.timeBase, "time base")
        ]
        for (failure, detail) in cases {
            XCTAssertTrue(failure.localizedDescription.contains(detail))
        }
    }

    func testMeetingsMetadataUsesIsolatedConfigurationAndChecksStatusBeforeDecoding() async throws {
        typealias Transport = MeetingsClient.Transport
        let config = Transport.configuration()
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.timeoutIntervalForRequest, 15)
        for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"] {
            XCTAssertEqual(config.connectionProxyDictionary?[key] as? Bool, false)
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8797/api/library"))
        func response(_ code: Int, size: Int = 2) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1",
                                          headerFields: ["Content-Length": String(size)]))
        }
        func bytes() -> AsyncStream<UInt8> {
            AsyncStream { c in c.yield(123); c.yield(125); c.finish() }
        }
        let ok = try await Transport.readMetadata(bytes(), response: response(200))
        XCTAssertEqual(ok, Data("{}".utf8))
        for status in [301, 401, 429, 503] {
            do { _ = try await Transport.readMetadata(bytes(), response: response(status)); XCTFail("Accepted HTTP \(status)") }
            catch MeetingsClient.Failure.response(let code) {
                XCTAssertEqual(code, status)
                XCTAssertTrue(MeetingsClient.Failure.response(code).localizedDescription.contains(String(status)))
            }
        }
        let other = URLResponse(url: url, mimeType: nil, expectedContentLength: 2, textEncodingName: nil)
        do { _ = try await Transport.readMetadata(bytes(), response: other); XCTFail() }
        catch MeetingsClient.Failure.invalid {}
        do {
            _ = try await Transport.readMetadata(bytes(), response: response(200, size: MeetingsClient.metadataLimit + 1))
            XCTFail("Accepted oversized response")
        } catch MeetingsClient.Failure.oversizedMetadata {}
    }

    func testRejectsMalformedStreamDeltaAndLocalRequestBeforeAnyIO() async throws {
        var parser = AssistantStream()
        XCTAssertThrowsError(try parser.take(#"data: {"type":"response.output_text.delta","delta":3}"#))
        XCTAssertTrue(parser.text.isEmpty)
        let url = try XCTUnwrap(URL(string: "file:///unapproved"))
        do { _ = try await AIHTTP.read(URLRequest(url: url), local: true); XCTFail() }
        catch LocalModel.Failure.setup {}
    }
}
