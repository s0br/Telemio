import XCTest
@testable import Telemio

final class CaptionReaderTests: XCTestCase {
    private func line(_ text: String, x: CGFloat = 0.2, y: CGFloat = 0.14,
                      confidence: Float = 0.95) -> CaptionReader.Line {
        .init(text: text, box: CGRect(x: x, y: y, width: 0.35, height: 0.025), confidence: confidence)
    }

    func testOrdersWrappedCaptionsAndIgnoresRepeat() {
        let reader = CaptionReader()
        let bottom = line("on Monday afternoon.")
        let top = line("Can we start", y: 0.17)
        XCTAssertEqual(reader.draft(from: [bottom, top]), "Can we start on Monday afternoon.")
        XCTAssertNil(reader.draft(from: [top, bottom]))
        XCTAssertNil(reader.draft(from: [line("On   Monday afternoon")]))
        XCTAssertEqual(reader.draft(from: [line("Can we start on Tuesday?")]), "Can we start on Tuesday?")
    }

    func testFiltersControlsNamesAndWeakCandidates() {
        let reader = CaptionReader()
        XCTAssertNil(reader.draft(from: [line("Turn off captions"), line("Sales coach timeline"),
                                         line("I want to buy", confidence: 0.4), line("Alex Jones")]))
        let caption = line("Can you send a quote?")
        XCTAssertEqual(reader.draft(from: [caption, line("Alex Jones", y: 0.17)]), caption.text)
    }

    func testDoesNotCombineColumnsOrDistantRows() {
        let reader = CaptionReader()
        let caption = line("Let's try a pilot.")
        XCTAssertEqual(reader.draft(from: [caption, line("Some unrelated text", x: 0.6, y: 0.17)]), caption.text)
        XCTAssertNil(reader.draft(from: [line("An older line", y: 0.28), caption]))
    }
}
