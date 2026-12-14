#if DEBUG
import AppKit
import SwiftUI

/// The packaged journey never accepts a caller-supplied recording or archive.
/// The non-window path also runs in XCTest using exactly the same fixture.
@MainActor
final class WorkflowJourney {
    struct Failure: Error { let stage: String }
    let root: URL
    let store: ReviewStore
    let session: Session
    private(set) var checks = [String]()
    var movie: URL { root.appending(path: "pattern.mov") }
    var captions: URL { root.appending(path: "captions.json") }
    var webm: URL { root.appending(path: "pattern.webm") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "Telemio-journey-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        store = ReviewStore(directory: root.appending(path: "archive"))
        session = Session(store: store)
        session.player.isMuted = true
    }

    func clean() {
        session.shutdown()
        try? FileManager.default.removeItem(at: root)
    }

    func check(_ stage: String, _ condition: Bool) throws {
        guard condition else { throw Failure(stage: stage) }
        checks.append(stage)
    }

    func validate(desktop: Bool) throws {
        var required: Set<String> = ["pairedDrop", "media", "preview", "restored", "cancelled", "noClobber",
                                     "stopInSheet", "batch", "batchUndo", "transcriptPreview", "reactionEvidence",
                                     "reactionAccepted", "reactionDismissed", "reactionUndo", "reactionRestored",
                                     "reviewerMark", "anchorCleared", "persist", "goalEvidence"]
        if desktop {
            required.formUnion(["sources.snapshot", "recording.snapshot", "transcript.snapshot", "reactions.snapshot",
                                "singleTranscript", "transcriptClosed", "commitSpeaker", "consentCleared",
                                "noDirectSend", "unapproved", "sendAvailable", "previewClosed",
                                "query", "stopKey", "hidden", "compact", "detailed", "detailDisabled",
                                "reviewEdited", "markCancelled", "topicRejected", "reaction.loop.range",
                                "reaction.replay.range", "historyVisible", "saveClosed", "inspectorHidden"])
        } else {
            required.formUnion(["badBatch", "staleBatch", "staleExport", "badInterval", "comparisonTiming"])
        }
        if let missing = required.subtracting(checks).sorted().first { throw Failure(stage: "missing." + missing) }
    }

    func wait(_ stage: String, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !done() {
            guard ContinuousClock.now < deadline else { throw Failure(stage: stage) }
            try await Task.sleep(for: .milliseconds(30))
        }
        checks.append(stage)
    }

    func fixtures() throws {
        guard let tool = FFmpegAudio.installed else { throw Failure(stage: "ffmpeg") }
        let make = Process()
        make.executableURL = tool
        make.environment = ["PATH": "/usr/bin:/bin"]
        make.standardInput = FileHandle.nullDevice
        make.arguments = ["-nostdin", "-n", "-v", "error",
                          "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=5",
                          "-f", "lavfi", "-i", "sine=frequency=200:sample_rate=16000:duration=5",
                          "-c:v", "mjpeg", "-c:a", "pcm_s16le", movie.path,
                          "-c:v", "libvpx", "-deadline", "realtime", "-an", webm.path]
        try make.run()
        make.waitUntilExit()
        try check("fixture", make.terminationStatus == 0)
        let lines = [TranscriptLine(start: 0.1, end: 0.9, speaker: "Ada", text: "Can we meet Friday at 10?"),
                     TranscriptLine(start: 1.1, end: 1.8, speaker: "Bob", text: "Yes, that works for us."),
                     TranscriptLine(start: 2.5, end: 3, speaker: "Bob", text: "Our budget is ready."),
                     TranscriptLine(start: 4, end: 4.9, speaker: "Ada", text: "Later private turn")]
        try TranscriptParser.export(lines).write(to: captions, options: .withoutOverwriting)
    }

    func loadFixture() async throws {
        try check("emptyArchive", session.mode == .idle && session.history.isEmpty)
        try check("rejectCaptionsAlone", !session.acceptDrop([captions]))
        try check("pairedDrop", session.acceptDrop([captions, movie]))
        try await wait("ready") { session.duration >= 4.9 && session.recordingMetrics.finished }
        try check("media", session.mode == .recording && session.lines.count == 4 && !session.voice.points.isEmpty)
    }

