import Foundation

/// Ephemeral presentation. A possible speaker is never written to ReactionReview,
/// exported, used to name a person or used as evidence for a meeting objective.
struct ParticipantCue: Sendable, Equatable {
    enum Origin: String, Sendable {
        case linked = "Linked turn", sync = "Possible speaker", note = "Reviewer note", visual = "Visible change"
    }
    let id: String
    let track: Int
    let epoch: UInt64
    let end: Double
    let available: Double
    let origin: Origin
    let title: String
    var quote: String?
    var details: [String]
    var prompt: String?
    var resolved = false
    var repeatCount = 1
    var continuity: RecurringSpeaker.Continuity?
    var reaction: ReactionEvent?
    var matchedQuestion: TranscriptLine?

    var label: String {
        switch origin {
        case .sync:
            let count = repeatCount > 1 ? "\(repeatCount) turns · " : ""
            return "Speaker? · " + count + title
        case .note: return "Note · " + title
        case .linked, .visual: return title
        }
    }

    func visible(in frame: AnalysisFrame, now: Double) -> Bool {
        guard !resolved, frame.time >= available, (0..<0.35).contains(now - frame.time),
              (0..<(origin == .visual ? 3.0 : 8.0)).contains(now - end),
              let face = TrackPin(id: track, epoch: epoch).face(in: frame) else { return false }
        return (origin != .sync && origin != .visual) || (face.hasLandmarks && (0.5...1).contains(face.quality))
    }

    static func movement(_ m: MotionEvent) -> Self? {
        guard m.sourceEpoch > 0, m.isConfirmed(through: m.confirmation), m.end <= m.confirmation else { return nil }
        let title: String, detail: String
        switch m.category {
        case .smileShape:
            title = "Possible smile"
            detail = "Both corners rose as the mouth widened for at least 0.32 s."
        case .headTurn:
            title = "Head turned"
            detail = "Head direction moved at least 14° from baseline for 0.4 s or more."
        case .headNod:
            title = "Possible nod"
            detail = "The head moved up or down and returned. Check the spoken response."
        case .headShake:
            title = "Possible head shake"
            detail = "The head turned side to side. Check the spoken response."
        case .lean:
            title = "Lean changed"
            detail = "Face size changed relative to shoulder width."
        default: return nil
        }
        return Self(id: "m-\(m.sourceEpoch)-\(m.track)-\(m.category.rawValue)-\(m.start)",
                    track: m.track, epoch: m.sourceEpoch, end: m.end, available: m.confirmation,
                    origin: .visual, title: title, details: [detail])
    }
}

/// Replay uses the indexed measurements only. Live recognition can finalize well
/// after the preview has moved on. Keep a short bounded history without images,
/// full landmarks, transcripts or audio samples.
struct MouthHistory {
    private(set) var samples: [MouthSynchronization.Snapshot] = []

    mutating func append(_ frame: AnalysisFrame, cut: Bool) {
        guard frame.time.isFinite, frame.time >= 0, let epoch = frame.sourceEpoch, epoch > 0 else {
            samples.removeAll()
            return
        }
        if let last = samples.last {
            if cut || last.sourceEpoch != epoch || frame.time <= last.time || frame.time - last.time > 0.25 {
                samples.removeAll(keepingCapacity: true)
            } else if frame.time - last.time < 0.04 { return }
        }
        samples.append(.init(frame))
        if let first = samples.first, frame.time - first.time > 21 || samples.count > 512 {
            samples = Array(samples.suffix(480).drop { frame.time - $0.time > 20 })
        }
    }
}

@MainActor
final class ReactionFeed {
    private var mouths = MouthHistory()
    private var motions = [ParticipantCue]()
    private(set) var cues = [ParticipantCue]()
    private var scheduled = false
    private var pending: Task<Void, Never>?
    private var request: Request?
    private var revision = UUID()
    private struct Request: Equatable {
        let scope: SpeakerLinker.Scope
        let epoch: UInt64
        let revision: UUID
        let ids: [String]
        let speakerThrough: Double?
        let audioThrough: Double
    }

    func append(_ frame: AnalysisFrame, cut: Bool) {
        mouths.append(frame, cut: cut)
    }

    func updateMovements(_ events: [MotionEvent], tilts: [ReplayMoment] = []) {
        motions = (events.compactMap(ParticipantCue.movement) + tilts.compactMap(ParticipantCue.tilt))
            .sorted { $0.available < $1.available }
    }

    func reset(clearHistory: Bool = false) {
        pending?.cancel()
        pending = nil
        revision = UUID()
        request = nil
        cues = []
        if clearHistory { mouths = MouthHistory() }
    }

