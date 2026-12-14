import AVFoundation
import XCTest
@testable import Telemio

final class AudioTrackTests: XCTestCase {
    func testWindowMasksAndKnownPauseBoundaries() throws {
        let phase = 2.0 * Double.pi * 200.0 / 16_000.0
        let tone: [Float] = (0..<1600).map { Float(0.4 * sin(Double($0) * phase)) }
        let quiet = Array(repeating: Float(0), count: 8_000)
        let pcm: [Float] = tone + quiet + tone
        let points = VoiceEngine().push(pcm, at: 0.4)
        XCTAssertEqual(points.compactMap(\.usablePitch).count, 2)
        XCTAssertEqual(points.filter { $0.flags.contains(.digitalSilence) }.count, 5)
        XCTAssertTrue(points[1...5].allSatisfy { $0.levelDB == nil && $0.pitchHz == nil })
        let report = AcousticReport.build(points: points, lines: [], through: 2)
        let interval = try XCTUnwrap(report.pauses.first)
        XCTAssertEqual(interval.lowerBound, 0.5, accuracy: 0.001)
        XCTAssertEqual(interval.upperBound, 1, accuracy: 0.001)
        var broken = pcm
        broken[4000] = .nan
        let bad = VoiceEngine().push(broken, at: 0.4)
        XCTAssertEqual(bad[2].flags, .invalid)
        XCTAssertTrue(AcousticReport.build(points: bad, lines: [], through: 2).pauses.isEmpty)
        var clipped = tone
        clipped[10] = 1
        let clip = try XCTUnwrap(VoiceEngine().push(clipped, at: 0).first)
        XCTAssertEqual(clip.flags, .clipped)
        XCTAssertNil(clip.usablePitch)
        XCTAssertNil(clip.harmonicityDB)
    }

