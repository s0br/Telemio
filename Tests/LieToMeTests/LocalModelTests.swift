import XCTest
@testable import LieToMe

/// Pure request construction and response parsing. No local or remote model call.
final class LocalModelTests: XCTestCase {
    private let model = AssistantModel(slug: "example", display_name: "Example", visibility: "list",
                                       supported_reasoning_levels: [.init(effort: "medium")])
    private let caption = TranscriptLine(start: 12, end: 14, speaker: "A", text: "Let's discuss the pilot.")
    private let movement = MotionEvent(track: 1, start: 12.5, end: 13, label: "Brow raised", change: 15)

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func content(_ request: URLRequest, local: Bool) throws -> [String: Any] {
        let payload = try body(request)
        let entries = try XCTUnwrap(payload[local ? "messages" : "input"] as? [[String: String]])
        let content = try XCTUnwrap(entries.first { $0["role"] == "user" }?["content"])
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
    }

    func testLocalOnlyRequestAndInputs() throws {
        for invalid in ["", "0", "65536", "8080/anything", "127.0.0.1", "8 8", "8080\n", "-1", "+1"] {
            XCTAssertThrowsError(try LocalModel(port: invalid, model: "local"))
        }
        for invalid in [" ", "text\ntext", String(repeating: "a", count: 129)] {
            XCTAssertThrowsError(try LocalModel(port: "8080", model: invalid))
        }
        let local = try LocalModel(port: "8080", model: "local")
        let excerpt = AssistantExcerpt([caption], through: 15, seconds: 30)
        let request = try local.request(excerpt, question: "When?", signals: nil)
        XCTAssertTrue(LocalModel.permits(request))
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8080/v1/chat/completions")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        let payload = try body(request)
        XCTAssertEqual(payload["model"] as? String, "local")
        XCTAssertEqual(payload["stream"] as? Bool, false)
        XCTAssertNil(payload["tools"])
        let selected = try content(request, local: true)
        XCTAssertEqual(selected["question"] as? String, "When?")
        XCTAssertNil(selected["measurements"])
        XCTAssertEqual((selected["excerpt"] as? [[String: Any]])?.first?["text"] as? String, caption.text)
        var changed = request
        changed.setValue("unused", forHTTPHeaderField: "Authorization")
        XCTAssertFalse(LocalModel.permits(changed))
        changed = request
        changed.url = URL(string: "https://example.org/v1/chat/completions")
        XCTAssertFalse(LocalModel.permits(changed))
        changed.url = URL(string: "http://127.0.0.1:8080/v1/chat/completions?field=value")
        XCTAssertFalse(LocalModel.permits(changed))
    }

    func testSignalOnlyRequestsNeedPreviewAndSendExactlyThatText() throws {
        let source = AssistantExcerpt([], through: 20, seconds: 30)
        let local = try LocalModel(port: "8181", model: "compact")
        XCTAssertThrowsError(try local.request(source, question: "When?", signals: nil))
        XCTAssertThrowsError(try source.request(model: model, effort: "medium", question: "When?"))
        let preview = try XCTUnwrap(AssistantSignals(lines: [], completeSelection: false, events: [movement],
                                                    voice: [], milestones: [], through: 20, seconds: 30, live: false))
        let localRequest = try local.request(source, question: "When?", signals: preview)
        let remote = try source.request(model: model, effort: "medium", question: "When?", signals: preview)
        XCTAssertEqual((try body(remote)["reasoning"] as? [String: String])?["effort"], "medium")
        for payload in [try content(localRequest, local: true), try content(remote, local: false)] {
            XCTAssertEqual(payload["measurements"] as? String, preview.text)
            XCTAssertEqual((payload["excerpt"] as? [[String: Any]])?.count, 0)
            XCTAssertEqual(Set(payload.keys), ["question", "excerpt", "measurements"])
        }
        XCTAssertEqual(preview.citations("[S1] [S1] [S0] [S2] [S90]").map(\.time), [12.5])
    }

    func testPreviewExcludesUncheckedLinesPrivateGoalEvidenceAndFutureData() throws {
        let old = MotionEvent(track: 2, start: 3, end: 4, label: "Head nod", change: 42)
        let ongoing = MotionEvent(track: 3, start: 39, end: 41, label: "Head shake", change: 33)
        let goal = Milestone(time: 14, label: "Pilot requested", evidence: "Unshared details", level: 2)
        let unmatched = Milestone(time: 20, label: "Budget objection", evidence: "Private details", level: 2)
        let lines = [caption, TranscriptLine(start: 19, end: 21, speaker: "B", text: "Details")]
        func context(complete: Bool, live: Bool = false) throws -> String {
            try XCTUnwrap(AssistantSignals(lines: lines, completeSelection: complete, events: [old, movement, ongoing],
                                         voice: [], milestones: [goal, unmatched], through: 40,
                                         seconds: 30, live: live)).text
        }
        let full = try context(complete: true)
        XCTAssertTrue(full.contains("Pilot requested"))
        XCTAssertTrue(full.contains("Brow raised"))
        XCTAssertTrue(full.contains("s] Caption gap"))
        for excluded in ["details", "Details", caption.text, "Budget objection", "Head nod", "Head shake"] {
            XCTAssertFalse(full.contains(excluded))
        }
        XCTAssertFalse(try context(complete: false).contains("Pilot requested"))
        XCTAssertFalse(try context(complete: false).contains("s] Caption gap"))
        XCTAssertFalse(try context(complete: true, live: true).contains("s] Caption gap"))
        XCTAssertNil(AssistantSignals(lines: [], completeSelection: true, events: [ongoing], voice: [], milestones: [],
                                      through: 40, seconds: 30, live: false))
    }

    func testPreviewBoundsAndVoiceSummary() throws {
        let many = (0..<400).map {
            MotionEvent(track: 2, start: Double($0), end: Double($0) + 0.2, label: "Blink", change: 15)
        }
        let audio = (1...4).map { VoicePoint(time: 398 + Double($0) / 10, pitchHz: 143, levelDB: -23) }
        let preview = try XCTUnwrap(AssistantSignals(lines: [], completeSelection: true, events: many, voice: audio,
                                                    milestones: [], through: 400, seconds: 0, live: false))
        XCTAssertEqual(preview.rows.count, 32)
        XCTAssertTrue(preview.rows.allSatisfy { $0.time >= 100 && $0.time <= 400 })
        XCTAssertTrue(preview.text.contains("143 Hz"))
        XCTAssertTrue(preview.text.contains("-23.0 dBFS"))
        XCTAssertGreaterThan(preview.rows.first?.time ?? 0, 300)
    }

    func testLocalCompletionRequiresFinishedText() throws {
        let complete = Data(#"{"choices":[{"message":{"content":"Check [S1]"},"finish_reason":"stop"}]}"#.utf8)
        XCTAssertEqual(try LocalModel.answer(complete), "Check [S1]")
        for text in ["{}", "invalid",
                     #"{"choices":[{"message":{"content":"cut off"},"finish_reason":"length"}]}"#,
                     #"{"choices":[{"message":{"content":"  "},"finish_reason":"stop"}]}"#] {
            XCTAssertThrowsError(try LocalModel.answer(Data(text.utf8)))
        }
    }
}
