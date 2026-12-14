import XCTest
@testable import Telemio

private final class DeferredSpeech: LiveSpeechTask, @unchecked Sendable {
    var completion: (@MainActor () -> Void)?
    var cancelled = false
    func feed(_ samples: [Float], at time: Double) {}
    func finish(_ completion: @escaping @MainActor () -> Void) { self.completion = completion }
    func cancel() { cancelled = true }
}

final class TranscriptCorrectionTests: XCTestCase {
    func testPermissionAndOfflineRecognitionAreIndependent() throws {
        for (allowed, supported, available, error) in [
            (false, true, true, LocalTranscriber.Failure.denied),
            (true, false, true, .unsupported), (true, true, false, .unavailable)
        ] {
            XCTAssertThrowsError(try LocalTranscriber.requireLocalSpeech(
                authorized: allowed, supported: supported, available: available
            )) { XCTAssertEqual($0 as? LocalTranscriber.Failure, error) }
        }
        try LocalTranscriber.requireLocalSpeech(authorized: true, supported: true, available: true)
    }

    func testOCRRepetitionsRequireARealBlank() {
        let reader = CaptionReader()
        let sample = CaptionReader.Line(text: "Can we meet tomorrow?", box: .init(x: 0.2, y: 0.1, width: 0.4, height: 0.02), confidence: 0.95)
        XCTAssertEqual(reader.draft(from: [sample]), sample.text)
        XCTAssertNil(reader.draft(from: [.init(text: sample.text, box: sample.box, confidence: 0.2)]))
        XCTAssertNil(reader.draft(from: [], blank: false))
        XCTAssertFalse(reader.cleared)
        XCTAssertNil(reader.draft(from: [sample]))
        XCTAssertNil(reader.draft(from: []))
        XCTAssertTrue(reader.cleared)
        XCTAssertEqual(reader.draft(from: [sample]), sample.text)
        XCTAssertFalse(reader.cleared)
    }