    func testStereoInversionDoesNotCreatePitch() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 2))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3200))
        pcm.frameLength = pcm.frameCapacity
        let data = try XCTUnwrap(pcm.floatChannelData)
        for i in 0..<3200 {
            data[0][i] = Float(0.25 * sin(Double(i) * (Double.pi / 40.0)))
            data[1][i] = -data[0][i]
        }
        let mono = try XCTUnwrap(LivePCMConverter().convert(pcm, at: 0))
        let windows = VoiceEngine().push(mono.samples, at: 0)
        XCTAssertFalse(windows.isEmpty)
        XCTAssertTrue(windows.allSatisfy { $0.pitchHz == nil })
    }

    private func fixture(format: String = "pcm_s16le") throws -> URL {
        guard let tool = FFmpegAudio.installed else { throw XCTSkip("FFmpeg is needed to generate the two-track fixture") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let process = Process()
        process.executableURL = tool
        process.arguments = ["-nostdin", "-v", "error",
            "-f", "lavfi", "-i", "color=c=black:size=160x120:rate=10:duration=2",
            "-f", "lavfi", "-i", "sine=frequency=200:sample_rate=16000:duration=1",
            "-itsoffset", "0.5", "-f", "lavfi", "-i", "sine=frequency=320:sample_rate=16000:duration=1",
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "mjpeg", "-c:a", format, url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return url
    }

    private func assertTone(_ points: [VoicePoint], hz: Double, firstEnd: Double, accuracy: Double = 0.001) throws {
        XCTAssertEqual(try XCTUnwrap(points.first).time, firstEnd, accuracy: accuracy)
        let pitches = points.compactMap(\.pitchHz)
        XCTAssertGreaterThanOrEqual(pitches.count, 9)
        for value in pitches { XCTAssertEqual(value, hz, accuracy: 2) }
    }

    func testIndependentStreamsAndMissingTrack() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        var first = [VoicePoint](), second = [VoicePoint]()
        try await VoiceScan.run(url) { first += $0 }
        try await VoiceScan.run(url, trackIndex: 1) { second += $0 }
        try assertTone(first, hz: 200, firstEnd: 0.1)
        try assertTone(second, hz: 320, firstEnd: 0.6)
        for index in [-1, 2] {
            do {
                try await AudioReader.readPCM(url, trackIndex: index) { _, _ in XCTFail("Unexpected audio") }
                XCTFail("Expected a missing track error")
            } catch AudioReader.Failure.missingTrack {}
        }
    }

    func testCompressedFallbackSelectsContainerID() async throws {
        let url = try fixture(format: "aac")
        defer { try? FileManager.default.removeItem(at: url) }
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        let target = try XCTUnwrap(tracks.last)
        try await FFmpegAudio.decode(url, trackID: target.trackID) { pcm in
            var points = [VoicePoint]()
            try await VoiceScan.run(pcm) { points += $0 }
            // AAC priming at 16 kHz can consume one 64 ms packet.
            try self.assertTone(points, hz: 320, firstEnd: 0.6, accuracy: 0.07)
        }
    }

    @MainActor
    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<1000 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CocoaError(.fileReadUnknown)
    }

    @MainActor
    func testSessionSwitchClearsOldAudioAndRestoresEdits() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.player.isMuted = true
        session.load(.local(url))
        try await wait { session.recordingMetrics.finished }
        XCTAssertEqual(session.audioTrackCount, 2)
        try assertTone(session.voice.points, hz: 200, firstEnd: 0.1)
        let cue = TranscriptLine(start: 0, end: 1, speaker: "A", text: "First track only")
        session.lines = [cue]
        session.me = "A"
        session.setCaption(at: 0, speaker: "A", text: "Corrected text")
        XCTAssertTrue(session.canUndoTranscript)
        session.selectAudioTrack(1)
        XCTAssertFalse(session.canUndoTranscript)
        XCTAssertEqual(session.audioTrackIndex, 1)
        XCTAssertTrue(session.lines.isEmpty)
        XCTAssertEqual(session.me, "")
        XCTAssertTrue(session.voice.points.isEmpty)
        session.selectAudioTrack(0)
        XCTAssertEqual(session.lines.first?.text, "Corrected text")
        XCTAssertTrue(session.canUndoTranscript)
        session.undoTranscriptEdit()
        XCTAssertEqual(session.lines, [cue])
        XCTAssertEqual(session.me, "A")
        session.selectAudioTrack(1)
        try await wait { session.recordingMetrics.finished }
        try assertTone(session.voice.points, hz: 320, firstEnd: 0.6)
        let item = try XCTUnwrap(session.player.currentItem)
        let active = try await item.asset.loadTracks(withMediaType: .audio)
        let original = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        XCTAssertEqual(active.map(\.trackID), [try XCTUnwrap(original.last).trackID])
        let duration = try await item.asset.load(.duration)
        XCTAssertEqual(duration.seconds, 2, accuracy: 0.001)
        session.selectAudioTrack(2)
        XCTAssertEqual(session.audioTrackIndex, 1)
        XCTAssertTrue(session.player.currentItem === item)
        session.closeSource()
        XCTAssertEqual(session.audioTrackCount, 0)
        XCTAssertTrue(session.voice.points.isEmpty)
    }

    @MainActor
    func testReviewBindsAnchorsAndReopenToSecondStream() async throws {
        let url = try fixture()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: dir) }
        let store = ReviewStore(directory: dir)
        let s = Session(store: store)
        defer { s.shutdown() }
        s.player.isMuted = true
        s.load(.local(url))
        try await wait { s.recordingMetrics.finished }
        s.selectAudioTrack(1)
        try await wait { s.recordingMetrics.finished }
        let line = TranscriptLine(start: 0.5, end: 1, speaker: "A", text: "I'll send the quote.")
        s.lines = [line]
        s.decision = SalesCommitment(action: "Send quote", evidence: [SalesAnchor(line)], verified: true)
        s.save()
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.audioTrackIndex, 1)
        s.selectAudioTrack(0)
        s.lines = [line]
        XCTAssertTrue(s.transcriptChanged)
        XCTAssertFalse(s.canShowSavedEvidence)
        s.choose(.history)
        s.seekArchivedEvidence(SalesAnchor(line), in: saved)
        XCTAssertEqual(s.sheet, .history)
        s.dismiss()
        s.goalsEnabled = false
        s.note = "Notes from track one"
        s.save()
        let updated = try XCTUnwrap(store.history().first)
        XCTAssertEqual(updated.notes, s.note)
        XCTAssertEqual(updated.audioTrackIndex, 1)
        XCTAssertEqual(updated.commitment, saved.commitment)
        s.closeSource()
        s.load(.local(url))
        try await wait { s.recordingMetrics.finished }
        XCTAssertEqual(s.audioTrackIndex, 1)
        try assertTone(s.voice.points, hz: 320, firstEnd: 0.6)
        s.closeSource()
        s.choose(.history)
        s.reopen(updated, file: url)
        try await wait { s.mode == .recording && s.recordingMetrics.finished }
        XCTAssertEqual(s.audioTrackIndex, 1)
    }

    @MainActor
    func testCLISelectionIncludesTrackAndPreservesSeek() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        for value in ["0", "-1", "foo"] {
            XCTAssertThrowsError(try MetricsCommand.Options([url.path, "--audio-track", value]))
        }
        let result = await MetricsCommand.run([url.path, "--audio-track", "2", "--seek", "1.4,0.7", "--timeout", "20"])
        XCTAssertEqual(result.code, 0, result.json)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
        let audio = try XCTUnwrap(report["audio"] as? [String: Any])
        XCTAssertEqual(audio["selectedTrack"] as? Int, 2)
        XCTAssertEqual(audio["trackCount"] as? Int, 2)
        XCTAssertEqual(try XCTUnwrap(audio["firstWindowEnd"] as? Double), 0.6, accuracy: 0.001)
        let missing = await MetricsCommand.run([url.path, "--audio-track", "3", "--timeout", "20"])
        XCTAssertNotEqual(missing.code, 0)
    }
}
