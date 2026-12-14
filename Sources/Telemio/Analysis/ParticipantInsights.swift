import Foundation

/// A transient, past-only reading of one pin. No geometry, words or model
/// responses are added to the archive by opening this panel.
enum ParticipantInsights {
    struct Input: Sendable {
        let pin: TrackPin
        let through: Double
        let live: Bool
        var lines: [TranscriptLine] = []
        var links: [TurnLink] = []
        var reactions: [ReactionEvent] = []
        var movements: [MotionEvent] = []
        var tilts: [ReplayMoment] = []
        var audio = VoiceTrace()
        var allowVoice = true
        var allowVisual = true
        var possible: ParticipantCue?
        var frame: AnalysisFrame?
    }

    struct Moment: Identifiable, Sendable {
        enum Source: String, Sendable {
            case linked = "Confirmed speaker link"
            case reviewer = "Reviewer note"
            case visible = "Visible change"
            case tentative = "Possible speaker"
        }
        let id: String
        let source: Source
        let start, end: Double
        let title: String
        var topic: String = ""
        var quote: String?
        var details: [String] = []
        var verifiedAt: Double?
        var question: String?
        var transition: String?
        var from: Double?

        func isAvailable(at time: Double, live: Bool) -> Bool {
            guard time.isFinite, time >= (verifiedAt ?? end), time >= end, !live || start >= time - 30 else { return false }
            return source != .tentative || time - end < 8
        }
    }

    struct Summary: Sendable {
        var moments: [Moment] = []
        var topics: [String] = []
        var linked = 0
        var limited = false

        var turningPoint: Moment? { moments.first { $0.transition != nil } }
    }

    /// A reviewed link must still match a unique face in its original
    /// source frame. Review links made at turn end have a one-second grace
    /// period, but no sample from that grace period can describe the turn.
    private static func validate(_ link: TurnLink, pin: TrackPin, through time: Double,
                                 frameAt: (Double) -> AnalysisFrame?) -> FaceSample? {
        guard link.track == pin.id, link.sampleTime >= link.anchor.start,
              link.sampleTime <= link.anchor.end + 1, link.sampleTime <= time,
              let frame = frameAt(link.sampleTime), frame.time == link.sampleTime,
              let face = pin.face(in: frame), FocusedAnalysis.overlap(link.box, face.box) >= 0.7
        else { return nil }
        return face
    }

    private static func wording(_ event: ReactionEvent) -> String {
        if event.resolved { return "Resolved · " + event.label.title }
        switch event.evidence {
        case .expressed: return "Stated · " + event.label.title
        case .tentative: return "Possible · " + event.label.title
        case .reviewer: return "Reviewed · " + event.label.title
        }
    }

