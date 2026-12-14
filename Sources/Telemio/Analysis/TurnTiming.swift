/// Timing of two capture sources. Neither channel identifies a speaker.
enum TurnTiming {
    struct Report: Equatable, Sendable {
        var overlaps: [Range<Double>] = []
        var yieldFloor = false
        var waiting = false
        var micActive = false
        var meetingActive = false
        /// Share of estimated speech seconds in common coverage, counting both during overlap.
        var micShare: Double?
        var monologue = 0.0
        /// Both streams have enough fresh, continuous coverage for turn cues.
        var ready = false
    }

    static func analyze(mic: [VoicePoint], meeting: [VoicePoint], at now: Double) -> Report {
        guard now.isFinite, now >= 0 else { return Report() }
        let local = recent(mic, source: .microphone, at: now)
        let room = recent(meeting, source: .application, at: now)
        let mine = phrases(local), theirs = phrases(room)
        var report = Report()
        var runStart = now
        if let last = mine.last, now - last.end <= 0.35 {
            report.micActive = true
            runStart = beginning(of: last, after: mine.dropLast(), allowing: 0.9, replies: theirs)
            report.monologue = last.end - runStart
        }
        if let last = theirs.last { report.meetingActive = now - last.end <= 0.35 }
        guard let micFirst = local.first, let roomFirst = room.first,
              let micLast = local.last, let roomLast = room.last else { return report }
        let through = min(micLast.time, roomLast.time)
        let sharedStart = max(0, max(micFirst.time, roomFirst.time) - 0.1)
        var from = sharedStart

        // Sweep once in source time. One long phrase can cross many shorter phrases
        // on the other channel, even when neither stream has the same window edges.
        var i = 0, j = 0
        var attempts = 0, priorEnd = -Double.infinity
        while i < mine.count && j < theirs.count {
            let m = mine[i], r = theirs[j]
            if m.end <= r.end { i += 1 }
            if r.end <= m.end { j += 1 }
            let start = max(m.start, r.start), end = min(m.end, r.end)
            guard end - start >= 0.39 else { continue }
            if echoes(m, r, at: start) {
                // A duplicated signal cannot establish two independent turns.
                // Rebuild confidence from the clean portion following it.
                from = min(max(m.end, r.end), end + 0.3)
                report.overlaps.removeAll(keepingCapacity: true)
                attempts = 0
                priorEnd = from
                continue
            }
            let onset = max(start, now - 15, from)
            guard end - onset >= 0.65, simultaneous(m, r, since: onset) else { continue }
            report.overlaps.append(onset..<end)
            // Count distinct entries from the meeting while the mic holds the
            // floor. Splitting one response across mic breaths is still one entry.
            if r.start >= priorEnd + 0.55, r.start >= max(now - 15, runStart) - 1e-6 {
                attempts += 1
            }
            priorEnd = r.end
        }
        if from > sharedStart {
            report.monologue = max(0, min(report.monologue, (mine.last?.end ?? 0) - from))
            if report.monologue < 0.24 {
                report.micActive = false
                report.monologue = 0
            }
            report.meetingActive = report.meetingActive && (theirs.last?.end ?? 0) - from >= 0.24
        }
        guard through - from >= 2 - 1e-6 else {
            report.overlaps = []
            return report
        }
        report.ready = true
        let ownSeconds = speech(mine, from: from, through: through)
        let total = ownSeconds + speech(theirs, from: from, through: through)
        if total >= 2 { report.micShare = ownSeconds / total }
        guard report.micActive else { return report }
        if let last = report.overlaps.last {
            report.yieldFloor = attempts >= 2 && now - last.upperBound <= 0.7
        }
        report.waiting = !report.yieldFloor && reentered(mine, local: local, room: room, from: from)
        return report
    }

    private struct Phrase {
        let start, end: Double
        let samples: ArraySlice<VoicePoint>

