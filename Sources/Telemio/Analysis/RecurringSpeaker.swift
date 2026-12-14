import Foundation

/// These are local timing observations on a single continuous video track.
/// They are never used to name a face or transfer a role between captions.
enum RecurringSpeaker {
    struct Turn: Sendable {
        let start, end: Double
        let track: Int
        let epoch: UInt64
        let speaker: String
        let confirmed: Bool
    }

    enum Assessment: Equatable, Sendable {
        case single
        case corroborated(total: Int, confirmed: Int)
        case conflict
    }

    struct Match: Sendable {
        let track: Int
        let assessment: Assessment
        let lastBox: CGRect
    }

    private enum SpeakerKey: Equatable { case blank, generic, named(String) }
    private static let window = 18.0, minGap = 0.5, maxTotal = 8
    private static let genericRoles: Set<String> = [
        "unknown", "unknown speaker", "unidentified", "unassigned", "unnamed", "anonymous", "none", "n/a", "na",
        "speaker", "buyer", "seller", "observer", "me", "self", "other",
        "host", "guest", "participant", "attendee", "customer", "client",
        "agent", "caller", "interviewer", "candidate", "moderator", "presenter", "local", "remote"
    ]

    static func assess(_ current: Turn, earlier: [Turn], through time: Double) -> Assessment {
        guard time.isFinite, isValid(current), current.end <= time, time - current.end < 8 else { return .conflict }
        let currentKey = classify(current.speaker)
        let recent = earlier.filter {
            isValid($0) && $0.epoch == current.epoch && $0.end <= current.end && current.end - $0.end <= window
        }
        guard !recent.contains(where: { $0.end > current.start }) else { return .conflict }
        var trackNames = Set<String>(), otherTrackNames = Set<String>()
        if case .named(let name) = currentKey { trackNames.insert(name) }
        for turn in recent {
            if case .named(let name) = classify(turn.speaker) {
                if turn.track == current.track { trackNames.insert(name) } else { otherTrackNames.insert(name) }
            }
        }
        if trackNames.count > 1 || !trackNames.isDisjoint(with: otherTrackNames) { return .conflict }
        guard currentKey != .generic else { return .single }
        let candidates = recent.filter {
            $0.track == current.track && $0.end <= current.start - minGap && classify($0.speaker) == currentKey
        }.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        var clusters: [(end: Double, confirmed: Bool)] = []
        for turn in candidates {
            if let last = clusters.last, turn.start < last.end + minGap {
                clusters[clusters.count - 1] = (max(last.end, turn.end), last.confirmed || turn.confirmed)
            } else {
                clusters.append((turn.end, turn.confirmed))
            }
        }
        guard !clusters.isEmpty else { return .single }
        let bounded = clusters.suffix(maxTotal - 1)
        let confirmed = bounded.reduce(0) { $0 + ($1.confirmed ? 1 : 0) }
        return .corroborated(total: 1 + bounded.count, confirmed: confirmed)
    }