    /// Call on a detached worker. Keep the number of exact frame lookups
    /// bounded even on a long file with thousands of linked captions.
    static func build(_ input: Input, frameAt: (Double) -> AnalysisFrame?) -> Summary {
        let pin = input.pin, now = input.through
        guard pin.id > 0, let epoch = pin.epoch, epoch > 0, now.isFinite, now >= 0 else { return .init() }
        let lower = input.live ? max(0, now - 30) : 0
        func eligible(_ start: Double, _ end: Double) -> Bool {
            start.isFinite && end.isFinite && start >= lower && end >= start && end <= now
        }
        let motions = input.allowVisual ? input.movements.filter {
            $0.track == pin.id && $0.sourceEpoch == epoch && eligible($0.start, $0.end)
                && $0.confirmation >= $0.end && $0.isConfirmed(through: now)
        } : []
        let events = input.reactions.filter {
            $0.valid && $0.decision != .dismissed && eligible($0.start, $0.end)
        }
        let anchored = Dictionary(grouping: events.filter { $0.anchor != nil }, by: \.anchor)
        let groups = Dictionary(grouping: input.links, by: \.anchor)
        let links = input.links.filter {
            $0.track == pin.id && eligible($0.anchor.start, $0.anchor.end) &&
                groups[$0.anchor]?.count == 1
        }.sorted { $0.anchor.end > $1.anchor.end }
        var summary = Summary()
        var changes = [ReactionEvent]()
        var rowForID = [String: Int]()
        var topics = [String: Int]()
        var seen = Set<String>()
        let bound = 64
        summary.limited = links.count > bound

        for link in links.prefix(bound) {
            if Task.isCancelled { return .init() }
            guard let line = link.anchor.resolve(in: input.lines), SalesAnchor(line) == link.anchor,
                  line.end > line.start, !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let face = validate(link, pin: pin, through: now, frameAt: frameAt)
            else { continue }
            let labels = (anchored[link.anchor] ?? []).filter {
                $0.start == line.start && $0.end == line.end && $0.track == pin.id &&
                $0.sampleTime == link.sampleTime && $0.box == link.box
            }
            let category = ConversationCoach.turns([line]).first?.topic
            let topicsInTurn = Set(labels.map(\.topic).filter { !$0.isEmpty })
            let topic = topicsInTurn.count == 1 ? (topicsInTurn.first ?? "") : ReactionExtractor.topic(in: line.text)
            if !topic.isEmpty { topics[topic, default: 0] += 1 }
            let title = labels.isEmpty ? (category?.coaching.0 ?? "Linked statement") :
                labels.map(wording).joined(separator: "  ·  ")
            let question = labels.first(where: { !$0.resolved }).map { ConversationCoach.prompt($0.label) }
                ?? category?.coaching.1
            let details = evidence(for: line, track: pin.id, epoch: epoch, movements: motions,
                audio: input.audio, allowVoice: input.allowVoice,
                baseline: input.allowVisual && link.sampleTime < line.end ? face : nil)
            for label in labels where labels.count == 1 && label.decision == .accepted && label.evidence != .tentative {
                rowForID[label.id] = summary.moments.count
                changes.append(label)
            }
            let row = Moment(id: "turn-\(link.sampleTime)-\(line.start)-\(line.end)-\(summary.linked)", source: .linked, start: line.start,
                             end: line.end, title: title, topic: topic, quote: line.text,
                             details: details, verifiedAt: max(line.end, link.sampleTime), question: question)
            summary.moments.append(row)
            summary.linked += 1
        }

        // Only accepted, unambiguous changes on the same topic and speaker
        // are turning points. No comparison to another face or a timing guess.
        for change in ReactionTimeline.transitions(in: changes, lines: input.lines) {
            guard let i = rowForID[change.to.id] else { continue }
            summary.moments[i].transition = change.from.label.title + " → " +
                (change.to.resolved ? "Resolved" : change.to.label.title)
            summary.moments[i].from = change.from.start
        }
        summary.topics = topics.keys.sorted {
            let a = topics[$0] ?? 0, b = topics[$1] ?? 0
            return a == b ? $0 < $1 : a > b
        }

        let notes = events.filter {
            $0.track == pin.id && $0.evidence == .reviewer && $0.decision == .accepted && $0.anchor == nil
        }
        if notes.count > bound { summary.limited = true }
        for note in notes.suffix(bound) {
            if Task.isCancelled { return .init() }
            guard let time = note.sampleTime, let box = note.box, time >= note.start, time <= note.end,
                  let frame = frameAt(time), frame.time == time, let face = pin.face(in: frame),
                  FocusedAnalysis.overlap(face.box, box) >= 0.7, seen.insert(note.id).inserted
            else { continue }
            summary.moments.append(.init(id: "note-" + note.id, source: .reviewer, start: note.start,
                end: note.end, title: note.label.title, topic: note.topic))
        }

        // Keep a guessed speaker only while the system's actual HUD match
        // is still valid. It cannot contribute to topics or turning points.
        if let guess = input.possible, guess.origin == .sync, guess.available == guess.end, guess.track == pin.id, guess.epoch == epoch,
           let frame = input.frame, guess.visible(in: frame, now: now),
           let event = events.first(where: { "r-" + $0.id == guess.id && $0.end == guess.end }),
           event.track == nil, event.evidence != .reviewer, !event.resolved, let anchor = event.anchor, groups[anchor] == nil,
           let line = anchor.resolve(in: input.lines), line.text == guess.quote,
           line.start == event.start, line.end == event.end, (2...12).contains(line.end - line.start) {
            summary.moments.append(.init(id: guess.id, source: .tentative, start: line.start,
                end: line.end, title: guess.title, quote: line.text,
                details: ["Mouth timing matched the meeting audio. Verify the speaker before linking."] + guess.details))
        }

        if input.allowVisual {
            var visible = [Moment]()
            for motion in motions {
                guard let cue = movementCue(motion), seen.insert(cue.id).inserted else { continue }
                visible.append(.init(id: cue.id, source: .visible, start: motion.start, end: motion.end,
                                     title: cue.title, details: cue.details, verifiedAt: cue.available))
            }
            for tilt in input.tilts where tilt.track == pin.id && tilt.epoch == epoch && eligible(tilt.start, tilt.end) {
                guard let cue = ParticipantCue.tilt(tilt), seen.insert(cue.id).inserted else { continue }
                visible.append(.init(id: cue.id, source: .visible, start: tilt.start, end: tilt.end,
                                     title: cue.title, details: cue.details, verifiedAt: cue.available))
            }
            if visible.count > bound { summary.limited = true }
            summary.moments += visible.sorted { $0.end > $1.end }.prefix(bound)
        }
        summary.moments.sort {
            if $0.end != $1.end { return $0.end > $1.end }
            if $0.start != $1.start { return $0.start > $1.start }
            return $0.id < $1.id
        }
        return summary
    }
}
extension ParticipantInsights {
    /// Keep changes tied to the turn. The mix is a property of the recording,
    /// even when a reviewer has confirmed who spoke the caption.
    static func evidence(for line: TranscriptLine, track: Int, epoch: UInt64,
                         movements: [MotionEvent], audio: VoiceTrace, allowVoice: Bool,
                         baseline: FaceSample?) -> [String] {
        guard line.start.isFinite, line.start >= 0, line.end.isFinite, line.end > line.start,
              track > 0, epoch > 0 else { return [] }
        var observations = movementObservations(for: line, track: track, epoch: epoch, movements: movements)
        if allowVoice {
            // ReactionContext compares the opening four seconds with the
            // preceding six. A long caption doesn't need a larger allocation.
            let until = min(line.end, line.start + 4)
            let samples = audio.recent(at: until, span: until - line.start + 6)
            let audioDetails = ReactionContext.details(for: line, track: nil, epoch: nil,
                                                       movements: [], audio: samples)
            observations.append(contentsOf: audioDetails.prefix(2))
        }
        if let pace = formatCaptionPace(text: line.text, duration: line.end - line.start) {
            observations.append(pace)
        }
        if let deviation = formatBaseline(sample: baseline, track: track) {
            observations.append(deviation)
        }
        return observations
    }

