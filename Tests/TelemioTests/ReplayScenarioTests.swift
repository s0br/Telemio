import AVFoundation
import XCTest
@testable import Telemio

/// Test-only commands drive the same Session as Desk. No window, permission prompt or account is used.
final class ReplayScenarioTests: XCTestCase {
    private enum Failure: Error {
        case fixtureEncoder, timeout(String), playbackFailed, invalidFixture
    }

    @MainActor
    private func wait(_ operation: String, seconds: Double = 20, until ready: () -> Bool) async throws {
        let limit = CACurrentMediaTime() + seconds
        while !ready() {
            guard CACurrentMediaTime() < limit else { throw Failure.timeout(operation) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func open(_ movie: Recording, in session: Session) async throws {
        session.player.isMuted = true
        session.load(movie)
        try await wait("open and scan", seconds: 90) {
            session.mode != .recording || (session.recordingMetrics.finished &&
                session.player.currentItem?.status != .unknown && !session.seekPending)
        }
        XCTAssertEqual(session.mode, .recording)
        XCTAssertEqual(session.recordingMetrics.video.state, .complete)
        guard session.player.currentItem?.status == .readyToPlay else { throw Failure.playbackFailed }
    }

    @MainActor
    private func seek(_ session: Session, to target: Double, framePTS: Double,
                      caption: String?) async throws {
        session.seek(target)
        try await wait("seek") { !session.seekPending }
        XCTAssertEqual(session.time, target, accuracy: 0.002)
        XCTAssertEqual(session.player.currentTime().seconds, target, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(session.currentFrame).time, framePTS, accuracy: 0.002)
        XCTAssertEqual(session.caption?.text, caption)
    }

    /// Independently specified clock: 40 frames at 10 Hz. Black until PTS 2, white from PTS 2.
    private func makeRecording(in dir: URL, alternate: Bool = false) throws -> Recording {
        guard let ffmpeg = FFmpegAudio.installed else { throw XCTSkip("FFmpeg fixture encoder unavailable") }
        let url = dir.appendingPathComponent(alternate ? "replacement.mov" : "clock.mov")
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i",
            "color=c=\(alternate ? "blue" : "black"):size=160x120:rate=10:duration=4",
            "-vf", "drawbox=c=white:t=fill:enable='gte(n,20)'", "-c:v", "mjpeg", url.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.fixtureEncoder }
        let captions = dir.appendingPathComponent("clock.srt")
        try """
        1
        00:00:00,200 --> 00:00:01,300
        Lee: Can we schedule the pilot on Monday?

        2
        00:00:02,000 --> 00:00:02,800
        Ari: Yes, that works.
        """.write(to: captions, atomically: true, encoding: .utf8)
        var recording = Recording.local(url)
        recording.transcript = try TranscriptParser.parse(captions)
        return recording
    }

    private func redChannel(_ image: CGImage) throws -> UInt8 {
        XCTAssertEqual(image.width, 160)
        XCTAssertEqual(image.height, 120)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return try XCTUnwrap(context.data).load(as: UInt8.self)
    }

    /// Set TELEMIO_COACH_MOVIE to run the same journey on a permitted
    /// captioned recording with at least one identifiable question.
    @MainActor
    func testCoachSeekPromptReplayAndSavedRating() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie: Recording
        if let path = ProcessInfo.processInfo.environment["TELEMIO_COACH_MOVIE"] {
            let url = URL(fileURLWithPath: path)
            var recording = Recording.local(url)
            recording.transcript = try TranscriptParser.parse(url.deletingPathExtension().appendingPathExtension("srt"))
            movie = recording
        } else {
            movie = try makeRecording(in: dir)
        }
        let store = ReviewStore(directory: dir)
        let session = Session(store: store)
        defer { session.shutdown() }
        session.options.goals = false
        try await open(movie, in: session)
        let turns = SalesIntelligence.analyze(session.lines, sellers: [], buyers: [], through: session.duration)
        let first = try XCTUnwrap(turns.first)
        XCTAssertNil(session.guidance.current)
        session.seek(first.line.end + 0.01)
        try await wait("completed turn") { !session.seekPending && session.guidance.current != nil }
        let cue = try XCTUnwrap(session.guidance.current)
        XCTAssertEqual(cue.line, first.line)
        XCTAssertEqual(cue.kind, first.kind)
        print("First coach prompt at \(cue.line.end) s, category \(cue.kind.rawValue)")
        session.choose(.assistant, coachLine: cue.line)
        let window = AssistantWindow(time: session.time, duration: session.duration, live: false, focus: session.coachLine)
        XCTAssertEqual(window.excerpt(session.lines, range: window.initial).lines, [cue.line])
        session.dismiss()
        session.guidance.rate(cue, helpful: true)
        await session.settleTake()
        session.save()
        let review = try XCTUnwrap(session.activeReview)
        XCTAssertEqual(review.coachingFeedback?.first?.anchor?.resolve(in: session.lines), cue.line)
        XCTAssertEqual(review.evidenceTrack, 0)
        session.replayTurn(cue.line)
        try await wait("playing turn") { !session.seekPending && session.loop.isActive && session.playing }
        XCTAssertFalse(session.loop.repeating)
        XCTAssertEqual(try XCTUnwrap(session.loop.start), max(0, cue.line.start - 2), accuracy: 0.002)
        session.pause()
        session.seek(cue.line.end + 0.01)
        session.seek(0)
        try await wait("coalesced coach rewind") { !session.seekPending }
        await session.guidance.wait()
        XCTAssertNil(session.guidance.current)
    }

    @MainActor
    func testRelinkCorrectAndReopenLabelledActions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = try makeRecording(in: dir)
        let store = ReviewStore(directory: dir)
        let original = Session(store: store)
        defer { original.shutdown() }
        try await open(movie, in: original)
        let turns = original.lines.map(SalesAnchor.init)
        XCTAssertEqual(turns.map(\.start), [0.2, 2])
        let legacy = Review(sourceID: "file:" + SourceIdentity.digest("legacy"), title: "Clock",
                            goal: "Start a pilot", commitment: SalesCommitment(action: "Review pilot",
                                evidence: turns, verified: true),
                            transcriptDigest: SourceIdentity.transcript(original.lines),
                            additionalActions: [SalesCommitment(action: "Check date", evidence: turns, verified: true)])
        try store.save(legacy)
        original.choose(.history)
        let old = try XCTUnwrap(original.history.first)
        XCTAssertTrue(original.canRelink(old))
        original.linkConfirmed(old)
        var edit = try XCTUnwrap(original.reviewToEdit)
        XCTAssertNotEqual(edit.id, old.id)
        XCTAssertEqual(edit.feedback, old.feedback)
        edit.otherSteps[0].owner = "Ari"
        edit.otherSteps[0].verified = false
        original.seekArchivedEvidence(turns[1], in: edit)
        try await wait("archived evidence") { !original.seekPending }
        XCTAssertEqual(original.time, 2, accuracy: 0.002)
        XCTAssertEqual(original.caption?.text, "Yes, that works.")
        original.choose(.history)
        var resumed = try XCTUnwrap(original.reviewToEdit)
        XCTAssertEqual(resumed.otherSteps.first?.owner, "Ari")
        XCTAssertFalse(resumed.readyToSave)
        resumed.otherSteps[0].verified = true
        resumed.followUpStatus = .waiting
        original.persist(resumed)
        original.shutdown()

        let next = Session(store: store)
        defer { next.shutdown() }
        try await open(movie, in: next)
        XCTAssertEqual(next.followUp, .waiting)
        XCTAssertEqual(next.salesOutcome, .unknown)
        var reopened = try XCTUnwrap(next.activeReview)
        XCTAssertEqual(reopened.otherSteps.first?.owner, "Ari")
        XCTAssertEqual(reopened.feedback?.suffix(3).map(\.kind), [.corrected, .confirmed, .followUp])
        reopened.salesOutcome = .won
        next.persist(reopened)
        XCTAssertEqual(try store.history().first?.salesOutcome, .won)
        next.setCaption(at: 1, speaker: "Ari", text: "A different reply.")
        next.choose(.history)
        next.seekArchivedEvidence(turns[0], in: try XCTUnwrap(next.activeReview))
        XCTAssertEqual(next.sheet, .history)
        XCTAssertFalse(next.message.isEmpty)
        let raw = try String(contentsOf: dir.appendingPathComponent("reviews.json"), encoding: .utf8)
        XCTAssertFalse(raw.contains("Can we schedule the pilot"))
        XCTAssertFalse(raw.contains("Yes, that works."))
    }

