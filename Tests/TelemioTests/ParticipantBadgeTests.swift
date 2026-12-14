import XCTest
@testable import Telemio

final class ParticipantBadgeTests: XCTestCase {
    private let line = TranscriptLine(start: 1, end: 4, speaker: "Private name", text: "What is the pricing?")
    private let box = CGRect(x: 0.25, y: 0.2, width: 0.2, height: 0.24)

    private func cue(_ label: ReactionLabel, topic: String, evidence: ReactionEvidence = .expressed,
                     origin: ParticipantCue.Origin = .linked, accepted: Bool = false) -> ParticipantCue {
        var item = ParticipantCue(id: "r-item", track: 2, epoch: 7, end: 4, available: 4, origin: origin,
                                  title: "Private title", quote: "Private quote", details: ["Private detail"])
        item.reaction = ReactionEvent(id: "item", start: 1, end: 4, label: label, topic: topic, evidence: evidence,
                                      anchor: SalesAnchor(line), decision: accepted ? .accepted : .suggested,
                                      track: origin == .sync ? nil : 2)
        return item
    }

    private func frame(_ t: Double, epoch: UInt64 = 7, id: Int = 2, collision: Bool = false) -> AnalysisFrame {
        let faces = (collision ? [id, id + 1] : [id]).map {
            FaceSample(id: $0, box: box, points: [.zero], quality: 1, brow: nil, eye: nil, mouth: nil)
        }
        return AnalysisFrame(time: t, faces: faces, sourceEpoch: epoch)
    }

    func testSemanticLabelsKeepEvidenceAndAttributionSeparate() throws {
        let direct = try XCTUnwrap(ParticipantBadge(cue(.interested, topic: "pilot")))
        XCTAssertEqual(direct.title, "Interested in pilot")
        XCTAssertEqual(direct.source, "Stated")
        XCTAssertEqual(direct.kind, .interest)
        XCTAssertFalse(direct.reviewed)
        let reviewed = try XCTUnwrap(ParticipantBadge(cue(.concerned, topic: "rollout", accepted: true)))
        XCTAssertEqual(reviewed.title, "Rollout concern")
        XCTAssertEqual(reviewed.kind, .concern)
        XCTAssertTrue(reviewed.reviewed)
        let guessed = try XCTUnwrap(ParticipantBadge(cue(.concerned, topic: "rollout", evidence: .tentative,
                                                         origin: .sync, accepted: true)))
        XCTAssertEqual(guessed.source, "Speaker? · Possible")
        XCTAssertFalse(guessed.reviewed)
        let note = try XCTUnwrap(ParticipantBadge(cue(.curious, topic: "Private name pricing", evidence: .reviewer,
                                                      origin: .note, accepted: true)))
        XCTAssertEqual(note.title, "Curious")
        XCTAssertEqual(note.source, "Note")
        XCTAssertEqual(note.kind, .note)
    }

    func testNoBadgeFromMotionTimingDismissalOrResolution() {
        XCTAssertNil(ParticipantBadge(cue(.happy, topic: "pilot", origin: .visual)))
        var item = cue(.happy, topic: "pilot")
        item.reaction?.decision = .dismissed
        XCTAssertNil(ParticipantBadge(item))
        item.reaction?.decision = .accepted
        item.reaction?.resolved = true
        XCTAssertNil(ParticipantBadge(item))
        var timing = cue(.interested, topic: "pilot", origin: .sync)
        timing.reaction = nil
        XCTAssertNil(ParticipantBadge(timing))
    }

    func testCorroboratedQuestionAlwaysMarksUncertainSpeaker() {
        var item = ParticipantCue(id: "sync", track: 2, epoch: 7, end: 4, available: 4, origin: .sync,
                                  title: "Timing match", quote: line.text, details: [])
        item.matchedQuestion = line
        XCTAssertNil(ParticipantBadge(item))
        item.repeatCount = 2
        XCTAssertEqual(ParticipantBadge(item)?.source, "Speaker?")
        XCTAssertEqual(ParticipantBadge(item)?.title, "Pricing question")
        item.quote = "Corrected."
        XCTAssertNil(ParticipantBadge(item))
    }

