import Foundation

/// A link to a visual track is only usable after the session verifies its sample.
struct SearchReaction: Equatable, Sendable {
    let event: ReactionEvent
    let epoch: UInt64?
}

/// Timed coincidences across independent inputs. All values use the source clock.
/// A visual key is a temporary track in one source epoch. Each audio cue
/// describes one selected input and never identifies a speaker.
struct CorrelationEngine: Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case motion = "Face", posture = "Posture", pitch = "Pitch", level = "Level"
        case reaction = "Reviewed reaction"
        case quiet = "Quiet mix", gap = "Caption gap", caption = "Caption", goal = "Goal"

        var family: String {
            switch self {
            case .motion, .posture: "Video"
            case .pitch, .level, .quiet: "Audio"
            case .gap, .caption, .goal: "Transcript"
            case .reaction: "Review"
            }
        }
    }

    struct ReactionInfo: Sendable {
        let label: ReactionLabel
        let evidence: ReactionEvidence
        let resolved: Bool
        // Local-only. Do not serialize an identifier, free-text topic or linkage.
        let id: String
        let previous: String?
        let topic: String
    }

    struct Cue: Encodable, Sendable {
        let kind: Kind
        let start: Double
        let end: Double
        let label: String
        var change: Double? = nil
        var reference: Double? = nil
        var current: Double? = nil
        var track: Int? = nil
        var peakTime: Double? = nil
        var sourceEpoch: UInt64? = nil
        var category: MotionEvent.Category? = nil
        var confirmation: Double? = nil
        var recovery: Double? = nil
        // Local-only text for searching. Do not put this into exports or AI context.
        var audio: SearchAudio? = nil
        var recordingTrack: Int? = nil
        var role: SearchRole? = nil
        var excerpt = ""
        var reaction: ReactionInfo? = nil
        var origin: String {
            if let recordingTrack { return "Recording track " + String(recordingTrack) }
            if let audio { return audio.label }
            if let reaction { return "Reviewed · " + reaction.evidence.rawValue }
            if kind == .goal { return "Meeting goals" }
            return kind.family
        }

        enum CodingKeys: String, CodingKey {
            case kind, start, end, label, change, reference, current, track, peakTime, units
            case sourceEpoch, category, confirmation, recovery, origin, role, audio, recordingTrack
            case reactionLabel, reactionEvidence, resolved
        }

        var units: String {
            switch kind {
            case .pitch: "Hz, change in %"
            case .level: "dBFS, change in dB"
            case .quiet, .gap: "s"
            case .motion, .posture: "%"
            default: ""
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(kind, forKey: .kind)
            try c.encode(origin, forKey: .origin)
            try c.encodeIfPresent(role, forKey: .role)
            try c.encodeIfPresent(audio, forKey: .audio)
            try c.encodeIfPresent(recordingTrack, forKey: .recordingTrack)
            try c.encode(start, forKey: .start)
            try c.encode(end, forKey: .end)
            try c.encode(label, forKey: .label)
            try c.encodeIfPresent(change, forKey: .change)
            try c.encodeIfPresent(reference, forKey: .reference)
            try c.encodeIfPresent(current, forKey: .current)
            try c.encodeIfPresent(track, forKey: .track)
            try c.encodeIfPresent(peakTime, forKey: .peakTime)
            try c.encodeIfPresent(sourceEpoch, forKey: .sourceEpoch)
            try c.encodeIfPresent(category, forKey: .category)
            try c.encodeIfPresent(confirmation, forKey: .confirmation)
            try c.encodeIfPresent(recovery, forKey: .recovery)
            try c.encode(units, forKey: .units)
            if let reaction {
                try c.encode(reaction.label, forKey: .reactionLabel)
                try c.encode(reaction.evidence, forKey: .reactionEvidence)
                try c.encode(reaction.resolved, forKey: .resolved)
            }
        }

        var detail: String {
            if let reaction {
                let topic = reaction.topic.isEmpty ? "" : " · " + reaction.topic
                return reaction.evidence.rawValue.capitalized + topic + (track.map { " · Track #" + String($0) } ?? "")
            }
            if let reference, let current, let change {
                let fmt = kind == .pitch ? "%.0f → %.0f Hz (%+.0f%%)" : "%.1f → %.1f dBFS (%+.1f dB)"
                return origin + "  " + String(format: fmt, reference, current, change)
            }
            if let track, let change {
                let peak = peakTime.map { String(format: " · peak %.3f s", $0) } ?? ""
                return "Track #\(track)  " + String(format: "%+.1f%%", change) + peak
            }
            if kind == .quiet || kind == .gap { return origin + "  " + String(format: "%.2f s", end - start) }
            return ""
        }
    }

    struct Match: Encodable, Identifiable, Sendable {
        let id: Int
        let anchor: Double
        let cues: [Cue]
        var leadIn: Double { max(0, anchor - 1) }
        func bookmark() -> MomentMark {
            MomentMark(time: anchor, label: "Sequence " + HUDTime.precise(anchor))
        }
        var signature: Set<String> {
            Set(cues.map { cue in
                switch cue.kind {
                case .pitch, .level: cue.origin + cue.kind.rawValue + ((cue.change ?? 0) > 0 ? " ↑" : " ↓")
                case .posture, .motion, .goal, .reaction: cue.label
                default: cue.kind.rawValue
                }
            })
        }
    }

    let cues: [Cue]

    // Only internally generated labels may leave the local search index.
    private static let motions: Set<String> = [
        "Brow raised", "Brow lowered", "Eyes widened", "Eyes narrowed", "Mouth opened",
        "Mouth narrowed", "Sustained opening", "Blink", "Head nod", "Head shake", "Pupil shift",
        "Lip thinning", "Lip widening", "Mouth opening cycle", "Eye asymmetry", "Brow asymmetry",
        "Shoulder tilt", "Shoulder shift", "Hand near face", "Lean forward", "Lean back",
        "Head nod cue · % of 90°", "Head shake cue · % of 90°", "Pupil shift · % eye width",
        "Eye asymmetry · % larger side", "Brow asymmetry · % larger side", "Lip narrowing",
        "Lean cue · face larger vs shoulders", "Lean cue · face smaller vs shoulders",
        "Shoulder slope increased · % span", "Shoulder slope decreased · % span",
        "Left wrist near face", "Right wrist near face", "Left wrist repeated movement · % face height",
        "Right wrist repeated movement · % face height", "Left wrist repeated movement · % shoulder span",
        "Right wrist repeated movement · % shoulder span"
    ]
    private static let goals: Set<String> = [
        "Buyer declined or paused", "Budget objection", "Buyer raised a concern", "Buyer need or interest",
        "Buyer stated a need", "Buyer expressed interest",
        "Pricing question", "Buyer stated a budget", "Pilot requested", "Buyer decision", "Next step proposed",
        "Buyer action · date open", "Action with owner and date", "Next step accepted", "Proposal declined", "Seller proposed a step", "Agreement qualified"
    ]

    init(lines: [TranscriptLine], events: [MotionEvent], voice: [VoicePoint], milestones: [Milestone],
         through: Double = .infinity, live: Bool = false, microphone: [VoicePoint] = [],
         recordingTrack: Int? = nil, roles: SearchRoles = .init(), duration: Double = .infinity,
         reactions: [SearchReaction] = []) {
        var all: [Cue] = []
        guard duration >= 0, through >= 0 else { cues = []; return }
        let through = min(duration, through)
        let ordered = lines.filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start && $0.start <= duration && min($0.end, duration) <= through &&
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.sorted { $0.start < $1.start }
        var covered: Double?
        for line in ordered {
            if Task.isCancelled { break }
            let endTime = min(line.end, duration)
            // A typed live quote has no measured speech interval.
            if !live, let end = covered, line.start - end >= 0.2 {
                all.append(Cue(kind: .gap, start: end, end: line.start, label: "Caption gap"))
            }
            covered = max(covered ?? 0, endTime)
            all.append(Cue(kind: .caption, start: live ? endTime : line.start, end: endTime,
                           label: live ? "Logged words" : "Caption", role: roles.role(for: line.speaker), excerpt: line.text))
        }
        for event in events where event.isConfirmed(through: through) && event.end <= through {
            if Task.isCancelled { break }
            let lower = event.label.lowercased()
            let body = event.modality == .posture || (event.modality == .unknown &&
                ["shoulder", "posture", "lean", "hand", "wrist", "fidget", "repetitive", "arm "].contains(where: lower.contains))
            let safe = Self.motions.contains(event.label) ? event.label : (body ? "Body movement" : "Facial movement")
            all.append(Cue(kind: body ? .posture : .motion, start: event.start, end: event.end,
                           label: safe, change: event.change, track: event.track,
                           peakTime: event.peakTime.flatMap {
                               $0.isFinite && (event.start...event.end).contains($0) ? $0 : nil
                           }, sourceEpoch: event.sourceEpoch, category: event.category,
                           confirmation: event.confirmation, recovery: event.recovery.flatMap {
                               $0.isFinite && $0 >= event.start && $0 <= through ? $0 : nil
                           }))
        }
        for mark in milestones where mark.time.isFinite && mark.time >= 0 && mark.time <= through {
            let label = Self.goals.contains(mark.label) ? mark.label : "Goal marker"
            all.append(Cue(kind: .goal, start: mark.time, end: mark.time, label: label))
        }
        if !reactions.isEmpty {
            Self.addReviewed(reactions, lines: ordered, through: through, roles: roles, into: &all)
        }
        Self.audio(voice, through: through, source: live ? .app : .recording,
                   recordingTrack: live ? nil : recordingTrack, into: &all)
        if live { Self.audio(microphone, through: through, source: .microphone, recordingTrack: nil, into: &all) }
        cues = all.sorted { $0.start < $1.start }
    }

    private static func addReviewed(_ input: [SearchReaction], lines: [TranscriptLine],
                                    through: Double, roles: SearchRoles, into list: inout [Cue]) {
        // Resolve each anchor against the current transcript. A stale link must
        // not fall back to a different speaker merely because its time matches.
        var valid: [ReactionEvent] = []
        var epochs: [String: UInt64] = [:]
        var roleByID: [String: SearchRole] = [:]
        let counts = Dictionary(grouping: input, by: { $0.event.id })
        for item in input {
            if Task.isCancelled { return }
            let e = item.event
            guard e.decision == .accepted, e.valid, e.end <= through, counts[e.id]?.count == 1 else { continue }
            if let anchor = e.anchor {
                guard anchor.start == e.start, anchor.end == e.end,
                      let line = anchor.resolve(in: lines) else { continue }
                roleByID[e.id] = roles.role(for: line.speaker)
            } else if e.evidence != .reviewer { continue }
            if e.track != nil {
                guard let epoch = item.epoch else { continue }
                epochs[e.id] = epoch
            }
            valid.append(e)
        }
        var preceding: [String: String] = [:]
        for pair in ReactionTimeline.transitions(in: valid, lines: lines) {
            guard epochs[pair.from.id] == epochs[pair.to.id] else { continue }
            preceding[pair.to.id] = pair.from.id
        }
        for e in valid {
            let info = ReactionInfo(label: e.label, evidence: e.evidence, resolved: e.resolved, id: e.id,
                                    previous: preceding[e.id], topic: e.topic.trimmingCharacters(in: .whitespacesAndNewlines))
            list.append(Cue(kind: .reaction, start: e.start, end: e.end,
                            label: e.label.title + (e.resolved ? " resolved" : ""),
                            track: e.track, sourceEpoch: epochs[e.id], confirmation: e.end,
                            role: roleByID[e.id], reaction: info))
        }
    }

    private static func median(_ items: [Double]) -> Double {
        let sorted = items.sorted()
        return (sorted[(items.count - 1) / 2] + sorted[items.count / 2]) / 2
    }

    // Compare rolling 300 ms medians with the preceding six seconds of usable mix.
    // Never label a missing or dropped packet as quiet. A quiet interval needs
    // measurable audio on both sides and contiguous windows below the fixed floor.
    private static func audio(_ points: [VoicePoint], through: Double, source: SearchAudio,
                              recordingTrack: Int?, into result: inout [Cue]) {
        var recent: [VoicePoint] = []
        var lowStart: Double?
        var previous: Double?
        var nextTest = 0.0
        var lastDirection: [Kind: Int] = [:]
        for point in points where point.time.isFinite && point.time >= 0 && point.time <= through {
            if Task.isCancelled { return }
            let now = point.time
            if let previous {
                if now <= previous { continue }
                if abs(now - previous - 0.1) > 0.005 {
                    recent.removeAll(keepingCapacity: true)
                    lowStart = nil
                    lastDirection.removeAll(keepingCapacity: true)
                }
            }
            previous = now
            if let quiet = point.quiet(below: -46) {
                if quiet {
                    if lowStart == nil, let before = recent.last, let prior = before.levelDB,
                       prior.isFinite, prior > -46 { lowStart = before.refinedQuietStart }
                } else if let start = lowStart {
                    let end = point.refinedQuietEnd
                    if end - start >= 0.19999 {
                        result.append(Cue(kind: .quiet, start: start, end: end, label: source == .microphone ? "Quiet microphone" : "Quiet mix",
                                          confirmation: now, audio: source, recordingTrack: recordingTrack))
                    }
                    lowStart = nil
                }
            } else { lowStart = nil }

            recent.append(point)
            if recent.count > 63 { recent.removeFirst(recent.count - 63) }
            guard recent.count >= 8, now >= nextTest else { continue }
            nextTest = now + 0.299
            for kind in [Kind.pitch, .level] {
                func valid(_ p: VoicePoint) -> Double? {
                    if kind == .pitch {
                        guard let hz = p.usablePitch, hz.isFinite, (65...400).contains(hz) else { return nil }
                        return hz
                    }
                    guard let db = p.levelDB, db.isFinite, (-100...12).contains(db) else { return nil }
                    return db
                }
                let latest = recent.suffix(3).compactMap(valid)
                let reference = recent.dropLast(3).compactMap(valid)
                guard latest.count == 3, reference.count >= 5 else {
                    lastDirection[kind] = nil
                    continue
                }
                let before = median(reference), current = median(latest)
                let change = kind == .pitch ? (current / before - 1) * 100 : current - before
                let minimum = kind == .pitch ? 5.0 : 3.0
                guard abs(change) >= minimum else {
                    lastDirection[kind] = nil
                    continue
                }
                let sign = change > 0 ? 1 : -1
                let cue = Cue(kind: kind, start: max(0, now - 0.3), end: now, label: kind.rawValue,
                              change: change, reference: before, current: current, audio: source, recordingTrack: recordingTrack)
                // Retain the strongest measurement of a run, including peaks
                // that exceed the selected threshold only after the onset.
                if let idx = lastDirection[kind], let old = result[idx].change,
                   old * Double(sign) > 0, now - result[idx].end < 1.2 {
                    if abs(change) > abs(old) { result[idx] = cue }
                } else {
                    lastDirection[kind] = result.count
                    result.append(cue)
                }
            }
        }
    }

    /// Explicitly selected signal context. The caller separately controls any quoted lines.
    static func context(lines: [TranscriptLine], events: [MotionEvent], voice: [VoicePoint],
                        milestones: [Milestone], through: Double, span: Double = 60, live: Bool = false) -> String {
        guard through.isFinite, through >= 0, span.isFinite, span > 0 else { return "" }
        let start = max(0, through - min(300, span))
        let points = voice.filter { $0.time - 0.1 >= start - 0.000001 && $0.time <= through }
        let index = Self(lines: lines.filter { $0.start >= start }, events: events.filter { $0.start >= start },
                         voice: points, milestones: milestones.filter { $0.time >= start }, through: through, live: live)
        var rows = index.cues.compactMap { cue -> String? in
            guard cue.kind != .caption, cue.start >= start else { return nil }
            return String(format: "[%.3f–%.3f s] ", cue.start, cue.end) + cue.label + " " + cue.detail
        }
        let pitch = points.compactMap(\.usablePitch).filter { $0.isFinite && (65...400).contains($0) }
        let level = points.compactMap(\.levelDB).filter { $0.isFinite && (-100...12).contains($0) }
        if pitch.count >= 3 || level.count >= 3 {
            var detail: [String] = []
            if pitch.count >= 3 { detail.append(String(format: "%.0f Hz", median(pitch))) }
            if level.count >= 3 { detail.append(String(format: "%.1f dBFS", median(level))) }
            rows.append(String(format: "[%.3f–%.3f s] Mix medians ", start, through) + detail.joined(separator: ", "))
        }
        guard !rows.isEmpty else { return "" }
        let limit = rows.count > 32 ? " Latest 32 entries." : ""
        return "Source seconds. Audio is mixed. Comparisons use earlier mix medians. Quiet means measured level ≤ −46 dBFS. Caption gaps are timing only. Tracks are temporary and independent of speakers. Coincidence cannot establish causation, mental state or agreement." + limit + "\n" + rows.suffix(32).joined(separator: "\n")
    }
}
