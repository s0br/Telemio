import Foundation

struct CoachFeedback: Codable, Sendable, Equatable {
    let kind: SalesIntelligence.Kind
    let time: Double
    let helpful: Bool
    let anchor: SalesAnchor?
}

extension Session {
    var coachingSellers: Set<String> { me.isEmpty ? sellers : sellers.union([me]) }
}

/// Driven by finalized captions and the source clock. This path has no provider dependency.
@MainActor
final class CoachStream {
    private struct Input: Equatable {
        let revision: UUID
        let count: Int
        let sellers, buyers: Set<String>
    }

    private var policy = CoachPolicy()
    private var active: Input?
    private var scan: Task<Void, Never>?
    private var lastSelection = -Double.infinity
    private var candidates: [SalesIntelligence.Cue] = []
    private var votes: [CoachFeedback] = []
    private var otherTracks: [Int: [CoachFeedback]] = [:]
    private(set) var current: SalesIntelligence.Cue?
    private(set) var lastProcessingMS: Double?

    func update(_ s: Session, track: CaptionTrack, force: Bool) {
        guard s.options.coachNow, s.mode != .idle, !s.liveEnded else {
            if active != nil { stop() }
            return
        }
        let count = track.completed(at: s.time)
        if !force, let active, active.count == count, active.revision == s.transcriptRevision,
           active.buyers == s.buyers, active.sellers == s.coachingSellers {
            if s.time < lastSelection || (s.time - lastSelection >= 0.2 && !candidates.isEmpty) {
                select(s, input: active)
            }
            return
        }
        let input = Input(revision: s.transcriptRevision, count: count,
                          sellers: s.coachingSellers, buyers: s.buyers)
        scan?.cancel()
        active = input
        current = nil
        candidates = []
        guard count > 0 else {
            select(s, input: input)
            return
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let lines = track.recent(completed: count)
        let instant = s.time
        // Cancellation propagates even if the next seek returns to the same count.
        let work = Task.detached(priority: .userInitiated) {
            SalesIntelligence.analyze(lines, sellers: input.sellers, buyers: input.buyers, through: instant)
        }
        scan = Task { [weak self, weak s] in
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, let s, self.active == input else { return }
            self.candidates = result
            self.lastProcessingMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            self.select(s, input: input)
            s.objectWillChange.send()
        }
    }

    private func select(_ s: Session, input: Input) {
        lastSelection = s.time
        current = policy.choose(candidates, at: s.time, frequency: s.options.coachFrequency,
                                sellers: input.sellers, buyers: input.buyers)
    }

    func isSnoozed(_ time: Double) -> Bool { policy.isSnoozed(at: time) }

    func resume(_ s: Session) {
        policy.resume()
        if let active { select(s, input: active) }
        s.objectWillChange.send()
    }

    func dismiss(_ cue: SalesIntelligence.Cue, in s: Session, snooze: Bool = false) {
        guard current == cue else { return }
        if snooze { policy.snooze(at: s.time) } else { policy.dismiss(cue) }
        current = nil
        s.objectWillChange.send()
    }

    func rate(_ cue: SalesIntelligence.Cue, helpful: Bool) {
        guard current == cue else { return }
        let anchor = SalesAnchor(cue.line)
        votes.removeAll { $0.anchor == anchor && $0.kind == cue.kind }
        votes.append(CoachFeedback(kind: cue.kind, time: cue.line.end, helpful: helpful, anchor: anchor))
        if votes.count > 200 { votes.removeFirst() }
    }

    func merging(_ saved: [CoachFeedback]?, lines: [TranscriptLine], edited: Bool) -> [CoachFeedback]? {
        var result = (saved ?? []).filter { !edited || $0.anchor?.resolve(in: lines) != nil }
        for vote in votes where vote.anchor?.resolve(in: lines) != nil {
            result.removeAll { $0.anchor == vote.anchor && $0.kind == vote.kind }
            result.append(vote)
        }
        return result.isEmpty ? nil : Array(result.suffix(200))
    }

    func wait() async { await scan?.value }

    func stop() {
        scan?.cancel()
        scan = nil
        current = nil
        active = nil
        lastProcessingMS = nil
        lastSelection = -Double.infinity
        policy.reset()
        candidates = []
    }

    func switchTrack(from: Int, to: Int) {
        stop()
        otherTracks[from] = votes
        votes = otherTracks.removeValue(forKey: to) ?? []
    }

    func reset() {
        stop()
        votes = []
        otherTracks = [:]
    }
}
