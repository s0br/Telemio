import XCTest
@testable import Telemio

/// Scripted bytes stay in memory. No listener, network, browser, account or Keychain access.
final class ProviderFixtureTests: XCTestCase {
    private let model = AssistantModel(slug: "fixture", display_name: "Fixture", visibility: "list",
                                       supported_reasoning_levels: [.init(effort: "medium")])
    private let caption = TranscriptLine(start: 2.5, end: 4, speaker: "A", text: "Yes, that works.")
    private let other = TranscriptLine(start: 4, end: 6, speaker: "B", text: "excluded")
    private var excerpt: AssistantExcerpt { AssistantExcerpt([caption, other], through: 4, seconds: 30) }
    private var destination: AssistantApproval.Destination { .chatGPT(account: "fixture", model: model, effort: "medium") }
    private var signals: AssistantSignals? {
        AssistantSignals(lines: [caption], completeSelection: true,
                         events: [.init(track: 1, start: 3, end: 3.5, label: "Blink", change: 3)],
                         voice: [], milestones: [], through: 4, seconds: 30, live: false)
    }
    private func approval(_ target: AssistantApproval.Destination, question: String = "When?") throws -> AssistantApproval {
        try AssistantApproval(excerpt, signals: signals, question: question, destination: target)
    }
    private func bytes(_ text: String) -> AsyncStream<UInt8> {
        AsyncStream { c in
            for byte in text.utf8 { c.yield(byte) }
            c.finish()
        }
    }

