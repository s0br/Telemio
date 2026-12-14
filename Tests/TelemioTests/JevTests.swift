import Foundation
import XCTest
@testable import Telemio

/// No real credential, Keychain, network or meeting fixture is used.
final class JevTests: XCTestCase {
    private let rows = [
        TranscriptLine(start: 1, end: 2, speaker: "PrivateSpeaker", text: "Previous words"),
        TranscriptLine(start: 3, end: 5, speaker: "OtherName", text: "I am concerned about the budget."),
        TranscriptLine(start: 6, end: 8, speaker: "PrivateSpeaker", text: "Future words")
    ]
    private let source = UUID()
    private func review(_ index: Int = 1, context: Bool = false, reaction: Bool = false) throws -> JevReview {
        try JevReview(lines: rows, index: index, context: context, reaction: reaction)
    }

    private func reply(_ review: JevReview, probability: Double = 0.96, tokens: Int = 214,
                       invalid: String? = nil) throws -> Data {
        var answers: [String: Any] = [:]
        for (id, question) in review.questions {
            let pick = ["move":"price", "topic":"pricing", "reaction":"concerned"][id]!
            var values = question.criteria.mapValues { _ in (1 - probability) / Double(question.criteria.count - 1) }
            values[pick] = probability
            if invalid == "sum" { values[pick] = 0.001 }
            if invalid == "missing" && id == "move" { continue }
            answers[id] = ["type":"choice", "choice":invalid == "label" ? "made up" : pick,
                           "confidence": 0.91, "probabilities":values] as [String: Any]
        }
        return try JSONSerialization.data(withJSONObject: [
            "model":"jev-fixture","answers":answers,"usage":["input_tokens":tokens,"output_tokens":19]
        ])
    }

    private func ledger() -> JevLedger {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return JevLedger(directory: root)
    }
    private let vault = JevVault(read: { "test-only" }, save: { _ in }, remove: {})
    private func enable(_ client: JevClient, daily: Int = 10, monthly: Int = 100_000) async throws -> UUID {
        let old = try await client.usage()
        return try await client.configure(revision: old.revision, key: "test-only", enabled: true,
                                          daily: daily, monthly: monthly).revision
    }
    private func expect(_ error: JevError, _ operation: () async throws -> Void) async {
        do { try await operation(); XCTFail("Expected \(error)") }
        catch let caught { XCTAssertEqual(caught as? JevError, error) }
    }