    func schedule(_ s: Session) {
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self, weak s] in
            guard let self else { return }
            scheduled = false
            if let s { refresh(s) }
        }
    }

    /// Only consider captions near the playhead. The index is ordered by end.
    private static func upperBound<T>(_ values: [T], at t: Double, by key: KeyPath<T,Double>) -> Int {
        var lo = 0, hi = values.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if values[mid][keyPath: key] <= t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // CaptionTrack is ordered by start. Limit the UI lookup even on
    // malformed imports with thousands of coincident captions.
    private static func latest(_ lines: [TranscriptLine], through time: Double) -> TranscriptLine? {
        let hi = upperBound(lines, at: time, by: \.start)
        let lo = max(hi - 64, upperBound(lines, at: time - 20, by: \.start))
        return lines[lo..<hi].filter {
            $0.end <= time && time - $0.end < 8 && (2...12).contains($0.end - $0.start)
        }.max { $0.end < $1.end }
    }

    /// A scene can reuse a track number after a short occlusion. Retire the
    /// transient hint on any break, even if the old box is occupied again.
    private func advance(in trace: [AnalysisFrame]) {
        guard !cues.isEmpty else { return }
        for i in cues.indices.reversed() where cues[i].origin == .sync {
            guard var check = cues[i].continuity,
                  check.advance(track: cues[i].track, epoch: cues[i].epoch, in: trace) else {
                cues.remove(at: i)
                continue
            }
            cues[i].continuity = check
        }
    }

    func refresh(_ s: Session) {
        guard s.options.showReactions, s.mode != .idle, !s.seekPending, !s.liveEnded,
              let now = s.currentFrame, let epoch = now.sourceEpoch, epoch > 0,
              (0..<0.35).contains(s.time - now.time) else {
            if request != nil { reset() }
            return
        }
        let all = s.reviewedReactions
        let hi = Self.upperBound(all, at: now.time, by: \.end)
        let lo = max(hi - 32, Self.upperBound(all, at: s.time - 8, by: \.end))
        let recent = Array(all[lo..<hi])
        let live = s.mode == .live
        let match = s.canSuggestSpeaker
        let options = s.options
        let latest = match ? Self.latest(s.lines, through: now.time) : nil
        let audioEnd = min(max(latest?.end ?? 0, recent.last?.end ?? 0), s.voice.points.last?.time ?? 0)
        if recent.isEmpty && latest == nil && request == nil { return }
        let key = Request(scope: s.speakerLinkScope, epoch: epoch, revision: revision,
                          ids: recent.map(\.id), speakerThrough: latest?.end, audioThrough: audioEnd)
        guard key != request else { advance(in: s.trace); return }
        pending?.cancel()
        request = key
        cues = []
        guard !recent.isEmpty || latest != nil else { return }
        let links = s.speakerLinks
        let store = s.speakerLinkFrames
        let history = mouths.samples
        // The downsampled history deliberately skips frames. A manual note can
        // be made on any preview frame, so validate against the original trace.
        let exactLive = live ? s.trace : []
        let lines = s.lines, audio = s.voice, events = s.events
        let worker = Task.detached(priority: .userInitiated) { () -> [ParticipantCue] in
            var result = [ParticipantCue]()
            var matches: [SalesAnchor: RecurringSpeaker.Match] = [:]
            if match, latest != nil, !audio.points.isEmpty {
                let frames: [MouthSynchronization.Snapshot]
                if live {
                    // Include every delivered frame in the recent trace, even
                    // if the downsampled ring omitted a brief occlusion.
                    let first = exactLive.first?.time ?? .infinity
                    frames = history.prefix { $0.time < first } + exactLive.map(MouthSynchronization.Snapshot.init)
                } else {
                    frames = RecurringSpeaker.samples(in: store, through: now.time)
                }
                matches = RecurringSpeaker.matches(lines: lines, links: links, frames: frames, audio: audio,
                    source: live ? .application : .file(track: key.scope.track), epoch: epoch, through: now.time)
            }
            for item in recent {
                guard !Task.isCancelled else { return [] }
                let line = item.anchor?.resolve(in: lines)
                if item.anchor != nil && line == nil { continue }
                let id: Int, kind: ParticipantCue.Origin, available: Double
                if let linked = item.track, let time = item.sampleTime, let box = item.box {
                    let actual: CGRect?
                    if live {
                        actual = TrackPin(id: linked, epoch: epoch).face(in: exactLive.first { $0.time == time })?.box
                            ?? history.first { $0.time == time && $0.sourceEpoch == epoch }?.uniqueBox(for: linked)
                    } else {
                        actual = TrackPin(id: linked, epoch: epoch).face(in: store.exact(at: time)?.frame)?.box
                    }
                    guard let actual, FocusedAnalysis.overlap(actual, box) >= 0.7 else { continue }
                    id = linked
                    kind = item.evidence == .reviewer ? .note : .linked
                    available = max(time, item.end)
                } else {
                    guard item.track == nil, item.evidence != .reviewer,
                          let anchor = item.anchor, let candidate = matches[anchor] else { continue }
                    id = candidate.track
                    kind = .sync
                    available = item.end
                }
                let label = item.label.title
                let title = item.evidence == .tentative ? "Possible · " + label.lowercased() :
                    item.evidence == .reviewer ? label : "Stated · " + label.lowercased()
                let facts = line.map {
                    ReactionContext.details(for: $0, track: id, epoch: epoch,
                        movements: options.visualContext ? events : [], voice: options.audioContext ? audio : nil)
                } ?? []
                var cue = ParticipantCue(id: "r-" + item.id, track: id, epoch: epoch, end: item.end,
                    available: available, origin: kind, title: title, quote: line?.text, details: facts,
                    prompt: ConversationCoach.prompt(item.label), resolved: item.resolved)
                cue.reaction = item
                if kind == .sync, let anchor = item.anchor, let evidence = matches[anchor] {
                    cue.apply(evidence, through: now.time)
                }
                result.append(cue)
            }
            // A neutral utterance can corroborate timing without inventing a
            // reaction. Do not resurrect dismissed wording or replace a note.
            if let latest, let evidence = matches[SalesAnchor(latest)],
               case .corroborated = evidence.assessment,
               !recent.contains(where: { $0.end >= latest.end || $0.track == evidence.track }),
               ReactionExtractor.events(in: [latest]).isEmpty {
                let question = ParticipantBadge(question: latest, tentativeSpeaker: true)
                var cue = ParticipantCue(id: "timing-\(epoch)-\(latest.end)", track: evidence.track,
                    epoch: epoch, end: latest.end, available: latest.end, origin: .sync,
                    title: question?.title ?? "Timing match", quote: latest.text, details: [])
                if question != nil { cue.matchedQuestion = latest }
                cue.apply(evidence, through: now.time)
                result.append(cue)
            }
            return result
        }
        pending = Task { [weak self, weak s] in
            let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, let self, let s, self.request == key, s.speakerLinkScope == key.scope else { return }
            self.cues = result
            self.advance(in: s.trace)
            s.objectWillChange.send()
        }
    }

    func settle(_ s: Session) async {
        refresh(s)
        await pending?.value
    }

    func visibleChanges(in s: Session) -> [ParticipantCue] {
        guard !s.liveEnded, s.options.showReactions, s.options.visualContext else { return [] }
        let file = s.mode == .recording
        let pin = s.focus.pin
        return motions.filter { item in
            if let pin, pin.id != item.track || pin.epoch != item.epoch { return false }
            return file ? item.available <= s.through && item.end <= s.duration :
                item.epoch == s.currentFrame?.sourceEpoch && (0..<30).contains(s.time - item.available)
        }
    }

    func visible(_ s: Session, frame: AnalysisFrame?) -> [Int:ParticipantCue] {
        guard let frame, s.options.showReactions, !s.liveEnded, !s.seekPending,
              frame.sourceEpoch == s.currentFrame?.sourceEpoch, frame.time <= s.time else { return [:] }
        var result = [Int:ParticipantCue]()
        if s.options.visualContext {
            let hi = Self.upperBound(motions, at: frame.time, by: \.available)
            for m in motions[..<hi].reversed() {
                if m.available <= s.time - 3 { break }
                if result[m.track] == nil && m.visible(in: frame, now: s.time) { result[m.track] = m }
            }
        }
        // A newer resolution or an ambiguous compound utterance must not let
        // a previous label linger. Do not fall back to a different speaker.
        if !cues.isEmpty && request?.scope == s.speakerLinkScope {
            let ready = cues.filter { $0.available <= frame.time }
            for (track, group) in Dictionary(grouping: ready, by: \.track) {
                guard let last = group.last, last.origin != .sync || s.canSuggestSpeaker,
                      last.visible(in: frame, now: s.time),
                      !group.contains(where: { $0.end == last.end && $0.id != last.id }) else { continue }
                result[track] = last
            }
        }
        return result
    }
}

extension ParticipantCue {
    fileprivate mutating func apply(_ evidence: RecurringSpeaker.Match, through time: Double) {
        continuity = RecurringSpeaker.Continuity(time: time, box: evidence.lastBox)
        guard case let .corroborated(total, confirmed) = evidence.assessment else { return }
        repeatCount = total
        let detail = confirmed == 0 ? "Mouth timing matched this track in \(total) separate turns." :
            "\(total) separate turns on this track, including \(confirmed) reviewed earlier."
        details.insert(detail + " This turn is unconfirmed.", at: 0)
    }

    static func tilt(_ m: ReplayMoment) -> Self? {
        guard m.kind == .tilt,
              !m.id.allSatisfy(\.isWhitespace),
              let track = m.track, track > 0,
              let epoch = m.epoch, epoch > 0,
              m.start.isFinite, m.end.isFinite, m.start >= 0, m.end >= m.start,
              !m.detail.allSatisfy(\.isWhitespace) else { return nil }
        return Self(id: m.id, track: track, epoch: epoch, end: m.end, available: m.end,
                    origin: .visual, title: "Head tilt changed", details: [m.detail])
    }
}
