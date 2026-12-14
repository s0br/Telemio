#if DEBUG
import AVFoundation
import CryptoKit
import Foundation

/// A child-process-only QA harness. No sockets, capture permissions or credentials.
/// Each reply describes the actual state *after* the indicated Session operation.
@MainActor
final class ScenarioDriver {
    private let journey: WorkflowJourney
    private var s: Session { journey.session }
    private var sequence = 1
    private var generation = 0
    private var mediaDigest = ""
    private var savedDigest = ""
    private var stopped = false
    private var savedLabels: [String] = []
    private var savedCaptions: URL { journey.root.appending(path: "reviewed.json") }

    init(_ journey: WorkflowJourney) { self.journey = journey }

    private static func emit(_ result: [String: Any]) throws {
        var output = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        output.append(10)
        try FileHandle.standardOutput.write(contentsOf: output)
    }

    static func run() async -> Int32 {
        guard Bundle.main.bundleIdentifier == "dev.telemio.journey" else { return 2 }
        var current: ScenarioDriver?
        do {
            let journey = try WorkflowJourney()
            defer { journey.clean() }
            let driver = ScenarioDriver(journey)
            current = driver
            var line = Data()
            for try await byte in FileHandle.standardInput.bytes {
                if byte == 10 {
                    try emit(try await driver.step(line))
                    line.removeAll(keepingCapacity: true)
                } else {
                    guard line.count < 2048 else { throw ScenarioFailure.invalidCommand }
                    line.append(byte)
                }
            }
            guard line.isEmpty, driver.stopped else { throw ScenarioFailure.invalidState }
            return 0
        } catch {
            let failure = (error as? ScenarioFailure) ?? .fixture
            try? emit(["schemaVersion": 1, "sequence": current?.sequence ?? 1,
                       "generation": current?.generation ?? 0, "status": "failed", "error": failure.rawValue])
            return 1
        }
    }

