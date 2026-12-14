import XCTest
@testable import Telemio

/// In-process services. All HTTP responses, clocks and account records in
/// this suite are fixtures. No listener, Keychain or provider is contacted.
final class PlanC4Tests: XCTestCase {
    private let turn = TranscriptLine(start: 2.25, end: 4.5, speaker: "Lee",
                                      text: "I'm frustrated about setup.")
    private let reply = #"{"suggestions":[{"id":"L1","label":"frustrated","quote":"I'm frustrated"}]}"#
    private let model = AssistantModel(slug: "fixture", display_name: "Fixture", visibility: "list",
                                       supported_reasoning_levels: [.init(effort: "high")])

    private func request(local: Bool = false, topic: String = "setup") throws -> AssistantApproval {
        let destination: AssistantApproval.Destination
        if local { destination = .local(try LocalModel(port: "8989", model: "fixture")) }
        else { destination = .chatGPT(account: "fixture", model: model, effort: "high") }
        return try AssistantApproval(.init([turn], through: 5, seconds: 0), signals: nil,
                                     question: "not a wording field", destination: destination, topic: topic)
    }

    private static func bytes(_ data: Data) -> AsyncStream<UInt8> {
        AsyncStream { stream in
            for byte in data { stream.yield(byte) }
            stream.finish()
        }
    }

    private static func stream(_ result: String) throws -> Data {
        let event = try JSONSerialization.data(withJSONObject: ["type": "response.output_text.delta", "delta": result])
        return Data(("data: " + String(decoding: event, as: UTF8.self) +
                     "\ndata: {\"type\":\"response.completed\"}\n").utf8)
    }

    func testBothModelServicesUseExactPreviewAndHoldStructuredStreamingUntilValidated() async throws {
        for local in [true, false] {
            let approval = try request(local: local)
            XCTAssertFalse(approval.preview.contains("not a wording field"))
            XCTAssertFalse(approval.preview.contains("measurements"))
            XCTAssertFalse(approval.headers.lowercased().contains("authorization"))
            let client = AssistantClient(access: { account in
                XCTAssertFalse(local)
                XCTAssertEqual(account, "fixture")
                return "synthetic"
            }, read: { [reply] request, loopback, update in
                XCTAssertEqual(loopback, local)
                XCTAssertEqual(request.url, approval.request.url)
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(request.httpBody)
                XCTAssertEqual(Data(approval.preview.utf8), body)
                let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(root["model"] as? String, "fixture")
                let messages = try XCTUnwrap(root[local ? "messages" : "input"] as? [[String: String]])
                let content = try XCTUnwrap(messages.last?["content"])
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
                XCTAssertEqual(Set(payload.keys), ["question", "topic", "excerpt"])
                XCTAssertEqual(payload["topic"] as? String, "setup")
                let rows = try XCTUnwrap(payload["excerpt"] as? [[String: Any]])
                XCTAssertEqual(rows.count, 1)
                XCTAssertEqual(rows.first?["id"] as? String, "L1")
                XCTAssertEqual(rows.first?["start"] as? Double, 2.25)
                if loopback {
                    XCTAssertNil(update)
                    XCTAssertTrue(LocalModel.permits(request))
                    let choice: [String: Any] = ["finish_reason": "stop", "message": ["content": reply]]
                    return try JSONSerialization.data(withJSONObject: ["choices": [choice]])
                }
                XCTAssertEqual((root["reasoning"] as? [String: String])?["effort"], "high")
                let response = try Self.stream(reply)
                return try await AIHTTP.consume(Self.bytes(response), status: 200,
                                                expected: Int64(response.count), stream: update)
            })
            let text = try await client.ask(approval) { _ in XCTFail("Raw model JSON reached the panel") }
            let matches = try approval.suggestions(text)
            XCTAssertEqual(matches.map(\.line), [turn])
            XCTAssertEqual(matches.first?.quote, "I'm frustrated")
            XCTAssertEqual(matches.first?.label, .frustrated)
        }
    }

