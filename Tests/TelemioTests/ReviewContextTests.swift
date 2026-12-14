import XCTest
@testable import Telemio

final class ReviewContextTests: XCTestCase {
    func testTwoTopicsUnknownAndUndo() throws {
        let line = TranscriptLine(start: 3, end: 6, speaker: "", text: "Setup has been frustrating, but I’m interested in a pilot.")
        let anchor = SalesAnchor(line)
        var ctx = ReviewContext()
        ctx.change { draft in
            for (topic,label) in [("setup",ReactionLabel.frustrated),("pilot",.interested)] {
                let key = ReactionEvent.key(anchor,label: label,topic: topic,resolved: false)
                draft.edits.append(ReactionEvent(id:key,start:3,end:6,label:label,topic:topic,evidence:.expressed,anchor:anchor,decision:.accepted))
            }
        }
        let data = try JSONEncoder().encode(ctx.review)
        XCTAssertFalse(String(decoding:data,as:UTF8.self).contains("has been"))
        let saved = try JSONDecoder().decode(ReactionReview.self,from:data)
        XCTAssertEqual(saved,ctx.review)
        XCTAssertEqual(Set(saved.edits.map(\.id)).count,2)
        XCTAssertTrue(saved.edits.allSatisfy { $0.valid && $0.track == nil })
        XCTAssertNil(anchor.resolve(in:[line,line]))
        ctx.undoLast()
        XCTAssertTrue(ctx.review.isEmpty)
    }
}