    private func digest(_ url: URL) throws -> String {
        let base = journey.root.resolvingSymlinksInPath().standardizedFileURL
        let file = url.resolvingSymlinksInPath().standardizedFileURL
        guard file.path.hasPrefix(base.path + "/") else { throw ScenarioFailure.invalidCommand }
        return SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    private func ready() async throws {
        try await ScenarioAssertions.until(s) {
            self.s.mode == .recording && self.s.duration > 0 && !self.s.busy &&
                !self.s.seekPending && self.s.sheet == nil && self.s.recordingMetrics.finished
        }
        try ScenarioAssertions.require(s.recordingMetrics.video.state == .complete &&
                                       s.recordingMetrics.video.frames == 50 && !s.voice.points.isEmpty)
    }

    private func seek(_ target: Double) async throws {
        s.pause()
        s.clearLoop()
        s.seek(target)
        try await ScenarioAssertions.until(s) { !self.s.seekPending }
        try ScenarioAssertions.checkSeek(request: target, playhead: s.time, frame: s.currentFrame?.time)
        s.compare()
        defer { s.dismiss() }
        try await ScenarioAssertions.until(s) { self.s.compareImages.count == 2 || !self.s.compareError.isEmpty }
        try ScenarioAssertions.require(s.compareImages.count == 2 && s.compareTimes.count == 2)
        try ScenarioAssertions.checkSeek(request: target, playhead: s.time, frame: s.compareTimes.last)
    }

    private func relink() throws {
        guard try journey.store.history().isEmpty else { throw ScenarioFailure.invalidState }
        let legacy = "file:" + SourceIdentity.digest("private fixture")
        try journey.store.save(Review(sourceID: legacy, title: "Legacy fixture", notes: "Relinked"))
        guard let prior = try journey.store.history().first, s.canRelink(prior) else {
            throw ScenarioFailure.unavailable
        }
        s.linkConfirmed(prior)
        s.reviewToEdit = nil
        try ScenarioAssertions.require(s.activeReview?.id == "file:v2:" + mediaDigest && s.note == "Relinked")
    }

    private func save() throws {
        s.pause()
        s.clearLoop()
        s.note = "Scenario review"
        if s.marks.isEmpty { s.bookmark() }
        let accepted = s.reactionEvents.filter { $0.decision == .accepted }
        savedLabels = accepted.map { $0.label.rawValue }.sorted()
        let bytes = try TranscriptParser.export(s.lines)
        try bytes.write(to: savedCaptions, options: .atomic)
        s.choose(.notebook)
        s.save()
        guard s.sheet == nil, let saved = try journey.store.history().first,
              saved.notes == s.note, saved.bookmarks == s.marks, saved.id == "file:v2:" + mediaDigest,
              saved.milestones.allSatisfy({ $0.evidence.isEmpty }) else { throw ScenarioFailure.assertion }
        savedDigest = try digest(journey.root.appending(path: "archive/reviews.json"))
    }

    private func reopen() async throws {
        guard !savedDigest.isEmpty, let saved = try journey.store.history().first,
              saved.id == "file:v2:" + mediaDigest,
              try digest(journey.root.appending(path: "archive/reviews.json")) == savedDigest else {
            throw ScenarioFailure.invalidState
        }
        let copy = journey.root.appending(path: "moved-" + UUID().uuidString + ".mov")
        try FileManager.default.copyItem(at: journey.movie, to: copy)
        try ScenarioAssertions.require(try digest(copy) == mediaDigest)
        s.closeSource()
        try ScenarioAssertions.require(s.reactionEvents.isEmpty && s.marks.isEmpty && s.selected == nil)
        s.choose(.history)
        s.reopen(saved, file: copy, captions: savedCaptions)
        try await ready()
        try ScenarioAssertions.require(s.activeReview?.id == saved.id && s.note == saved.notes &&
                                       s.marks == saved.bookmarks && !s.transcriptChanged)
        let restored = s.reactionEvents.filter { $0.decision == .accepted }.map { $0.label.rawValue }.sorted()
        try ScenarioAssertions.require(restored == savedLabels)
        try ScenarioAssertions.require(try digest(journey.root.appending(path: "archive/reviews.json")) == savedDigest)
    }

    private func replace() async throws {
        let other = journey.root.appending(path: "alternate.mov")
        var data = try Data(contentsOf: journey.movie)
        // Append a valid empty QuickTime "free" atom to change the media identity.
        data.append(contentsOf: [0, 0, 0, 8, 102, 114, 101, 101])
        try data.write(to: other, options: .withoutOverwriting)
        let next = try digest(other)
        try ScenarioAssertions.require(next != mediaDigest)
        s.load(Recording.local(other))
        try await ready()
        try ScenarioAssertions.require(s.activeReview == nil && s.note.isEmpty && s.lines.isEmpty &&
                                       s.reactionEvents.isEmpty && s.selected == nil && !s.loop.isActive)
        mediaDigest = next
    }

    func step(_ data: Data) async throws -> [String: Any] {
        let command = try ScenarioCommand.parse(data, sequence: sequence, generation: generation)
        guard !stopped, command.op == .open ? sequence == 1 : s.mode == .recording else {
            throw ScenarioFailure.invalidState
        }
        var result: [String: Any] = [:]
        switch command.op {
        case .open:
            try journey.fixtures()
            mediaDigest = try digest(journey.movie)
            guard s.acceptDrop([journey.movie, journey.captions]) else { throw ScenarioFailure.fixture }
            try await ready()
            try ScenarioAssertions.require(s.lines.count == 4)
            generation += 1
        case .play:
            let origin = s.time
            guard !s.playing, origin < s.duration - 0.3 else { throw ScenarioFailure.invalidState }
            s.togglePlayback()
            try await ScenarioAssertions.until(s) { self.s.playing && self.s.time >= origin + 0.1 }
        case .pause:
            s.pause()
            s.clearLoop()
            try await ScenarioAssertions.until(s) { !self.s.seekPending }
        case .seek:
            guard let seconds = command.seconds else { throw ScenarioFailure.invalidCommand }
            try await seek(seconds)
        case .select:
            guard let track = command.index,
                  track == 0 || s.currentFrame?.faces.contains(where: { $0.id == track }) == true else {
                throw ScenarioFailure.unavailable
            }
            s.inspectTrack(track == 0 ? nil : track)
            try ScenarioAssertions.require((s.selected ?? 0) == track)
        case .assign:
            guard let index = command.index, s.lines.indices.contains(index),
                  let role = command.value.flatMap(MeetingRole.init(rawValue:)) else {
                throw ScenarioFailure.invalidState
            }
            let speaker = s.lines[index].speaker
            s.assign(speaker, to: role)
            try ScenarioAssertions.require(s.role(of: speaker) == role)
            result["role"] = role.rawValue
        case .correct:
            guard let index = command.index, s.lines.indices.contains(index) else { throw ScenarioFailure.invalidState }
            let revision = s.transcriptRevision
            let words = "Setup has been frustrating, but I’m interested in a pilot."
            s.setCaption(at: index, speaker: s.lines[index].speaker, text: words)
            try ScenarioAssertions.require(s.transcriptRevision != revision && s.lines[index].text == words)
        case .react, .loop:
            guard let event = s.reactionEvents.first(where: { $0.label.rawValue == command.value }) else {
                throw ScenarioFailure.unavailable
            }
            if command.op == .react {
                let before = s.coach.milestones
                s.reviewReaction(event, decision: .accepted)
                try ScenarioAssertions.require(s.reactionEvents.contains(where: {
                    $0.id == event.id && $0.decision == .accepted
                }) && s.coach.milestones == before)
            } else {
                s.loopReaction(event)
                try await ScenarioAssertions.until(s) { self.s.loop.isActive && !self.s.seekPending && self.s.playing }
                guard let start = s.loop.start, let end = s.loop.end else { throw ScenarioFailure.assertion }
                // Observe a real wrap, without assuming a particular drawing cadence.
                let middle = (start + end) / 2
                try await ScenarioAssertions.until(s) { self.s.time > middle && !self.s.seekPending }
                try await ScenarioAssertions.until(s) { self.s.time < middle && !self.s.seekPending && self.s.playing }
                result["wrapped"] = true
            }
        case .search:
            guard let term = command.value else { throw ScenarioFailure.invalidCommand }
            let index = MomentIndex(lines: s.lines, events: s.events, marks: s.marks, duration: s.duration, live: false)
            let matches = index.matches(.captions, query: term)
            result["matches"] = matches.count
            if let first = matches.first { result["leadIn"] = first.leadIn }
        case .goal:
            guard let goal = command.value else { throw ScenarioFailure.invalidCommand }
            s.goalsEnabled = true
            s.goal = goal
            try await ScenarioAssertions.until(s) { self.s.endCoach.status != "Updating evidence" }
            result["goal"] = s.goal
        case .relink:
            try relink()
        case .save:
            try save()
            result["archiveHash"] = savedDigest
        case .reopen:
            try await reopen()
            result["archiveHash"] = savedDigest
            generation += 1
        case .replace:
            try await replace()
            generation += 1
        case .stop:
            s.closeSource()
            try ScenarioAssertions.require(s.mode == .idle && !s.playing && s.player.currentItem == nil &&
                                           s.lines.isEmpty && s.selected == nil && !s.loop.isActive)
            stopped = true
            generation += 1
        }

        result["schemaVersion"] = 1
        result["sequence"] = sequence
        result["generation"] = generation
        result["op"] = command.op.rawValue
        result["status"] = "passed"
        result["mode"] = s.mode == .recording ? "recording" : "idle"
        result["playhead"] = s.time
        result["framePTS"] = s.currentFrame?.time
        result["frames"] = s.recordingMetrics.video.frames
        result["captions"] = s.lines.count
        result["selected"] = s.selected ?? 0
        result["playing"] = s.playing
        result["loop"] = s.loop.isActive
        result["hasBuyer"] = s.endCoach.hasCounterparty
        result["milestones"] = s.endCoach.milestones.count
        result["bookmarks"] = s.marks.count
        result["reactions"] = s.reactionEvents.map { $0.label.rawValue }.sorted()
        result["accepted"] = s.reactionEvents.filter { $0.decision == .accepted }.map { $0.label.rawValue }.sorted()
        result["mediaHash"] = stopped ? nil : mediaDigest
        sequence += 1
        return result
    }
}
#endif