    func testProviderApprovalIsBoundToExactBodyAccountAndEndpoint() throws {
        let chat = try approval(destination)
        XCTAssertTrue(chat.matches(try approval(destination)))
        XCTAssertFalse(chat.matches(try approval(destination, question: "Different")))
        XCTAssertFalse(chat.matches(try approval(.chatGPT(account: "other", model: model, effort: "medium"))))
        XCTAssertFalse(chat.matches(try approval(.chatGPT(account: "fixture", model: model, effort: ""))))
        XCTAssertFalse(chat.matches(try AssistantApproval(excerpt, signals: nil, question: "When?", destination: destination)))
        let local = try approval(.local(LocalModel(port: "8040", model: "alias")))
        XCTAssertFalse(local.matches(try approval(.local(LocalModel(port: "8041", model: "alias")))))
        XCTAssertFalse(local.matches(try approval(.local(LocalModel(port: "8040", model: "new")))))
        XCTAssertFalse(chat.matches(local))
        XCTAssertThrowsError(try approval(.chatGPT(account: "", model: model, effort: "")))
        XCTAssertThrowsError(try approval(.chatGPT(account: "fixture", model: model, effort: "max")))
        for target in [chat, local] {
            XCTAssertFalse(target.preview.contains("excluded"))
            XCTAssertTrue(target.preview.contains("Yes, that works."))
            XCTAssertTrue(target.preview.contains("Blink"))
            XCTAssertNil(target.request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(Data(target.preview.utf8), target.request.httpBody)
            try target.validate("At [L1] and [S1].")
            for bad in ["[L0]", "[S2]", "[L2]", "[L01]", "[S12345678901234567890123]"] {
                XCTAssertThrowsError(try target.validate(bad))
            }
        }
        let row = try XCTUnwrap(chat.signals?.rows.first)
        XCTAssertEqual(row.time, 3)
        XCTAssertEqual(row.end, 3.5)
    }

    func testChatGPTFixtureDiscoveryAndStream() async throws {
        let plan = try approval(destination)
        let catalog = #"{"models":[{"slug":"other","display_name":"Other","visibility":"hidden"},{"slug":"fixture","display_name":"Fixture","visibility":"list","supported_reasoning_levels":["medium","weird"]}]}"#
        let stream = """
        data: {"type":"response.output_text.delta","delta":"At [L1]"}

        data: {"type":"response.output_text.delta","delta":" and [S1]"}
        data: {"type":"response.completed"}
        """
        let client = AssistantClient(access: { id in
            XCTAssertEqual(id, "fixture")
            return "synthetic"
        }, read: { [self] request, local, update in
            XCTAssertFalse(local)
            switch request.url?.path {
            case "/v1/models":
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertNil(request.httpBody)
                return try await AIHTTP.consume(bytes(catalog), status: 200)
            case "/v1/responses":
                XCTAssertEqual(request.httpBody, Data(plan.preview.utf8))
                XCTAssertEqual(request.httpMethod, "POST")
                return try await AIHTTP.consume(bytes(stream), status: 200, stream: update)
            default: XCTFail("Unexpected route"); throw AssistantError.request
            }
        })
        let catalogResult = try await client.models(id: "fixture")
        XCTAssertEqual(catalogResult.map(\.id), ["fixture"])
        XCTAssertEqual(catalogResult.first?.efforts, ["medium"])
        let answer = try await client.ask(plan) { _ in }
        XCTAssertEqual(answer, "At [L1] and [S1]")
    }

    func testLocalFixtureHasNoRemoteFallbackOrAccess() async throws {
        let plan = try approval(.local(LocalModel(port: "8001", model: "test")))
        let client = AssistantClient(access: { _ in XCTFail("Read an account"); throw AssistantError.expired },
            read: { [self] request, local, update in
                XCTAssertTrue(local)
                XCTAssertTrue(LocalModel.permits(request))
                XCTAssertEqual(request.httpBody, Data(plan.preview.utf8))
                XCTAssertNil(update)
                return try await AIHTTP.consume(bytes(#"{"choices":[{"message":{"content":"At [S1]"},"finish_reason":"stop"}]}"#), status: 200)
            })
        let answer = try await client.ask(plan) { _ in }
        XCTAssertEqual(answer, "At [S1]")
        for (status, reason) in [(429, LocalModel.Failure.rejected), (503, .offline), (404, .rejected)] {
            let failed = AssistantClient(access: client.access, read: { [self] _, local, _ in
                XCTAssertTrue(local)
                return try await AIHTTP.consume(bytes(""), status: status)
            })
            do { _ = try await failed.ask(plan) { _ in }; XCTFail() }
            catch { XCTAssertEqual(error as? LocalModel.Failure, reason) }
        }
    }

    func testSignedOutUnavailableAndDuplicateModels() async throws {
        let book = AccountBook()
        let client = AssistantClient(access: { try book.connected($0).id },
                                     read: { _, _, _ in XCTFail("Unexpected dispatch"); return Data() })
        do { _ = try await client.ask(approval(destination)) { _ in }; XCTFail() }
        catch { XCTAssertEqual(error as? AssistantError, .expired) }
        let item = #"{"slug":"f","display_name":"F","visibility":"list"}"#
        for body in ["{}", #"{"models":[]}"#, "{\"models\":[\(item),\(item)]}"] {
            let failed = AssistantClient(access: { _ in "fixture" }, read: { _,_,_ in Data(body.utf8) })
            do { _ = try await failed.models(id: "fixture"); XCTFail() }
            catch { XCTAssertTrue((error as? AssistantError) == .response || (error as? AssistantError) == .permission) }
        }
    }

    func testInterruptedOversizedAndInvalidReferences() async throws {
        let delta = #"data: {"type":"response.output_text.delta","delta":"[L3]"}"#
        let complete = #"data: {"type":"response.completed"}"#
        for (body, status, expected, failure) in [
            (delta, 200, -1, AssistantError.response),
            (delta + "\n" + #"data: {"type":"response.completed","response":{"status":"incomplete"}}"#, 200, -1, .response),
            ("data: malformed", 200, -1, .response),
            ("", 429, -1, .limit), ("", 401, -1, .expired), ("", 500, -1, .unavailable),
            ("", 200, 8_388_609, .response), (delta + "\n" + complete, 200, -1, .citation)
        ] {
            let client = AssistantClient(access: { _ in "fixture" }, read: { [self] _, _, update in
                try await AIHTTP.consume(bytes(body), status: status, expected: Int64(expected), stream: update)
            })
            do { _ = try await client.ask(approval(destination)) { _ in XCTFail("Unapproved reference streamed") }; XCTFail() }
            catch { XCTAssertEqual(error as? AssistantError, failure) }
        }
    }

    func testCancellationDuringSlowRead() async throws {
        let plan = try approval(destination)
        let started = expectation(description: "Response started")
        let client = AssistantClient(access: { _ in "synthetic" }, read: { _, _, _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(5))
            return Data()
        })
        let work = Task { try await client.ask(plan) { _ in XCTFail("Unexpected update") } }
        await fulfillment(of: [started], timeout: 2)
        work.cancel()
        do { _ = try await work.value; XCTFail() } catch is CancellationError {}
    }
}