    func testUnknownTurnsSignalsFabricatedQuotesAndUnsupportedTopicsFailClosed() throws {
        let plan = try request()
        for invalid in [
            "{}", "[]", reply + " trailing", String(reply.dropLast()),
            reply.replacingOccurrences(of: "L1", with: "L2"),
            reply.replacingOccurrences(of: "L1", with: "L01"),
            reply.replacingOccurrences(of: "L1", with: "S1"),
            reply.replacingOccurrences(of: "I'm frustrated", with: "I love this"),
            reply.replacingOccurrences(of: "frustrated", with: "deceptive"),
            #"{"suggestions":[{"id":"L1","label":"happy","quote":"setup","start":"2.0"}]}"#,
            #"{"suggestions":[{"id":"L1","label":"happy","quote":"setup"},{"id":"L1","label":"bored","quote":"setup"}]}"#,
            String(repeating: "x", count: 32_769)
        ] { XCTAssertThrowsError(try plan.validate(invalid)) }
        XCTAssertTrue(try plan.suggestions(#"{"suggestions":[]}"#).isEmpty)
        XCTAssertThrowsError(try request(topic: "shipping").validate(reply))
        XCTAssertThrowsError(try request(topic: " "))
        XCTAssertThrowsError(try request(topic: String(repeating: "x", count: 81)))
        let general = try AssistantApproval(plan.excerpt, signals: nil, question: "What changed?",
                                            destination: .local(LocalModel(port: "8080", model: "local")))
        for citation in ["[L1-L3]", "[l1]", "[T1]", "[L1", "L1]", "[S1]", "[L+1]", "[L1, L2]"] {
            XCTAssertThrowsError(try general.validate(citation))
        }
    }

    @MainActor
    func testPreviewAndConsentExpireTogetherAcrossRequestChanges() throws {
        let hidden = TranscriptLine(start: 0, end: 1, speaker: "Excluded", text: "private-marker")
        let excerpt = AssistantExcerpt([hidden, turn], through: 5, seconds: 0)
        let destination = AssistantApproval.Destination.chatGPT(account: "fixture", model: model, effort: "high")
        let selection = AssistantPanel.Selection(excerpt: excerpt, excluded: [0], cutoff: 5,
            signals: nil, question: "unused", destination: destination, topic: "setup")
        let preview = try XCTUnwrap(selection.draft)
        XCTAssertFalse(preview.preview.contains("private-marker"))
        XCTAssertFalse(selection.canSend(previewed: nil, approved: preview, busy: false))
        XCTAssertFalse(selection.canSend(previewed: preview, approved: nil, busy: false))
        XCTAssertFalse(selection.canSend(previewed: preview, approved: preview, busy: true))
        XCTAssertTrue(selection.canSend(previewed: preview, approved: preview, busy: false))
        var edited = selection
        edited.topic = "timing"
        XCTAssertFalse(edited.canSend(previewed: preview, approved: preview, busy: false))
        XCTAssertFalse(selection.canSend(previewed: try request(local: true), approved: preview, busy: false))
        XCTAssertEqual(try preview.suggestions(reply).first?.line, turn)
    }

    func testExplicitAcceptanceRechecksAnchorExpiryAndPriorReviewThenSupportsUndo() throws {
        let suggestion = try XCTUnwrap(request().suggestions(reply).first)
        var context = ReviewContext()
        XCTAssertFalse(context.dirty)
        let corrected = TranscriptLine(start: turn.start, end: turn.end, speaker: "Pat", text: turn.text)
        XCTAssertNil(suggestion.accepted(in: [corrected], through: 5, live: false, prior: context.review))
        XCTAssertNil(suggestion.accepted(in: [turn, turn], through: 5, live: false, prior: context.review))
        XCTAssertNil(suggestion.accepted(in: [turn], through: 4, live: false, prior: context.review))
        XCTAssertNil(suggestion.accepted(in: [turn], through: 35, live: true, prior: context.review))
        let event = try XCTUnwrap(suggestion.accepted(in: [turn], through: 5, live: true, prior: context.review))
        XCTAssertTrue(context.review.edits.isEmpty)
        XCTAssertEqual(event.evidence, .reviewer)
        XCTAssertEqual(event.decision, .accepted)
        XCTAssertEqual(event.anchor?.resolve(in: [turn]), turn)
        XCTAssertNil(event.track)
        XCTAssertEqual(event.topic, "setup")
        context.change { $0.edits.append(event) }
        XCTAssertNil(suggestion.accepted(in: [turn], through: 5, live: true, prior: context.review))
        let edited = ReactionTimeline.visible(suggestions: [], review: context.review, lines: [turn], through: 5)
        XCTAssertEqual(edited, [event])
        context.undoLast()
        XCTAssertTrue(context.review.edits.isEmpty)
    }

    @MainActor
    func testSessionAcceptsOnlyFromCurrentSheetAndNeverWritesToTranscript() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Fixture")
        session.lines = [turn]
        let mailbox = LiveMailbox()
        mailbox.send(.init(frame: .init(time: 5, faces: []), events: [], suggestion: nil, costMS: 1), aspect: 1)
        session.receive(try XCTUnwrap(mailbox.take()))
        let suggestion = try XCTUnwrap(request().suggestions(reply).first)
        let revision = session.transcriptRevision
        XCTAssertFalse(session.acceptAssistantWording(suggestion, revision: revision))
        session.choose(.assistant)
        XCTAssertFalse(session.canUndoReaction)
        XCTAssertTrue(session.acceptAssistantWording(suggestion, revision: revision))
        XCTAssertEqual(session.lines, [turn])
        XCTAssertTrue(session.canUndoReaction)
        XCTAssertFalse(session.acceptAssistantWording(suggestion, revision: revision))
        session.undoReaction()
        XCTAssertFalse(session.canUndoReaction)
        session.lines = [.init(start: turn.start, end: turn.end, speaker: "Corrected", text: turn.text)]
        XCTAssertFalse(session.acceptAssistantWording(suggestion, revision: revision))
        session.dismiss()
        session.stopLive()
        XCTAssertFalse(session.acceptAssistantWording(suggestion, revision: revision))
    }

    private final class ProfileStore: @unchecked Sendable {
        private let lock = NSLock()
        private var book = AccountBook()
        init() throws {
            let synthetic = ChatGPTAccount.Tokens(access: "fixture", refresh: "fixture", idToken: "fixture",
                                                scope: "fixture", expiry: .distantFuture)
            try book.replace(.init(id: "fixture", subject: "fixture", email: "", tokens: synthetic))
        }
        func read() -> AccountBook { lock.withLock { book } }
        func write(_ changed: AccountBook) { lock.withLock { book = changed } }
    }

    func testSignOutIsLocalFirstAndFailureCannotAuthorizeAnotherSend() async throws {
        let store = try ProfileStore()
        let service = ChatGPTAccess(load: { store.read() }, persist: { store.write($0) },
                                    revoke: { _, _ in
            XCTAssertNil(store.read().current?.tokens)
            return false
        })
        let remote = try await service.signOut(id: "fixture")
        XCTAssertFalse(remote)
        let profiles = try await service.profiles()
        XCTAssertEqual(profiles.0.first?.connected, false)
        let client = AssistantClient(access: { try await service.access(id: $0) }, read: { _, _, _ in
            XCTFail("A signed-out call reached transport")
            return Data()
        })
        do { _ = try await client.ask(request()) { _ in XCTFail() }; XCTFail() }
        catch AssistantError.expired {}

        let failing = try ProfileStore()
        let unavailable = ChatGPTAccess(load: { failing.read() }, persist: { _ in throw AssistantError.keychain },
                                        revoke: { _, _ in XCTFail("Revoked before local cleanup"); return true })
        do { _ = try await unavailable.signOut(id: "fixture"); XCTFail() }
        catch AssistantError.keychain {}
        XCTAssertNotNil(failing.read().current?.tokens)
    }

    func testTruncatedRateLimitedAndCancelledServicesPublishNothing() async throws {
        let data = try Self.stream(reply)
        let truncated = AssistantClient(access: { _ in "fixture" }, read: { _, _, update in
            try await AIHTTP.consume(Self.bytes(data), status: 200, expected: Int64(data.count + 1), stream: update)
        })
        do {
            _ = try await truncated.ask(request()) { _ in XCTFail() }
            XCTFail("Truncated provider response")
        } catch AssistantError.response {}
        let valid = Data(#"{"meetings":[]}"#.utf8)
        do {
            _ = try await MeetingsClient.metadata(Self.bytes(valid), expected: Int64(valid.count + 1))
            XCTFail("Truncated Meetings metadata")
        } catch MeetingsClient.Failure.invalid {}
        let limited = AssistantClient(access: { _ in "fixture" }, read: { _, _, update in
            try await AIHTTP.consume(Self.bytes(Data()), status: 429, stream: update)
        })
        do { _ = try await limited.ask(request()) { _ in XCTFail() }; XCTFail() }
        catch AssistantError.limit {}
        let plan = try request(local: true)
        let started = expectation(description: "Awaiting local reply")
        let delayed = AssistantClient(access: { _ in XCTFail(); return "" }, read: { _, local, _ in
            XCTAssertTrue(local)
            started.fulfill()
            try await Task.sleep(for: .seconds(4))
            return Data()
        })
        let work = Task { try await delayed.ask(plan) { _ in XCTFail() } }
        await fulfillment(of: [started], timeout: 2)
        work.cancel()
        do { _ = try await work.value; XCTFail() }
        catch is CancellationError {}
        XCTAssertThrowsError(try LocalModel.answer(Data(repeating: 32, count: 8_388_609)))
    }

    private func meetings(download: URL, invalidTime: Bool = false) -> MeetingsClient {
        MeetingsClient(baseURL: "http://localhost:8999", fetch: { url in
            XCTAssertEqual(url.host, "127.0.0.1")
            XCTAssertNil(url.query)
            switch url.path {
            case "/api/library":
                return Data(#"{"meetings":[{"id":"test","title":"Call","date":"","has":{"video":true,"transcript":true}}]}"#.utf8)
            case "/api/meetings/test":
                return Data("""
                {"title":"Call","videos":[{"fileId":"movie","name":"test.mp4","size":3,"playable":true,
                "isDefault":true,"offset":2,"transcriptId":"cue"}],"transcripts":[{"id":"cue","timeBase":"offset","offset":1}]}
                """.utf8)
            case "/api/transcripts/cue":
                let end = invalidTime ? 2.0 : 3.75
                return Data("{\"timeBase\":\"offset\",\"segments\":[{\"s\":2.25,\"e\":\(end),\"t\":\"Setup\",\"sp\":\"Lee\"}]}".utf8)
            default: XCTFail("Unexpected read"); throw MeetingsClient.Failure.invalid
            }
        }, download: { url in
            XCTAssertFalse(invalidTime)
            XCTAssertEqual(url.absoluteString, "http://127.0.0.1:8999/media/movie")
            return download
        })
    }

    func testMeetingsTimingAndFailedCleanupPreserveUnknownFiles() async throws {
        let files = FileManager.default
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: dir) }
        let temp = dir.appending(path: "fixture.mp4")
        try Data([1, 2, 3]).write(to: temp)
        let client = meetings(download: temp)
        let listed = try await client.list()
        XCTAssertEqual(listed.map(\.id), ["test"])
        do { _ = try await meetings(download: temp, invalidTime: true).recording(id: "test"); XCTFail() }
        catch MeetingsClient.Failure.timeBase {}
        do { _ = try await meetings(download: dir).recording(id: "test"); XCTFail() }
        catch MeetingsClient.Failure.cleanup {}
        XCTAssertTrue(files.fileExists(atPath: temp.path))
        let source = try await client.recording(id: "test")
        let other = source.url.deletingLastPathComponent().appending(path: "unrelated")
        defer { try? files.removeItem(at: other); MeetingsClient.cleanup(source) }
        XCTAssertEqual(source.transcript, [.init(start: 1.25, end: 2.75, speaker: "Lee", text: "Setup")])
        try Data([9]).write(to: other)
        XCTAssertFalse(MeetingsClient.cleanup(source))
        XCTAssertEqual(try Data(contentsOf: other), Data([9]))
        try files.removeItem(at: other)
        XCTAssertTrue(MeetingsClient.cleanup(source))
        XCTAssertFalse(files.fileExists(atPath: source.url.path))
    }

    func testMeetingsCancellationBeforeMetadataCompletesNeverDownloads() async throws {
        let started = expectation(description: "Fetching detail")
        let service = MeetingsClient(fetch: { _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(4))
            return Data()
        }, download: { _ in XCTFail(); throw MeetingsClient.Failure.invalid })
        let task = Task { try await service.recording(id: "test") }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail() }
        catch is CancellationError {}
    }
}
