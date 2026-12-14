import XCTest
import SwiftUI
import AVFoundation
@testable import Telemio

final class WorkflowJourneyTests: XCTestCase {
    #if DEBUG
    @MainActor func testJourney() async throws {
        guard FFmpegAudio.installed != nil else { throw XCTSkip("FFmpeg unavailable for generated recording") }
        let journey = try WorkflowJourney()
        defer { journey.clean() }
        try await journey.model()
        XCTAssertTrue(journey.checks.contains("preview"))
        XCTAssertTrue(journey.checks.contains("restored"))
        XCTAssertTrue(journey.checks.contains("noClobber"))
        XCTAssertTrue(journey.checks.contains("stopInSheet"))
    }

    @MainActor func testBadDropsKeepUnsavedRecordingAndPlayer() async throws {
        guard FFmpegAudio.installed != nil else { throw XCTSkip("FFmpeg unavailable for generated recording") }
        let run = try WorkflowJourney()
        defer { run.clean() }
        try run.fixtures()
        try await run.loadFixture()
        let s = run.session
        let item = try XCTUnwrap(s.player.currentItem)
        let unsupported = run.root.appending(path: "pattern.txt")
        let corrupt = run.root.appending(path: "broken.MOV")
        let invalidWords = run.root.appending(path: "broken.vtt")
        let directory = run.root.appending(path: "folder.mp4")
        let empty = run.root.appending(path: "empty.mov")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data().write(to: empty)
        for path in [unsupported, corrupt, invalidWords] { try Data("invalid".utf8).write(to: path) }
        s.note = "unsaved"
        s.bookmark()
        let original = s.lines
        for files in [[directory], [unsupported], [empty], [unsupported, run.captions], [run.movie, unsupported]] {
            XCTAssertFalse(s.acceptDrop(files))
        }
        s.message = ""
        XCTAssertTrue(s.acceptDrop([run.movie, invalidWords]))
        XCTAssertFalse(s.message.isEmpty)
        s.message = ""
        XCTAssertTrue(s.acceptDrop([corrupt]))
        try await run.wait("corruptRejected") { !s.message.isEmpty }
        XCTAssertTrue(s.player.currentItem === item)
        XCTAssertEqual(s.mode, .recording)
        XCTAssertEqual(s.note, "unsaved")
        XCTAssertEqual(s.marks.count, 1)
        XCTAssertEqual(s.lines, original)
        XCTAssertTrue(s.acceptDrop([run.movie]))
        s.closeSource()
        XCTAssertEqual(s.mode, .idle)
        XCTAssertNil(s.player.currentItem)
    }
    #endif

    func testColdOpenKeepsFinderBatchesUntilReady() {
        let movie = URL(fileURLWithPath: "/recording.mov")
        let words = URL(fileURLWithPath: "/recording.srt")
        let other = URL(fileURLWithPath: "/other.mp4")
        var queue = FinderOpenQueue()
        XCTAssertTrue(queue.receive([movie, words], ready: false).isEmpty)
        XCTAssertTrue(queue.receive([other], ready: false).isEmpty)
        XCTAssertEqual(queue.drain(), [[movie, words], [other]])
        XCTAssertTrue(queue.drain().isEmpty)
        XCTAssertEqual(queue.receive([other], ready: true), [[other]])
        XCTAssertTrue(queue.drain().isEmpty)
    }

    @MainActor func testAmbiguousAndRemoteDropsCannotReplaceSource() throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        let file = URL(fileURLWithPath: "/example.mov")
        let caption = URL(fileURLWithPath: "/words.json")
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/sample.mov"))
        for drop in [[], [file, file], [caption, caption], [file, caption, caption], [file, remote], [remote]] {
            XCTAssertFalse(s.acceptDrop(drop))
            XCTAssertEqual(s.mode, .idle)
        }
        s.beginLiveReview(title: "Live review")
        XCTAssertFalse(s.acceptDrop([file]))
        s.stopLive()
    }

    @MainActor func testInspectorContrast() {
        func luminance(_ color: Color, over bg: Color) -> Double {
            let front = color.resolve(in: .init()), back = bg.resolve(in: .init())
            func channel(_ value: Float, _ base: Float) -> Double {
                let c = Double(front.opacity * value + (1 - front.opacity) * base)
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(front.red, back.red) + 0.7152 * channel(front.green, back.green)
                + 0.0722 * channel(front.blue, back.blue)
        }
        let bg = HUDStyle.panel
        for color in [HUDStyle.aqua, HUDStyle.secondary, HUDStyle.mint, HUDStyle.gold, .white] {
            XCTAssertGreaterThanOrEqual((luminance(color, over: bg) + 0.05) / (luminance(bg, over: bg) + 0.05), 4.5)
        }
    }
}