    func testPromptUsesOnlyExplicitCaptionTextAndBatchesChoices() throws {
        let one = try review()
        XCTAssertEqual(one.body, try review().body)
        XCTAssertTrue(one.preview.contains(rows[1].text))
        XCTAssertFalse(one.preview.contains("Previous words"))
        XCTAssertFalse(one.preview.contains("Future words"))
        let all = try review(context: true, reaction: true)
        XCTAssertTrue(all.preview.contains("Previous words"))
        XCTAssertTrue(all.preview.contains("Future words"))
        XCTAssertFalse(all.preview.contains("PrivateSpeaker"))
        XCTAssertFalse(all.preview.contains("OtherName"))
        XCTAssertFalse(all.preview.contains("Authorization"))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: all.body) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["state","model","questions"])
        XCTAssertEqual(Set(one.questions.keys), ["move", "topic"])
        XCTAssertEqual(Set(all.questions.keys), ["move", "topic", "reaction"])
        XCTAssertTrue(all.questions.values.allSatisfy { $0.type == "choice" && $0.criteria["unclear"] != nil })
        XCTAssertGreaterThan(all.reserve, one.reserve)
        XCTAssertEqual(JevReview.cost(1_000_000), "$0.042000")
        XCTAssertThrowsError(try review(3))
        XCTAssertThrowsError(try JevReview(lines: [.init(start: 0, end: 1, speaker: "", text: String(repeating:"字", count: 900))],
                                           index: 0, context: false, reaction: false))
    }

    func testLiveBoundariesFocusAndAbstention() throws {
        XCTAssertEqual(JevReview.eligible(rows, through: 5, live: true), Array(rows.prefix(2)))
        XCTAssertTrue(JevReview.eligible(rows, through: 39, live: true).isEmpty)
        XCTAssertEqual(JevReview.focus(rows, at: 3), 1)
        let q = try review(reaction: true)
        let answer = try q.parse(reply(q))
        XCTAssertEqual(answer.move, .price)
        XCTAssertEqual(answer.reaction, .concerned)
        XCTAssertEqual(answer.tokens, 214)
        let low = try q.parse(reply(q, probability: 0.54))
        XCTAssertEqual(low.move, .unclear)
        XCTAssertNil(low.reaction)
        XCTAssertNil(low.topic)
        for text in ["I'm not concerned.", "Lee said I'm concerned.", "I am happy.", "The budget is concerning."] {
            let turn = TranscriptLine(start: 1, end: 2, speaker: "", text: text)
            let other = try JevReview(lines: [turn], index: 0, context: false, reaction: true)
            XCTAssertNil(try other.parse(reply(other)).reaction)
        }
        for issue in ["label", "missing", "sum"] { XCTAssertThrowsError(try q.parse(reply(q, invalid: issue))) }
        XCTAssertThrowsError(try q.parse(reply(q, tokens: -1)))
        XCTAssertThrowsError(try q.parse(Data("{}".utf8)))
    }

    func testOneApprovedPostCacheAndDurableLimit() async throws {
        let storage = ledger(), q = try review(), data = try reply(q)
        let client = JevClient(ledger: storage, vault: vault, send: { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.typesafe.ai/v1/systemone")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.httpBody, q.body)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-only")
            XCTAssertFalse(request.httpShouldHandleCookies)
            return data
        })
        let initial = try await client.usage()
        XCTAssertFalse(initial.enabled)
        await expect(.setup) { _ = try await client.classify(q, revision: initial.revision, source: source, consent: true) }
        let revision = try await enable(client, daily: 1)
        await expect(.setup) { _ = try await client.classify(q, revision: revision, source: source, consent: false) }
        let first = try await client.classify(q, revision: revision, source: source, consent: true)
        XCTAssertFalse(first.cached)
        let hit = try await client.classify(q, revision: revision, source: source, consent: true)
        XCTAssertTrue(hit.cached)
        let usage = try await client.usage()
        XCTAssertEqual(usage.attempts, 1)
        XCTAssertEqual(usage.tokens, 214)
        XCTAssertEqual(usage.held, 0)
        await expect(.budget) { _ = try await client.classify(q, revision: revision, source: UUID(), consent: true) }
        await expect(.budget) { _ = try await client.classify(try review(context: true), revision: revision, source: source, consent: true) }
        let second = JevClient(ledger: storage, vault: vault, send: { _ in XCTFail("Unexpected post"); return data })
        await expect(.budget) { _ = try await second.classify(q, revision: revision, source: source, consent: true) }
        let stored = try String(contentsOf: storage.directory.appending(path: "usage.json"), encoding: .utf8)
        XCTAssertFalse(stored.contains("test-only"))
        XCTAssertFalse(stored.contains("budget"))
        XCTAssertFalse(stored.contains("PrivateSpeaker"))
    }

    func testFailedCallKeepsReservationAndRotationCannotResetLimits() async throws {
        let client = JevClient(ledger: ledger(), vault: vault, send: { _ in throw AssistantError.limit })
        let q = try review(), old = try await enable(client, daily: 1)
        await expect(.limit) { _ = try await client.classify(q, revision: old, source: source, consent: true) }
        let changed = try await client.configure(revision: old, key: "replacement", enabled: true, daily: 1, monthly: 100_000)
        XCTAssertEqual(changed.attempts, 1)
        XCTAssertEqual(changed.held, q.reserve)
        await expect(.setup) { _ = try await client.classify(q, revision: old, source: source, consent: true) }
        await expect(.budget) { _ = try await client.classify(q, revision: changed.revision, source: source, consent: true) }
        let deleted = try await client.configure(revision: changed.revision, key: "", enabled: false, daily: 1, monthly: 100_000, remove: true)
        XCTAssertFalse(deleted.configured)
        XCTAssertFalse(deleted.enabled)
        XCTAssertEqual(deleted.held, q.reserve)
        XCTAssertThrowsError(try JevVault.normalized("bad\nheader"))
        XCTAssertThrowsError(try JevVault.normalized("Bearer key"))
        XCTAssertEqual(try JevVault.normalized("  token\n"), "token")
    }

    func testMonthlyReservationsRollOverAndCorruptionStopsSending() async throws {
        let storage = ledger(), q = try review()
        let day = Date(timeIntervalSince1970: 1_735_689_600)
        let client = JevClient(ledger: storage, vault: vault, clock: { day }, send: { _ in
            XCTFail("Monthly limit must be checked before dispatch"); return Data()
        })
        let id = try await enable(client, monthly: 10_000)
        _ = try storage.transact(now: day) { $0.held = 9_999; $0.attempts = 1 }
        await expect(.budget) { _ = try await client.classify(q, revision: id, source: source, consent: true) }
        let tomorrow = try storage.transact(now: day.addingTimeInterval(86_400))
        XCTAssertEqual(tomorrow.attempts, 0)
        XCTAssertEqual(tomorrow.held, 9_999)
        let next = try storage.transact(now: day.addingTimeInterval(32 * 86_400))
        XCTAssertEqual(next.total, 0)
        XCTAssertThrowsError(try storage.transact(now: day))
        try Data("broken".utf8).write(to: storage.directory.appending(path: "usage.json"))
        await expect(.storage) { _ = try await client.classify(q, revision: id, source: source, consent: true) }
    }

    func testSecondInstanceAndDoubleClickCannotSpendLastSlotTwice() async throws {
        let storage = ledger(), q = try review(), data = try reply(q)
        let ready = expectation(description: "Reserved")
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let first = JevClient(ledger: storage, vault: vault, send: { _ in
            ready.fulfill()
            for await _ in gate { break }
            return data
        })
        let second = JevClient(ledger: storage, vault: vault, send: { _ in
            XCTFail("Second instance spent the last slot"); return data
        })
        let revision = try await enable(first, daily: 1)
        let task = Task { try await first.classify(q, revision: revision, source: source, consent: true) }
        await fulfillment(of: [ready], timeout: 3)
        await expect(.busy) { _ = try await first.classify(q, revision: revision, source: source, consent: true) }
        await expect(.budget) { _ = try await second.classify(q, revision: revision, source: source, consent: true) }
        release.yield(())
        _ = try await task.value
        let saved = try await second.usage()
        XCTAssertEqual(saved.attempts, 1)
        XCTAssertEqual(saved.tokens, 214)
    }

    func testTimeoutAndMalformedResponsesDoNotRetryOrLeakErrors() async throws {
        let client = JevClient(ledger: ledger(), vault: vault, send: { _ in throw URLError(.timedOut) })
        let q = try review(), id = try await enable(client)
        await expect(.failed) { _ = try await client.classify(q, revision: id, source: source, consent: true) }
        let usage = try await client.usage()
        XCTAssertEqual(usage.attempts, 1)
        XCTAssertEqual(usage.held, q.reserve)
        let bad = JevClient(ledger: ledger(), vault: vault, send: { _ in Data("echo private material".utf8) })
        let other = try await enable(bad)
        await expect(.response) { _ = try await bad.classify(q, revision: other, source: source, consent: true) }
        let kept = try await bad.usage()
        XCTAssertEqual(kept.held, q.reserve)
    }
}
