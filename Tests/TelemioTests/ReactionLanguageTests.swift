import XCTest
@testable import Telemio

final class ReactionLanguageTests: XCTestCase {
    private func cues(_ text: String) -> [ReactionEvent] {
        ReactionExtractor.events(in: [TranscriptLine(start: 0, end: 3, speaker: "", text: text)])
    }
    func testTentativePhrasingHasAnAnchorAndNoIdentity() throws {
        for (words, label) in [("I’d love to try the pilot.", ReactionLabel.interested),
                              ("We have reservations about pricing.", .hesitant),
                              ("I'm on the fence about the contract.", .hesitant),
                              ("I’m fed up with delays.", .frustrated),
                              ("We don't understand the pricing.", .confused),
                              ("I'm keen to learn about integration.", .curious)] {
            let cue = try XCTUnwrap(cues(words).first, words)
            XCTAssertEqual(cue.label, label)
            XCTAssertEqual(cue.evidence, .tentative)
            XCTAssertNotNil(cue.anchor)
            XCTAssertNil(cue.track)
            XCTAssertEqual(cue.decision, .suggested)
        }
        XCTAssertEqual(cues("I’m frustrated by delays.").first?.evidence, .expressed)
    }

    func testDoesNotAssignReportedSpeechOrConditionalInterest() {
        for words in ["I'd love to help.", "I'd love to try the pilot if we get funding.",
                      "I won't try the trial.", "She said I'd love to try the pilot.",
                      "I have reservations about pricing?", "I don't understand what he said.",
                      "I’m on the fence about your competitors.", "I want to try your product. Just kidding!",
                      "If I’m interested in a pilot, I’ll let you know."] {
            XCTAssertTrue(cues(words).isEmpty, words)
        }
    }
}
