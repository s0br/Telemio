import XCTest
@testable import Telemio

final class UpgradeTests: XCTestCase {
    func testReviewLocationPreservesEarlierArchiveWithoutDuplicatingData() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = root.appending(path: "LieToMe")
        let current = root.appending(path: "Telemio")
        XCTAssertEqual(ReviewStore.reviewDirectory(in: root), current)
        try ReviewStore(directory: previous).save(Review(sourceID: "old", title: "Earlier"))
        let upgraded = ReviewStore(directory: ReviewStore.reviewDirectory(in: root))
        XCTAssertEqual(try upgraded.history().map(\.id), ["old"])
        try upgraded.save(Review(sourceID: "next", title: "Later"))
        XCTAssertEqual(try ReviewStore(directory: previous).history().count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: current.path))

        try ReviewStore(directory: current).save(Review(sourceID: "new", title: "Current"))
        let preferred = ReviewStore(directory: ReviewStore.reviewDirectory(in: root))
        XCTAssertEqual(try preferred.history().map(\.id), ["new"])
        XCTAssertEqual(try ReviewStore(directory: previous).history().count, 2)
    }
}