    /// A deterministic recorded turn, independent of the real language
    /// recognizer. The desktop runner drives the editor after this setup.
    func prepareReaction() throws {
        let s = session
        guard s.lines.count == 4, !s.seekPending, abs(s.time - 3.5) < 0.02 else {
            throw Failure(stage: "reactionFixture")
        }
        s.setCaption(at: 2, speaker: "Bob", text: "I am interested in the budget.")
        try check("reactionEvidence", s.reactionEvents.count == 1 && s.reactionEvents[0].label == .interested
                  && s.reactionEvents[0].decision == .suggested && s.reactionEvents[0].track == nil)
    }

    func correctionChecks() throws {
        let s = session
        let original = s.lines
        let revision = s.transcriptRevision
        try check("badBatch", !s.assignTranscriptBatch([1, 99], name: "Guest", role: .buyer, revision: revision)
                  && s.lines == original && s.transcriptRevision == revision && !s.message.isEmpty)
        try check("batch", s.assignTranscriptBatch([1, 2], name: "Guest", role: .buyer, revision: revision)
                  && s.role(of: "Guest") == .buyer && s.lines.filter { $0.speaker == "Guest" }.count == 2)
        guard let preview = s.previewTranscript() else { throw Failure(stage: "transcriptPreview") }
        try check("transcriptPreview", preview.count == original.count &&
                  String(decoding: preview.data, as: UTF8.self).contains("Guest"))
        try check("staleBatch", !s.assignTranscriptBatch([1], name: "Other", role: nil, revision: revision)
                  && s.lines[1].speaker == "Guest" && !s.message.isEmpty)
        s.undoTranscriptEdit()
        try check("batchUndo", s.lines == original && s.role(of: "Guest") == .unassigned
                  && s.transcriptRevision != preview.revision)
        // The stale preview must be rejected before presenting a save panel.
        s.exportTranscript(preview)
        try check("staleExport", s.message.contains("Preview it again"))
        s.message = ""
    }

    func modelReactionChecks() throws {
        let s = session
        try prepareReaction()
        let event = s.reactionEvents[0]
        let goal = s.coach.milestones
        s.reviewReaction(event, decision: .accepted)
        try check("reactionAccepted", s.reactionEvents.first?.decision == .accepted && s.coach.milestones == goal)
        s.reviewReaction(event, decision: .dismissed)
        try check("reactionDismissed", s.reactionEvents.isEmpty)
        s.undoReaction()
        try check("reactionUndo", s.reactionEvents.first?.decision == .accepted)
        s.undoTranscriptEdit()
        try check("anchorCleared", s.reactionEvents.isEmpty && s.lines[2].text == "Our budget is ready.")
        s.message = ""
        s.playInterval(start: 4, end: 2)
        try check("badInterval", !s.loop.isActive && s.message.contains("two distinct points"))
        s.message = ""
    }

