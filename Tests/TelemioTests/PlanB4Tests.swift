import XCTest
@testable import Telemio

private final class B4Speech: LiveSpeechTask, @unchecked Sendable {
    var completion: (@MainActor () -> Void)?
    var cancelled = false
    func feed(_ samples: [Float], at time: Double) {}
    func finish(_ completion: @escaping @MainActor () -> Void) { self.completion = completion }
    func cancel() { cancelled = true }
}

final class PlanB4Tests: XCTestCase {
    private func line(_ start: Double, _ end: Double, _ speaker: String = "", _ text: String = "Interested in a pilot.") -> TranscriptLine {
        TranscriptLine(start: start, end: end, speaker: speaker, text: text)
    }

    func testRefreshLeavesNamedAndOverlappingCuesAlone() {
        let cues = [line(0,1), line(1,2,"Sam"), line(3,4), line(3.5,4.5), line(5,6)]
        let turns = [AcousticTurn(start: 0, end: 6, cluster: 8, confidence: 0.8)]
        let groups = TranscriptGroups(lines: cues, turns: turns, revision: UUID(), samples: 60)
        XCTAssertEqual(groups.indices, [8: [0,4]])
        XCTAssertEqual(groups.badges, [0:8,4:8])
        var revised = cues
        revised[0] = line(0,1,"Pat")
        let again = TranscriptGroups(lines: revised, turns: turns, revision: UUID(), samples: 60)
        XCTAssertEqual(again.indices, [8: [4]])
        XCTAssertNotEqual(groups.revision, again.revision)
    }

    func testGapFillDoesNotRewriteOrDuplicateAnInterval() {
        let original = [line(2,4,"Pat"), line(3,5,"Lee"), line(10,12,"Sam")]
        let incoming = [line(0,12), line(0,2,"Do not assign"), line(1,3), line(3,4), line(4,6),
                        line(5,6), line(5,6), line(9,11), line(12,13), line(12,15),
                        line(13,13.1,""," "), line(.nan, 4)]
        let updated = LocalTranscriber.fillingGaps(in: original, using: incoming, duration: 14)
        XCTAssertEqual(updated, [line(0,2), original[0], original[1], line(5,6), original[2], line(12,13)])
        XCTAssertEqual(LocalTranscriber.fillingGaps(in: updated, using: incoming, duration: 14), updated)
    }

    @MainActor
    func testGroupAssignmentRolesEditsAndUndo() async {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        let original = [line(0,1,"Sam"), line(1,3), line(4,5)]
        s.load(Recording(title: "Batch", url: URL(fileURLWithPath: "/fixture.vtt"), transcript: original))
        s.duration = 8
        s.me = "Sam"
        let rev = s.transcriptRevision
        XCTAssertTrue(s.assignTranscriptBatch([1,2], name: " Pat ", role:.buyer, revision: rev))
        XCTAssertEqual(s.lines.map(\.speaker), ["Sam","Pat","Pat"])
        XCTAssertEqual(s.role(of: "Pat"), .buyer)
        XCTAssertFalse(s.assignTranscriptBatch([1], name: "Ali", role:.buyer, revision: rev))
        XCTAssertFalse(s.assignTranscriptBatch([2,8], name: "Lee", role:.buyer, revision: s.transcriptRevision))
        XCTAssertEqual(s.me, "Sam")
        XCTAssertTrue(s.assignTranscriptBatch([1,2], name: "Pat", role: .seller, revision: s.transcriptRevision))
        XCTAssertEqual(s.role(of: "Pat"), .seller)
        s.undoTranscriptEdit()
        XCTAssertEqual(s.role(of: "Pat"), .buyer)
        let anchor = SalesAnchor(s.lines[1])
        XCTAssertTrue(s.correctTranscript(.split(1, at: 2, first: "Interested", second: "in a pilot."), revision:s.transcriptRevision))
        XCTAssertNil(anchor.resolve(in: s.lines))
        XCTAssertTrue(s.correctTranscript(.mergeWithNext(1), revision: s.transcriptRevision))
        XCTAssertEqual(anchor.resolve(in: s.lines), s.lines[1])
        s.mergeSpeechGaps([line(1,3),line(5,6)])
        XCTAssertEqual(s.lines.last, line(5,6))
        XCTAssertEqual(s.role(of: "Pat"), .buyer)
        for _ in 0..<4 { s.undoTranscriptEdit() }
        XCTAssertEqual(s.lines, original)
        XCTAssertEqual(s.me, "Sam")
        XCTAssertEqual(s.role(of: "Pat"), .unassigned)
    }