        // Jump to the shared interval without repeatedly scanning a long
        // phrase or assuming that accumulated source clock jitter is zero.
        func index(after time: Double) -> Int {
            var lo = samples.startIndex, hi = samples.endIndex
            while lo < hi {
                let mid = (lo + hi) / 2
                if samples[mid].time <= time { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
    }

    /// Use only complete 100 ms measurements from the latest uninterrupted
    /// segment. Missing or damaged audio cannot stand in for observed silence.
    private static func recent(_ points: [VoicePoint], source: VoicePoint.Source,
                               at now: Double) -> ArraySlice<VoicePoint> {
        guard let end = points.lastIndex(where: { $0.time <= now || !$0.time.isFinite }),
              now - points[end].time <= 0.4 else { return [] }
        var first = end + 1
        for i in points[...end].suffix(1200).indices.reversed() {
            let p = points[i]
            guard p.source == source, p.time.isFinite, p.time >= 0, p.time > now - 120,
                  p.quiet(below: -45) != nil, p.pitchHz?.isFinite != false, p.levelDB?.isFinite != false,
                  i == end || points[i + 1].follows(p) else { break }
            first = i
        }
        return points[first..<(end + 1)]
    }

    private static func voiced(_ p: VoicePoint) -> Bool {
        // Near-perfect periodicity also produces pitch on a steady test tone.
        if let hnr = p.harmonicityDB, !(0...35).contains(hnr) { return false }
        return p.usablePitch != nil && p.quiet(below: -45) == false
    }

    /// Require sustained voicing. Allow a brief unvoiced consonant between
    /// pitched windows, but never use energy alone to start or extend a turn.
    private static func phrases(_ points: ArraySlice<VoicePoint>) -> [Phrase] {
        var result = [Phrase]()
        var first = 0, last = 0, count = 0
        func finish() {
            guard count >= 3, count * 2 >= last - first + 1 else { return }
            let start = points[first].refinedQuietEnd, end = points[last].refinedQuietStart
            if end - start >= 0.24 {
                result.append(Phrase(start: start, end: end, samples: points[first...last]))
            }
        }
        for i in points.indices where voiced(points[i]) {
            if count > 0, i - last > 3 {
                finish()
                count = 0
            }
            if count == 0 { first = i }
            count += 1
            last = i
        }
        finish()
        return result
    }

    // A breath can join two mic phrases unless the meeting held the floor in between.
    private static func beginning(of last: Phrase, after earlier: ArraySlice<Phrase>,
                                  allowing gap: Double, replies: [Phrase] = []) -> Double {
        var start = last.start, j = replies.count
        for prior in earlier.reversed() {
            if start - prior.end > gap + 1e-6 { break }
            while j > 0, replies[j - 1].start >= start { j -= 1 }
            if j > 0 {
                let reply = replies[j - 1]
                if min(start, reply.end) - max(prior.end, reply.start) >= 0.55 { break }
            }
            start = prior.start
        }
        return start
    }

    private static func speech(_ phrases: [Phrase], from: Double, through: Double) -> Double {
        phrases.reduce(0) { $0 + max(0, min($1.end, through) - max($1.start, from)) }
    }

    /// Interleaved syllables can have intersecting phrase bounds. Require
    /// actual concurrent voiced windows inside the intersection as well.
    private static func simultaneous(_ m: Phrase, _ r: Phrase, since: Double) -> Bool {
        var i = m.index(after: since), j = r.index(after: since), seconds = 0.0
        while i < m.samples.endIndex, j < r.samples.endIndex {
            let a = m.samples[i], b = r.samples[j]
            if a.time <= b.time { i += 1 }
            if b.time <= a.time { j += 1 }
            guard voiced(a), voiced(b) else { continue }
            let start = max(since, a.refinedQuietEnd, b.refinedQuietEnd)
            seconds += max(0, min(a.refinedQuietStart, b.refinedQuietStart) - start)
            if seconds >= 0.35 { return true }
        }
        return false
    }

    /// Check for a delayed copy at a different gain. A similar average pitch
    /// alone is weak evidence, so compare the paired pitch and level contours.
    private static func echoes(_ m: Phrase, _ r: Phrase, at start: Double) -> Bool {
        let a = m.samples, b = r.samples
        let offset = (m.index(after: start) - a.startIndex) - (r.index(after: start) - b.startIndex)
        for lag in (offset - 3)...(offset + 3) {
            var x = a.startIndex + max(0, lag), y = b.startIndex + max(0, -lag)
            var gain: Double?, pairs = 0, matches = 0
            while x < a.endIndex, y < b.endIndex {
                let p = a[x], q = b[y]
                x += 1
                y += 1
                guard voiced(p), voiced(q), let hz = p.pitchHz, let other = q.pitchHz,
                      let db = p.levelDB, let level = q.levelDB else { continue }
                pairs += 1
                if abs(hz - other) <= hz * 0.025 {
                    let reference = gain ?? (db - level)
                    gain = reference
                    if abs(db - level - reference) <= 4 { matches += 1 }
                }
            }
            if matches >= 4, matches * 5 >= pairs * 4 { return true }
        }
        return false
    }

    /// A sustained phrase, a genuine shared pause longer than a breath, then
    /// an early restart. Timing alone cannot tell whether a question was asked.
    private static func reentered(_ mine: [Phrase], local: ArraySlice<VoicePoint>,
                                  room: ArraySlice<VoicePoint>, from: Double) -> Bool {
        guard let current = mine.last, let prior = mine.dropLast().last, let through = room.last?.time,
              (0.55...1.8).contains(current.end - current.start),
              (0.65...1.75).contains(current.start - prior.end),
              through >= current.start + 0.2 else { return false }
        let start = beginning(of: prior, after: mine.dropLast(2), allowing: 0.5)
        guard prior.end - max(from, start) >= 3.5 else { return false }
        let pause = local[prior.samples.endIndex..<current.samples.startIndex]
        return pause.allSatisfy { $0.quiet(below: -45) == true }
            && room.reversed().prefix { $0.time > prior.end - 0.3 }.allSatisfy { $0.quiet(below: -45) == true }
    }
}