    func goalsAndHistory(_ window: NSWindow? = nil) async throws {
        let s = session
        s.assign("Ada", to: .selfSpeaker)
        s.assign("Bob", to: .buyer)
        try await wait("goalEvidence") { s.endCoach.hasCounterparty && !s.endCoach.milestones.isEmpty }
        s.annotateReaction(.curious, topic: "pilot", track: nil)
        try check("reviewerMark", s.reactionEvents.contains { $0.label == .curious && $0.evidence == .reviewer })
        s.note = "Reopen the reviewed pair"
        let count = s.marks.count
        if count == 0 { s.bookmark() }
        if let window {
            try await press("desk.notebook", in: window)
            try await wait("notebookVisible") { s.sheet == .notebook && window.attachedSheet != nil }
        } else { s.choose(.notebook) }
        try check("sheetGuard", !s.acceptDrop([movie]) && s.note == "Reopen the reviewed pair")
        if let window {
            try await press("goals.save", in: window, name: "Save review")
            try await wait("saveClosed") { s.sheet == nil && window.attachedSheet == nil }
        } else { s.save() }
        let saved = try store.history()
        try check("persist", saved.count == 1 && saved.first?.notes == s.note && saved.first?.bookmarks?.count == max(1, count)
                  && saved.first?.milestones.allSatisfy({ $0.evidence.isEmpty }) == true && s.sheet == nil)
        if let window {
            try await press("source.home", in: window)
            try await wait("homeVisible") { s.mode == .idle }
        } else { s.closeSource() }
        try check("cleared", s.mode == .idle && !s.busy && !s.converting && !s.analyzing && s.note.isEmpty &&
                  s.lines.isEmpty && s.marks.isEmpty && s.compareImages.isEmpty && s.assistantLines.isEmpty)
        if let window {
            try await press("source.history", in: window)
            try await wait("historyVisible") { s.sheet == .history && window.attachedSheet != nil }
        } else { s.choose(.history) }
        try check("reload", s.history.count == 1 && s.history.first?.id == saved[0].id)
        s.reopen(saved[0], file: movie, captions: captions)
        try await wait("reopen") {
            s.mode == .recording && s.duration > 0 && !s.busy && s.sheet == nil && !s.seekPending
                && s.recordingMetrics.finished
        }
        try check("restored", s.note == saved[0].notes && s.marks == saved[0].bookmarks &&
                  s.activeReview?.id == saved[0].id && !s.transcriptChanged)
        try check("reactionRestored", s.reviewedReactions.contains {
            $0.label == .curious && $0.topic == "pilot" && $0.decision == .accepted && $0.track == nil
        })
        s.closeSource()
    }

    func model() async throws {
        let s = session
        try fixtures()
        try await loadFixture()
        let index = MomentIndex(lines: s.lines, events: s.events, marks: s.marks, duration: s.duration, live: false)
        let hits = index.matches(.captions, query: "budget")
        try check("search", hits.count == 1 && hits.first?.leadIn == 1.5)
        s.seek(hits[0].leadIn)
        try await wait("seek") { !s.seekPending && abs(s.time - 1.5) < 0.02 }
        s.compare()
        try await wait("compare") { s.compareImages.count == 2 && s.compareTimes.count == 2 }
        try check("comparisonTiming", abs(s.compareTimes[1] - s.compareTimes[0] - 1) < 0.12)
        s.dismiss()
        s.seek(3.5)
        try await wait("cutoff") { !s.seekPending && abs(s.time - 3.5) < 0.02 }
        s.choose(.assistant)
        let excerpt = AssistantExcerpt(s.assistantLines, through: s.assistantTime, seconds: 120)
        let target = try LocalModel(port: "8080", model: "local")
        let request = try AssistantApproval(excerpt, signals: nil, question: "What changed?", destination: .local(target))
        try check("preview", request.preview.contains("budget") && !request.preview.contains("Later private turn")
                  && Data(request.preview.utf8) == request.request.httpBody)
        s.dismiss()
        try check("previewCleared", s.assistantLines.isEmpty && s.assistantVoice.isEmpty)
        try correctionChecks()
        try modelReactionChecks()
        try await goalsAndHistory()
        try await conversion()
        s.beginLiveReview(title: "Fixture only")
        s.choose(.moments)
        s.stopLive()
        try check("stopInSheet", s.liveEnded && s.sheet == nil && s.liveImage == nil)
        s.closeSource()
    }

    func conversion() async throws {
        let cancel = root.appending(path: "cancel.mp4"), output = root.appending(path: "play.mp4")
        let original = try Data(contentsOf: webm)
        session.convertSource(movie: webm, captions: nil, to: cancel)
        try check("conversionStarted", session.converting)
        session.cancelConversion()
        try check("cancelled", !session.converting && !FileManager.default.fileExists(atPath: cancel.path))
        session.convertSource(movie: webm, captions: captions, to: output)
        try await wait("replacement") { !session.converting && session.duration > 0 && session.mode == .recording }
        let fresh = try Data(contentsOf: webm)
        try check("noClobber", original == fresh && !FileManager.default.fileExists(atPath: cancel.path)
                  && session.lines.count == 4 && session.sheet == nil)
        session.closeSource()
    }
}
#endif