    @MainActor
    func testTimedReplayRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = try makeRecording(in: dir)
        let store = ReviewStore(directory: dir)
        let session = Session(store: store)
        defer { session.shutdown() }
        try await open(movie, in: session)
        XCTAssertEqual(session.duration, 4, accuracy: 0.002)
        XCTAssertEqual(session.recordingMetrics.video.frames, 40)
        XCTAssertEqual(session.recordingMetrics.audio, .noTrack)
        XCTAssertEqual(session.recordingMetrics.video.peakFaces, 0)
        XCTAssertTrue(session.history.isEmpty)

        session.togglePlayback()
        try await wait("play") { session.time > 0.1 }
        XCTAssertTrue(session.playing)
        session.pause()
        XCTAssertFalse(session.playing)
        XCTAssertEqual(session.player.rate, 0)
        try await seek(session, to: 0.5, framePTS: 0.5, caption: "Can we schedule the pilot on Monday?")
        session.step(1)
        try await wait("one frame") { !session.seekPending }
        XCTAssertEqual(session.time, 0.6, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(session.currentFrame).time, 0.6, accuracy: 0.002)
        XCTAssertFalse(session.playing)
        session.step(-1)
        try await wait("previous frame") { !session.seekPending }
        XCTAssertEqual(session.time, 0.5, accuracy: 0.002)
        try await seek(session, to: 0, framePTS: 0, caption: nil)
        session.step(-1)
        XCTAssertFalse(session.seekPending)
        XCTAssertEqual(session.time, 0)
        try await seek(session, to: 3.9, framePTS: 3.9, caption: nil)
        session.step(1)
        XCTAssertFalse(session.seekPending)
        XCTAssertEqual(session.time, 3.9, accuracy: 0.002)
        try await seek(session, to: 0.5, framePTS: 0.5, caption: "Can we schedule the pilot on Monday?")
        session.setSpeed(0.5)
        session.togglePlayback()
        try await wait("half speed") { session.time > 0.7 }
        XCTAssertEqual(session.player.rate, 0.5)
        session.pause()
        session.seek(3.5)
        session.seek(0.1)
        try await seek(session, to: 2.45, framePTS: 2.4, caption: "Yes, that works.")
        XCTAssertNil(session.selected)
        session.showDetails = false
        session.showHUD = false
        XCTAssertFalse(session.showHUD)
        session.showHUD = true
        XCTAssertFalse(session.showDetails)
        session.compare()
        try await wait("compare") { session.compareImages.count == 2 || !session.compareError.isEmpty }
        XCTAssertEqual(session.sheet, .compare)
        XCTAssertEqual(session.compareTimes, [1.4, 2.4])
        XCTAssertEqual(session.compareImages.count, 2)
        XCTAssertLessThan(try redChannel(XCTUnwrap(session.compareImages.first)), 12)
        XCTAssertGreaterThan(try redChannel(XCTUnwrap(session.compareImages.last)), 240)
        session.dismiss()