    func testQuestionsRequireCompletedVerifiedTurnsAndRespectSettings() throws {
        let link = TurnLink(anchor: SalesAnchor(line), track: 2, sampleTime: 2, box: box)
        let index = ParticipantLinkIndex()
        let revision = UUID()
        func label(_ t: Double, floating: Bool = false, reactions: Bool = true,
                   cue: ParticipantCue? = nil) -> ParticipantLabel {
            let turns = index.visible(frame: frame(t), now: t, revision: revision, links: [link], lines: [line]) { frame($0) }
            return ParticipantLabel(track: 2, time: t, cue: cue, turn: turns[2], showReactions: reactions, floating: floating)
        }
        XCTAssertEqual(label(1.9).name, "Person 2")
        XCTAssertEqual(label(3).name, line.speaker)
        XCTAssertNil(label(3).badge)
        XCTAssertEqual(label(4).badge?.title, "Pricing question")
        XCTAssertEqual(label(4).badge?.kind, .question)
        XCTAssertNil(label(4, reactions: false).badge)
        XCTAssertEqual(label(4, floating: true).name, "Person 2")
        XCTAssertEqual(label(4, cue: cue(.interested, topic: "pilot")).badge?.title, "Interested in pilot")
        XCTAssertEqual(label(4, cue: cue(.interested, topic: "pilot", origin: .sync)).name, "Person 2")
        XCTAssertEqual(label(12).name, "Person 2")
        XCTAssertNil(label(12).badge)
        for text in ["Pricing is fine.", "What about pricing and rollout?", "They said “what is the pricing?”"] {
            XCTAssertNil(ParticipantBadge(question: .init(start: 1, end: 4, speaker: "A", text: text)))
        }
    }

    func testStaleMislinkedOrAmbiguousEvidenceIsWithheld() {
        let index = ParticipantLinkIndex()
        let link = TurnLink(anchor: SalesAnchor(line), track: 2, sampleTime: 2, box: box)
        func visible(_ original: AnalysisFrame, now: Double = 4, lines: [TranscriptLine]? = nil,
                     links: [TurnLink]? = nil) -> Bool {
            !index.visible(frame: frame(4), now: now, revision: UUID(), links: links ?? [link], lines: lines ?? [line]) {
                _ in original
            }.isEmpty
        }
        XCTAssertTrue(visible(frame(2)))
        XCTAssertFalse(visible(frame(2), now: 4.4))
        XCTAssertFalse(visible(frame(2.1)))
        XCTAssertFalse(visible(frame(2, epoch: 8)))
        XCTAssertFalse(visible(frame(2, id: 3)))
        XCTAssertFalse(visible(frame(2, collision: true)))
        XCTAssertFalse(visible(frame(2), lines: [line, line]))
        XCTAssertFalse(visible(frame(2), links: [link, link]))
        XCTAssertFalse(visible(frame(2), links: [.init(anchor: link.anchor, track: 2, sampleTime: 2, box: .zero)]))
        let edited = TranscriptLine(start: 1, end: 4, speaker: line.speaker, text: "How is the pilot?")
        XCTAssertFalse(visible(frame(2), lines: [edited]))
    }

    func testLayoutProtectsFacesAndReservedBottomAndKeepsPin() throws {
        let boxes = [box, box.offsetBy(dx: 0.40, dy: 0), box.offsetBy(dx: 0, dy: 0.40), box.offsetBy(dx: 0.40, dy: 0.40)]
        let faces = boxes.enumerated().map {
            FaceSample(id: $0.offset + 1, box: $0.element, points: [], quality: 0, brow: nil, eye: nil, mouth: nil)
        }
        let frame = AnalysisFrame(time: 4, faces: faces, sourceEpoch: 7)
        var style = ReviewOptions()
        func layout() -> ParticipantLayout {
            ParticipantLayout(frame: frame, selected: 2, zoom: nil, size: CGSize(width: 1100, height: 720),
                              bottomInset: 90, style: style, floating: false,
                              cues: [2: cue(.interested, topic: "pilot")], turns: [:])
        }
        let result = layout()
        XCTAssertEqual(result.labels.count, 4)
        let pinned = try XCTUnwrap(result.labels.first)
        XCTAssertTrue(pinned.pinned)
        XCTAssertEqual(pinned.id, 2)
        XCTAssertEqual(pinned.badge?.title, "Interested in pilot")
        var occupied = result.faces.map(\.box)
        for item in result.labels {
            XCTAssertTrue(result.bounds.contains(item.rect))
            XCTAssertFalse(occupied.contains { $0.intersects(item.rect) })
            occupied.append(item.rect)
        }
        style.labels = false
        XCTAssertTrue(layout().labels.isEmpty)
        style.labels = true
        style.showReactions = false
        XCTAssertFalse(layout().labels.contains { $0.badge != nil })
    }
}