    private static func movementCue(_ m: MotionEvent) -> ParticipantCue? {
        if let cue = ParticipantCue.movement(m) { return cue }
        let title: String, detail: String
        switch m.category {
        case .shoulderSlope:
            title = "Shoulder tilt changed"
            detail = "The vertical difference between shoulders changed relative to their span."
        case .handNearFace:
            title = "Hand near face"
            detail = "A tracked wrist moved close to the face in the picture."
        default:
            return nil
        }
        return .init(id: "m-\(m.sourceEpoch)-\(m.track)-\(m.category.rawValue)-\(m.start)",
                     track: m.track, epoch: m.sourceEpoch, end: m.end, available: m.confirmation,
                     origin: .visual, title: title, details: [detail])
    }

    private static func movementObservations(for line: TranscriptLine, track: Int, epoch: UInt64,
                                             movements: [MotionEvent]) -> [String] {
        // Show at most one posture and one face observation. Never rank unlike
        // measurements by magnitude or treat relative width as lean distance.
        var pose: String?, face: String?
        for event in movements where event.track == track && event.sourceEpoch == epoch &&
            event.start >= line.start && event.end <= event.confirmation && event.isConfirmed(through: line.end) {
            guard let cue = movementCue(event) else { continue }
            if event.category == .lean {
                pose = event.change > 0 ? "Face appeared larger relative to shoulder width" :
                    event.change < 0 ? "Face appeared smaller relative to shoulder width" : cue.title
            } else if event.modality == .posture && pose == nil {
                pose = cue.title
            } else if event.modality == .face && face == nil {
                face = cue.title
            }
        }
        return [pose, face].compactMap { $0 }
    }

    private static func formatCaptionPace(text: String, duration: Double) -> String? {
        guard duration.isFinite, duration >= 2.0, duration <= 600.0 else {
            return nil
        }
        guard let wordCount = boundedWordCount(in: text, maxScalars: 4096),
              wordCount >= 5 else {
            return nil
        }
        let rawWPM = (Double(wordCount) / duration) * 60.0
        guard rawWPM.isFinite, rawWPM >= 30.0, rawWPM <= 400.0 else {
            return nil
        }
        let approxWPM = Int((rawWPM / 5.0).rounded()) * 5
        return "Caption pace about \(approxWPM) words per minute"
    }

    private static func boundedWordCount(in text: String, maxScalars: Int) -> Int? {
        var count = 0
        var scanned = 0
        var inWord = false

        for scalar in text.unicodeScalars {
            scanned += 1
            if scanned > maxScalars {
                return nil
            }
            let isAlnum = scalar.properties.isAlphabetic || scalar.properties.numericType != nil
            let isJoiner = scalar == "'" || scalar == "\u{2019}" || scalar == "-"
            if isAlnum {
                inWord = true
            } else if isJoiner && inWord {
                continue
            } else {
                if inWord {
                    count += 1
                }
                inWord = false
            }
        }

        if inWord {
            count += 1
        }
        return count
    }

    private static func formatBaseline(sample: FaceSample?, track: Int) -> String? {
        guard let sample,
              sample.id == track,
              sample.hasLandmarks,
              sample.quality.isFinite,
              sample.quality >= 0.7,
              sample.quality <= 1.0 else {
            return nil
        }

        let candidates: [(label: String, value: Double?)] = [
            ("Mouth opening", sample.mouth),
            ("Brow height", sample.brow),
            ("Eye opening", sample.eye)
        ]

        var bestLabel: String?
        var bestValue = 0.0
        var bestMagnitude = 0.0

        for candidate in candidates {
            guard let value = candidate.value,
                  value.isFinite else {
                continue
            }
            let magnitude = abs(value)
            guard magnitude >= 5.0, magnitude <= 300.0 else {
                continue
            }
            if magnitude > bestMagnitude {
                bestLabel = candidate.label
                bestValue = value
                bestMagnitude = magnitude
            }
        }

        guard let label = bestLabel else {
            return nil
        }
        let percent = Int(bestMagnitude.rounded())
        let sign = bestValue >= 0 ? "+" : "-"
        return "\(label) \(sign)\(percent)% from personal baseline at the linked frame"
    }
}