    func testRepeatedCaptionsReappearOnlyAfterABlank() {
        let reader = CaptionReader()
        func ocr(_ text: String) -> CaptionReader.Line {
            .init(text: text, box: CGRect(x: 0.2, y: 0.1, width: 0.4, height: 0.03), confidence: 0.98)
        }
        XCTAssertNotNil(reader.draft(from:[ocr("I’m ready, shall we start?")]))
        XCTAssertNil(reader.draft(from:[ocr("I'm ready shall we start")]))
        XCTAssertNil(reader.draft(from:[], blank:false))
        XCTAssertFalse(reader.cleared)
        XCTAssertNil(reader.draft(from:[ocr("I’m ready shall we start!")]))
        XCTAssertNil(reader.draft(from:[]))
        XCTAssertTrue(reader.cleared)
        XCTAssertNotNil(reader.draft(from:[ocr("I'm ready shall we start")]))
    }

    func testRejectRepeatedPacketsKeepRealGapsAndSpeechFailures() throws {
        var order = LiveTranscriber.InputOrder()
        func packet(_ t: Double) throws -> LiveTranscriber.Packet { try XCTUnwrap(.init([0.5], at:t)) }
        XCTAssertTrue(order.admit(try packet(1)))
        XCTAssertFalse(order.admit(try packet(1)))
        XCTAssertFalse(order.admit(try packet(0.9)))
        XCTAssertTrue(order.admit(try packet(4)))
        XCTAssertThrowsError(try LocalTranscriber.requireLocalSpeech(authorized:false,supported:true,available:true)) {
            XCTAssertEqual($0 as? LocalTranscriber.Failure, .denied)
        }
        XCTAssertThrowsError(try LocalTranscriber.requireLocalSpeech(authorized:true,supported:false,available:true)) {
            XCTAssertEqual($0 as? LocalTranscriber.Failure, .unsupported)
        }
    }

    @MainActor
    func testLateSpeechLastLineAndReplacementSession() async {
        let s = Session(readHistory:false)
        defer { s.shutdown() }
        s.beginLiveReview(title:"Meeting")
        let speech = B4Speech(), id = UUID()
        s.activateSpeech(speech,id:id)
        s.receiveSpeechDraft("Yes, we'll start Friday",id:id,host:1)
        XCTAssertTrue(s.lines.isEmpty)
        XCTAssertTrue(s.reactionEvents.isEmpty)
        s.expireDrafts(host:4)
        XCTAssertTrue(s.speechDraft.isEmpty)
        s.stopLive()
        XCTAssertTrue(s.finalizingTranscript)
        s.receiveSpeech([line(1,2,"Pat")],id:id)
        speech.completion?()
        XCTAssertEqual(s.lines,[line(1,2)])
        XCTAssertEqual(s.buyers, ["Buyer"])
        s.beginLiveReview(title:"Next")
        let next = B4Speech(), token = UUID()
        s.activateSpeech(next,id:token)
        s.receiveSpeech([line(2,3)],id:id)
        XCTAssertTrue(s.lines.isEmpty)
        s.stopLive()
        s.speechFailed(id: token, detail: "Interrupted")
        next.completion?()
        XCTAssertTrue(next.cancelled)
        XCTAssertFalse(s.finalizingTranscript)
        XCTAssertTrue(s.message.contains("Interrupted"))
    }
}