        session.choose(.moments)
        let index = MomentIndex(lines: session.lines, events: session.events, marks: session.marks,
                                duration: session.duration, live: false, audio: session.voice)
        XCTAssertEqual(index.matches(.captions, query: "pilot").map(\.time), [0.2])
        session.dismiss()
        session.bookmark()
        let mark = try XCTUnwrap(session.marks.first)
        XCTAssertEqual(mark.time, 2.45, accuracy: 0.002)
        session.choose(.transcript)
        session.setCaption(at: 0, speaker: "Lee", text: "Can we schedule the pilot on Tuesday?")
        session.dismiss()
        session.goal = "Start a pilot"
        session.assign("Lee", to: .selfSpeaker)
        session.assign("Ari", to: .buyer)
        XCTAssertEqual(session.coach.commitment?.stage, .proposed)
        try await seek(session, to: 3.3, framePTS: 3.3, caption: nil)
        XCTAssertEqual(session.coach.commitment?.stage, .accepted)
        session.choose(.notebook)
        XCTAssertFalse(session.decision.verified)
        XCTAssertEqual(session.decision.deadline, "Tuesday")
        XCTAssertEqual(session.decision.evidence.map(\.end), [1.3, 2.8])
        session.decision.verified = true
        session.salesOutcome = .followUp
        let updated = try TranscriptParser.export(session.lines)
        session.save()
        XCTAssertNil(session.sheet)
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertTrue(saved.commitment?.verified == true)
        XCTAssertEqual(saved.bookmarks, [mark])
        XCTAssertTrue(saved.milestones.allSatisfy { $0.evidence.isEmpty })
        session.closeSource()
        session.shutdown()
        XCTAssertNil(session.player.currentItem)