    private static func isValid(_ turn: Turn) -> Bool {
        turn.start.isFinite && turn.end.isFinite && turn.start >= 0 && turn.end > turn.start &&
            turn.track > 0 && turn.epoch > 0
    }
    private static func classify(_ raw: String) -> SpeakerKey {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .blank }
        let norm = trimmed.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if genericRoles.contains(norm) { return .generic }
        let base = norm.trimmingCharacters(in: .decimalDigits).trimmingCharacters(in: CharacterSet(charactersIn: " _-#"))
        guard !base.isEmpty, !genericRoles.contains(base),
              norm.rangeOfCharacter(from: .letters) != nil else { return .generic }
        return .named(norm)
    }

    struct Continuity: Sendable, Equatable {
        var time: Double
        var box: CGRect

        mutating func advance(track: Int, epoch: UInt64, in trace: [AnalysisFrame]) -> Bool {
            guard let latest = trace.last, latest.time >= time else { return false }
            let pin = TrackPin(id: track, epoch: epoch)
            for frame in trace where frame.time > time {
                guard frame.time - time <= 0.25, let face = pin.face(in: frame),
                      face.hasLandmarks, (0.5...1).contains(face.quality),
                      FocusedAnalysis.overlap(box, face.box) >= 0.25 else { return false }
                box = face.box
                time = frame.time
            }
            return true
        }
    }

    /// Read only a bounded set of archived measurements, in chunks to avoid
    /// retaining every landmark point from high-frame-rate recordings.
    static func samples(in store: RecordedFrameStore, through time: Double) -> [MouthSynchronization.Snapshot] {
        var cursor = time
        var result: [MouthSynchronization.Snapshot] = []
        let lower = time - 26.001
        while !Task.isCancelled && cursor > lower && result.count < 3120 {
            let limit = min(240, 3120 - result.count)
            let frames = store.nearby(at: cursor, seconds: cursor - lower, maxFrames: limit)
            guard let first = frames.first else { break }
            for frame in frames.reversed() {
                result.append(.init(frame))
                if store.exact(at: frame.time)?.cut != false { return result.reversed() }
            }
            if frames.count < limit { break }
            cursor = first.time.nextDown
        }
        return result.reversed()
    }

    /// All work runs off the main actor, using measurements already in the
    /// replay cache or the opt-in mouth ring. A seek recomputes the same
    /// result without relying on the order in which the player was scrubbed.
    static func matches(lines: [TranscriptLine], links: [TurnLink],
                        frames: [MouthSynchronization.Snapshot], audio: VoiceTrace,
                        source: VoicePoint.Source, epoch: UInt64, through time: Double) -> [SalesAnchor: Match] {
        guard epoch > 0, time.isFinite, time >= 0, !frames.isEmpty else { return [:] }
        let lower = max(0, time - 26)
        let recent = lines.filter {
            $0.start.isFinite && $0.start >= lower && $0.end.isFinite && $0.end <= time &&
            $0.end > $0.start && $0.text.utf8.count <= 4096 && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // Abnormal caption density or crosstalk is a reason to abstain.
        guard !recent.isEmpty, recent.count <= 64 else { return [:] }
        let confirmed = Dictionary(grouping: links.filter {
            $0.anchor.start >= lower && $0.anchor.end <= time
        }, by: \.anchor)
        var previous: [Turn] = []
        var results: [SalesAnchor: Match] = [:]
        for line in recent.sorted(by: { $0.end < $1.end }) {
            if Task.isCancelled { return [:] }
            let anchor = SalesAnchor(line)
            let turn: Turn
            if let reviewed = confirmed[anchor] {
                // An invalid or duplicate reviewed link cannot silently
                // fall back to timing on another track.
                guard reviewed.count == 1, let link = reviewed.first,
                      link.track > 0, link.sampleTime >= line.start, link.sampleTime < line.end,
                      !lines.contains(where: { $0 != line && $0.start < line.end && $0.end > line.start }),
                      anchor.resolve(in: lines) == line,
                      let frame = frames.first(where: { $0.time == link.sampleTime && $0.sourceEpoch == epoch }),
                      let box = frame.uniqueBox(for: link.track),
                      FocusedAnalysis.overlap(box, link.box) >= 0.7 else { continue }
                turn = Turn(start: line.start, end: line.end, track: link.track, epoch: epoch,
                            speaker: line.speaker, confirmed: true)
            } else {
                let duration = line.end - line.start
                guard (2...12).contains(duration) else { continue }
                let samples = audio.recent(at: line.end, span: duration + 0.001)
                guard !samples.isEmpty, samples.allSatisfy({ $0.source == source }),
                      let track = ReactionAttribution.suggestedTrack(for: line, lines: lines, samples: frames,
                          audio: samples, epoch: epoch) else { continue }
                turn = Turn(start: line.start, end: line.end, track: track, epoch: epoch,
                            speaker: line.speaker, confirmed: false)
            }
            defer { previous.append(turn) }
            guard !turn.confirmed, time - turn.end < 8,
                  let continuity = span(track: turn.track, epoch: epoch, frames: frames, through: time),
                  continuity.first <= turn.start + 0.25 else { continue }
            let candidates = previous.filter { $0.start >= continuity.first - 0.25 }
            let assessment = assess(turn, earlier: candidates, through: time)
            if assessment == .conflict {
                // A conflicting later turn also invalidates any older,
                // still-visible timing hint for the disputed track or name.
                let key = classify(turn.speaker)
                let disputed = Set(candidates.compactMap { prior -> Int? in
                    if case .named = key, classify(prior.speaker) == key { return prior.track }
                    return nil
                })
                results = results.filter { $0.value.track != turn.track && !disputed.contains($0.value.track) }
                continue
            }
            results[anchor] = Match(track: turn.track, assessment: assessment, lastBox: continuity.lastBox)
        }
        return results
    }

    /// Walk backwards from the playhead. A box collision, teleport, cut,
    /// reused ID, occlusion or hole in the measurements ends the run.
    private static func span(track: Int, epoch: UInt64, frames: [MouthSynchronization.Snapshot],
                             through time: Double) -> (first: Double, lastBox: CGRect)? {
        var first = time
        var lastBox: CGRect?, next: CGRect?
        for frame in frames.reversed() where frame.time <= time {
            guard frame.sourceEpoch == epoch, first - frame.time <= 0.25,
                  (next == nil || first > frame.time),
                  let box = frame.uniqueBox(for: track),
                  next.map({ FocusedAnalysis.overlap(box, $0) >= 0.25 }) ?? true else { break }
            if lastBox == nil { lastBox = box }
            first = frame.time
            next = box
        }
        guard let lastBox else { return nil }
        return (first, lastBox)
    }
}