    @MainActor func testClearSurvivesMailboxCoalescingAndDraftExpires() async throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.beginLiveReview(title: "OCR")
        let queue = LiveMailbox()
        func send(_ time: Double, _ suggestion: String? = nil, clear: Bool = false) {
            var packet = Analyzer.Packet(frame: .init(time: time, faces: []), events: [], suggestion: suggestion, costMS: 20)
            packet.clearCaption = clear
            queue.send(packet, aspect: 1)
        }
        send(5, "Old draft")
        s.receive(try XCTUnwrap(queue.take()))
        XCTAssertEqual(s.proposedCaption, "Old draft")
        send(5.1, "New draft")
        send(5.2, clear: true)
        send(5.3)
        s.receive(try XCTUnwrap(queue.take()))
        XCTAssertTrue(s.proposedCaption.isEmpty)
        send(10, "Old draft")
        s.receive(try XCTUnwrap(queue.take()))
        send(13)
        s.receive(try XCTUnwrap(queue.take()))
        s.expireDrafts(host: 4)
        XCTAssertTrue(s.proposedCaption.isEmpty)
        XCTAssertTrue(s.lines.isEmpty)
    }

    @MainActor func testStopDrainsFinalSpeechBeforeSaveAndExactPreview() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: dir)
        let s = Session(readHistory: false, store: store)
        defer { s.shutdown(); try? FileManager.default.removeItem(at: dir) }
        s.beginLiveReview(title: "Test")
        let fake = DeferredSpeech(), id = UUID()
        s.activateSpeech(fake, id: id)
        s.receiveSpeechDraft("Call", id: id, host: 10)
        s.receiveSpeechDraft("Call tomorrow", id: id, host: 11)
        XCTAssertEqual(s.speechDraft, "Call tomorrow")
        XCTAssertTrue(s.lines.isEmpty)
        s.expireDrafts(host: 14)
        XCTAssertTrue(s.speechDraft.isEmpty)
        let first = TranscriptLine(start: 1, end: 2, speaker: "", text: "Call tomorrow")
        let last = TranscriptLine(start: 2, end: 3, speaker: "", text: "At noon")
        s.receiveSpeech([first], id: id)
        s.stopLive()
        XCTAssertTrue(s.finalizingTranscript)
        s.save()
        XCTAssertTrue(try store.history().isEmpty)
        XCTAssertNil(s.previewTranscript())
        s.receiveSpeech([last], id: id)
        fake.completion?()
        XCTAssertFalse(s.transcriptPending)
        s.receiveSpeech([last], id: id)
        XCTAssertEqual(s.lines, [first, last])
        let preview = try XCTUnwrap(s.previewTranscript())
        let parsed = try JSONDecoder().decode(TranscriptParser.Transcript.self, from: preview.data)
        XCTAssertEqual(parsed.lines(), [first, last])
        s.save()
        XCTAssertEqual(try store.history().count, 1)
    }

    @MainActor func testSwitchAndTimeoutInvalidateOldSpeechCompletions() async {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.beginLiveReview(title: "Old")
        let old = DeferredSpeech(), previous = UUID()
        s.activateSpeech(old, id: previous)
        s.stopLive()
        s.beginLiveReview(title: "New")
        XCTAssertTrue(old.cancelled)
        let current = DeferredSpeech(), active = UUID()
        s.activateSpeech(current, id: active)
        s.receiveSpeechDraft("New text", id: active, host: 1)
        old.completion?()
        s.receiveSpeechDraft("Late", id: previous, host: 2)
        s.receiveSpeech([.init(start: 1, end: 2, speaker: "", text: "Late")], id: previous)
        XCTAssertEqual(s.speechDraft, "New text")
        XCTAssertTrue(s.lines.isEmpty)
        s.stopLive()
        s.speechFailed(id: active, detail: "Timeout")
        XCTAssertTrue(current.cancelled)
        XCTAssertFalse(s.transcriptPending)
        current.completion?()
        XCTAssertTrue(s.message.contains("Timeout"))
        XCTAssertTrue(s.lines.isEmpty)
    }

    @MainActor func testEditsAreReversibleAndGuardedByRevision() async throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        let a = TranscriptLine(start: 1, end: 3, speaker: "", text: "At noon")
        let b = TranscriptLine(start: 4, end: 5, speaker: "Lee", text: "Yes")
        s.load(Recording(title: "Test", url: URL(fileURLWithPath: "/fixture.vtt"), transcript: [a,b]))
        s.duration = 10
        s.me = "Lee"
        s.buyers = ["Buyer"]
        let original = try XCTUnwrap(s.previewTranscript())
        XCTAssertTrue(s.correctTranscript(.speakers([0, 1], " Pat "), revision: original.revision))
        XCTAssertEqual(s.lines.map(\.speaker), ["Pat", "Pat"])
        XCTAssertTrue(s.me.isEmpty && s.buyers.isEmpty)
        XCTAssertFalse(s.correctTranscript(.mergeWithNext(0), revision: original.revision))
        s.exportTranscript(original)
        XCTAssertTrue(s.message.contains("changed"))
        XCTAssertTrue(s.correctTranscript(.split(0, at: 1.5, first: "At", second: "noon"), revision: s.transcriptRevision))
        XCTAssertEqual(s.lines.map(\.start), [1, 1.5, 4])
        XCTAssertTrue(s.correctTranscript(.mergeWithNext(0), revision: s.transcriptRevision))
        XCTAssertEqual(s.lines[0].text, "At noon")
        let later = TranscriptLine(start: 6, end: 7, speaker: "Pat", text: "At one")
        XCTAssertTrue(s.correctTranscript(.replace(0, later), revision: s.transcriptRevision))
        XCTAssertEqual(s.lines[1], later)
        for _ in 0..<4 { s.undoTranscriptEdit() }
        XCTAssertEqual(s.lines, [a,b])
        XCTAssertEqual(s.me, "Lee")
        XCTAssertEqual(s.buyers, ["Buyer"])
        s.applySpeakerLabels([.init(start: 1, end: 3, speaker: "Pat", text: a.text), b])
        XCTAssertEqual(s.lines[0].speaker, "Pat")
        XCTAssertTrue(s.me.isEmpty && s.buyers.isEmpty)
        s.applySpeakerLabels([a, b])
        XCTAssertEqual(s.lines[0].speaker, "Pat")
        s.undoTranscriptEdit()
        XCTAssertEqual(s.lines, [a,b])
        XCTAssertEqual(s.me, "Lee")
        s.closeSource()
        XCTAssertFalse(s.canUndoTranscript)
    }

    func testInvalidBulkChangesAndTimesFailAtomically() {
        let a = TranscriptLine(start: 1, end: 2, speaker: "", text: "Words")
        let b = TranscriptLine(start: 2, end: 3, speaker: "Pat", text: "Yes")
        for edit in [TranscriptCorrection.mergeWithNext(0), .mergeWithNext(1), .speakers([0,9], "Sam"),
                     .replace(0, .init(start: 1, end: 6, speaker: "", text: "No")),
                     .replace(0, .init(start: -1, end: 2, speaker: "", text: "No")),
                     .split(0, at: .nan, first: "A", second: "B"),
                     .split(0, at: 1.5, first: "A", second: " ")] {
            XCTAssertThrowsError(try edit.applying(to: [a,b], duration: 3))
        }
    }
}
