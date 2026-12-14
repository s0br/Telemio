import AVFoundation
import XCTest
@testable import Telemio

final class PlanA3Tests: XCTestCase {
    func testMarksAndInvalidRanges() {
        var loop = IntervalPlayback()
        let invalid: [(Double, Double)] = [(0, 0), (0, 0.0001), (-0.1, 1), (3, 2), (2, 5), (.nan, 1), (2, .infinity)]
        for (start, end) in invalid {
            XCTAssertFalse(loop.activate(from: start, to: end, duration: 4, repeating: true))
            XCTAssertFalse(loop.isActive)
        }
        loop.mark(1, isStart: true, duration: 4)
        loop.mark(0.9, isStart: false, duration: 4)
        XCTAssertNil(loop.start)
        XCTAssertEqual(loop.end, 0.9)
        XCTAssertFalse(loop.hasRange)
        loop.mark(0, isStart: true, duration: 4)
        XCTAssertTrue(loop.hasRange)
        loop.mark(4, isStart: false, duration: 4)
        XCTAssertEqual(loop.start, 0)
        XCTAssertEqual(loop.end, 4)
        XCTAssertTrue(loop.contains(0))
        XCTAssertFalse(loop.contains(4))
        XCTAssertTrue(loop.activate(from: 0, to: 4, duration: 4, repeating: true))
        XCTAssertFalse(loop.resumed(at: 0.01))
        XCTAssertFalse(loop.isActive)
    }

    func testNoAccumulatedDriftAndOneRewindPerBoundary() {
        var loop = IntervalPlayback()
        let pts = 31.0 / 29.97
        XCTAssertTrue(loop.activate(from: pts, to: 2, duration: 4, repeating: true))
        for i in 0..<20 {
            XCTAssertTrue(loop.resumed(at: pts + 0.001))
            XCTAssertEqual(loop.nextStart(), pts)
            XCTAssertNil(loop.nextStart())
            XCTAssertEqual(loop.iterations, i + 1)
        }
        loop.cancelResume()
        XCTAssertFalse(loop.resumed(at: pts))
        loop.suspend()
        XCTAssertFalse(loop.isActive)
        XCTAssertTrue(loop.hasRange)
    }

    @MainActor
    func testLiveInputCannotSeekOrLoop() async {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.beginLiveReview(title: "Live")
        s.duration = 5
        s.playInterval(start: 0, end: 1)
        s.markInterval(start: true)
        XCTAssertFalse(s.loop.hasMarks)
        XCTAssertFalse(s.loop.isActive)
        XCTAssertFalse(s.playing)
        XCTAssertFalse(s.seekPending)
    }

    private enum Failure: Error { case timeout(String), encoding }
    @MainActor
    private func wait(_ stage: String, until ready: () -> Bool) async throws {
        let limit = CACurrentMediaTime() + 25
        while !ready() {
            guard CACurrentMediaTime() < limit else { throw Failure.timeout(stage) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// An actual clock-driven player with one audio track. The selected movie
    /// has frame times 0, .04, .08, .16, .24, .32, .40, .48 … rather than a
    /// constant period. All callbacks and seeks go through the shipping Session.
    @MainActor
    func testTwentyWrapsRapidSeekAndReset() async throws {
        guard let ffmpeg = FFmpegAudio.installed else { throw XCTSkip("FFmpeg fixture encoder unavailable") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("loop.mov")
        let p = Process()
        p.executableURL = ffmpeg
        p.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=c=black:size=160x120:rate=25:duration=3",
                       "-f", "lavfi", "-i", "sine=frequency=200:sample_rate=16000:duration=3",
                       "-vf", "select=eq(mod(n\\,2)\\,0)+eq(n\\,1)+eq(n\\,19)", "-fps_mode", "passthrough",
                       "-c:v", "mjpeg", "-threads:v", "1", "-c:a", "pcm_s16le", file.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure.encoding }
        var recording = Recording.local(file)
        recording.transcript = [.init(start: 0.16, end: 0.48, speaker: "Lee", text: "Loop words")]
        let s = Session(readHistory: false)
        s.player.isMuted = true
        defer { s.shutdown() }
        s.load(recording)
        try await wait("analysis") {
            s.recordingMetrics.finished && s.player.currentItem?.status == .readyToPlay && !s.seekPending
        }
        let item = try XCTUnwrap(s.player.currentItem)
        XCTAssertEqual(s.audioTrackCount, 1)
        s.playInterval(start: 0.24, end: 0.40)
        try await wait("20 turns") { s.loop.iterations >= 20 && !s.seekPending }
        s.pause()
        XCTAssertTrue(s.player.currentItem === item)
        XCTAssertTrue(s.loop.isActive)
        XCTAssertLessThanOrEqual(s.loop.peakStartError, 0.002)
        XCTAssertEqual(item.forwardPlaybackEndTime.seconds, 0.40, accuracy: 0.002)
        s.seek(0.32)
        s.seek(0.30)
        s.seek(0.24)
        try await wait("scrub inside") { !s.seekPending }
        XCTAssertTrue(s.loop.isActive)
        XCTAssertEqual(s.time, 0.24, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(s.currentFrame).time, 0.24, accuracy: 0.002)
        XCTAssertEqual(s.caption?.text, "Loop words")
        s.seek(0.4)
        s.seek(0.8)
        s.seek(0.76)
        try await wait("scrub past end") { !s.seekPending }
        XCTAssertFalse(s.loop.isActive)
        XCTAssertTrue(s.loop.hasRange)
        XCTAssertFalse(item.forwardPlaybackEndTime.isValid)
        XCTAssertEqual(try XCTUnwrap(s.currentFrame).time, 0.76, accuracy: 0.002)
        let reaction = ReactionEvent(id: "a", start: 0.5, end: 2.50, label: .interested,
                                     topic: "test", evidence: .reviewer, anchor: nil)
        s.setSpeed(0.5)
        s.loopReaction(reaction)
        XCTAssertEqual(s.loop.start, 0)
        XCTAssertEqual(s.loop.end, s.duration)
        try await wait("lead-in") { !s.seekPending && s.playing }
        XCTAssertEqual(s.speed, 0.5)
        s.clearLoop()
        XCTAssertFalse(item.forwardPlaybackEndTime.isValid)
        s.playInterval(start: 0.24, end: 0.40, repeating: false)
        try await wait("one shot") { !s.seekPending && !s.loop.isActive && !s.playing }
        XCTAssertEqual(s.time, 0.40, accuracy: 0.002)
        s.playInterval(start: 0.24, end: 0.40)
        s.pause()
        try await wait("cancel pending resume") { !s.seekPending }
        XCTAssertFalse(s.playing)
        XCTAssertEqual(s.player.rate, 0)
        s.closeSource()
        XCTAssertFalse(s.loop.hasMarks)
        XCTAssertFalse(s.loop.isActive)
    }
}