        // Read a new Session and a new store from disk. The original transcript must
        // trigger review until the corrected, explicitly exported file is reattached.
        let next = Session(store: ReviewStore(directory: dir))
        defer { next.shutdown() }
        try await open(movie, in: next)
        XCTAssertTrue(next.decisionNeedsReview)
        XCTAssertEqual(next.marks, [mark])
        XCTAssertEqual(next.salesOutcome, .followUp)
        XCTAssertEqual(next.time, 3.3, accuracy: 0.002)
        let corrected = dir.appendingPathComponent("corrected.json")
        try updated.write(to: corrected, options: .withoutOverwriting)
        var revised = movie
        revised.transcript = try TranscriptParser.parse(corrected)
        try await open(revised, in: next)
        XCTAssertFalse(next.decisionNeedsReview)
        XCTAssertEqual(next.decision.evidence.compactMap { $0.resolve(in: next.lines) }, revised.transcript)

        let copy = dir.appendingPathComponent("renamed.mov")
        try FileManager.default.copyItem(at: movie.url, to: copy)
        next.choose(.history)
        next.reopen(saved, file: copy, captions: corrected)
        try await wait("reopen verified copy") {
            next.sheet == nil && next.recordingMetrics.finished && !next.seekPending
        }
        XCTAssertEqual(next.activeReview?.id, saved.id)
        XCTAssertEqual(next.time, 3.3, accuracy: 0.002)
        XCTAssertFalse(next.decisionNeedsReview)
        XCTAssertEqual(next.decision, saved.commitment)

        let other = try makeRecording(in: dir, alternate: true).url
        next.compare()
        next.seek(1.1)
        try await open(.local(other), in: next)
        XCTAssertTrue(next.lines.isEmpty && next.marks.isEmpty && next.compareImages.isEmpty)
        XCTAssertNil(next.activeReview)
        XCTAssertEqual(next.decision, SalesCommitment())
        XCTAssertEqual(next.time, 0, accuracy: 0.002)
        next.load(movie)
        next.closeSource()
        XCTAssertEqual(next.mode, .idle)
        XCTAssertFalse(next.analyzing || next.seekPending)
        next.shutdown()
        XCTAssertNil(next.player.currentItem)
        XCTAssertTrue(next.trace.isEmpty && next.lines.isEmpty)
        XCTAssertEqual(try store.history().count, 1)
    }

    /// Positive selection needs a real, local, caller-approved short clip. A color
    /// clock cannot prove face tracking. No user review history is loaded or changed.
    @MainActor
    func testSelectDetectedTrack() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["TELEMIO_TRACK_FIXTURE"], !path.isEmpty else {
            throw XCTSkip("Real track selection unavailable without TELEMIO_TRACK_FIXTURE")
        }
        guard path.hasPrefix("/"), let seconds = Double(env["TELEMIO_TRACK_SECONDS"] ?? "0"),
              seconds.isFinite, seconds >= 0, FileManager.default.isReadableFile(atPath: path) else {
            throw Failure.invalidFixture
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = Session(readHistory: false, store: ReviewStore(directory: dir))
        defer { session.shutdown() }
        try await open(.local(URL(fileURLWithPath: path)), in: session)
        guard seconds < session.duration else { throw Failure.invalidFixture }
        session.seek(seconds)
        try await wait("select track") { !session.seekPending }
        XCTAssertEqual(session.time, seconds, accuracy: 0.002)
        let frame = try XCTUnwrap(session.stageFrame)
        XCTAssertLessThanOrEqual(frame.time, session.time)
        let face = try XCTUnwrap(frame.faces.first)
        session.selected = face.id
        session.showHUD = true
        session.showDetails = false
        XCTAssertEqual(session.selected, face.id)
        XCTAssertTrue(session.filtered.allSatisfy { $0.track == face.id })
        session.closeSource()
        XCTAssertNil(session.selected)
        XCTAssertNil(session.stageFrame)
    }
}
