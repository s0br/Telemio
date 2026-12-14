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

/// Driven by finalized captions and the source clock. Only an optional on-device
/// selector can refine the first response. There is no cloud dispatch here.
@MainActor
final class CoachStream {
    private struct Input: Equatable {
        let revision: UUID
        let count: Int
        let sellers, buyers: Set<String>
        let goal: String?
        let learning: LearningKey?
    }

    private struct LearningKey: Equatable, Sendable {
        let revision: UUID
        let excluding: String?
    }

    private struct Refinement: Equatable {
        let id: String
        let goal: String?
        let advice: DialogueCoach.Advice
    }

    private let assistant: OnDeviceCoach
    var modelStatus: String { assistant.lastStatus.rawValue }
    private var refinement: Refinement?
    private var answer: OnDeviceCoach.Result?
    private var inference: Task<Void, Never>?
    private var learned: (LearningKey, Set<SalesIntelligence.Kind>)?
    private var advice: [String: DialogueCoach.Advice] = [:]
    private(set) var evidence: [TranscriptLine] = []
    private(set) var modelSelected = false
    private(set) var refining = false

    init(assistant: OnDeviceCoach? = nil) {
        self.assistant = assistant ?? OnDeviceCoach()
    }

    func invalidateAdvice() {
        inference?.cancel()
        assistant.cancel()
        inference = nil
        refinement = nil
        answer = nil
        modelSelected = false
        refining = false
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
        let goal = s.goalsEnabled ? s.goal : nil
        let learning = s.options.personalCoaching ? LearningKey(revision: s.learningRevision, excluding: s.currentLearningSource) : nil
        if !force, let active, active.count == count, active.revision == s.transcriptRevision,
           active.goal == goal, active.learning == learning,
           active.buyers == s.buyers, active.sellers == s.coachingSellers {
            if s.time < lastSelection || (s.time - lastSelection >= 0.2 && !candidates.isEmpty) {
                select(s, input: active)
            }
            return
        }
        let input = Input(revision: s.transcriptRevision, count: count,
                          sellers: s.coachingSellers, buyers: s.buyers, goal: goal, learning: learning)
        scan?.cancel()
        if s.time < lastSelection || active?.goal != goal || active?.sellers != input.sellers ||
            active?.buyers != input.buyers || active?.learning != learning {
            invalidateAdvice()
        }
        evidence = []
        advice = [:]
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
        let preferences = learned?.0 == learning ? learned?.1 : nil
        let reviews = learning != nil && preferences == nil ? s.history : []
        let work = Task.detached(priority: .userInitiated) {
            let preferred = preferences ?? DialogueCoach.preferences(history: reviews.filter { $0.id != learning?.excluding })
            let cues = SalesIntelligence.analyze(lines, sellers: input.sellers, buyers: input.buyers, through: instant)
            var proposals: [String: DialogueCoach.Advice] = [:]
            for cue in cues where instant - cue.line.end <= 18 && (cue.status == .open || cue.status == .missed) {
                if Task.isCancelled { break }
                let item = DialogueCoach.advise(cue: cue, cues: cues, lines: lines, sellers: input.sellers,
                                                buyers: input.buyers, goal: input.goal, preferences: preferred,
                                                through: instant)
                if !item.evidence.isEmpty { proposals[cue.id] = item }
            }
            return (cues.filter { proposals[$0.id] != nil }, proposals, preferred)
        }
        scan = Task { [weak self, weak s] in
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, let s, self.active == input else { return }
            self.candidates = result.0
            self.advice = result.1
            if let learning { self.learned = (learning, result.2) }
            self.select(s, input: input)
            self.lastProcessingMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            s.objectWillChange.send()
        }
    }

    private func select(_ s: Session, input: Input) {
        lastSelection = s.time
        guard let cue = policy.choose(candidates, at: s.time, frequency: s.options.coachFrequency,
                                      sellers: input.sellers, buyers: input.buyers),
              let proposal = advice[cue.id] else {
            if refinement != nil { invalidateAdvice() }
            current = nil
            evidence = []
            return
        }
        let key = Refinement(id: cue.id, goal: input.goal, advice: proposal)
        if key != refinement {
            invalidateAdvice()
            refinement = key
            if s.options.localCoaching && !s.seekPending {
                let time = s.time
                refining = true
                inference = Task { [weak self, weak s, assistant] in
                    guard !Task.isCancelled else { return }
                    let result = await assistant.suggest(cue: cue, question: proposal.question,
                        evidence: proposal.evidence, goal: key.goal, through: time, enabled: true)
                    guard !Task.isCancelled, let self, let s, self.refinement == key,
                          s.options.localCoaching, s.options.coachNow, !s.liveEnded else { return }
                    self.refining = false
                    // An unrelated caption may have started a new analysis. Reuse
                    // this answer only if its complete evidence key still matches.
                    if !s.seekPending, s.time >= cue.line.end, s.time - cue.line.end <= 18,
                       result?.evidence == proposal.evidence {
                        self.answer = result
                        if self.current?.id == key.id { self.publish(cue, proposal: proposal) }
                    }
                    s.objectWillChange.send()
                }
            }
        }
        publish(cue, proposal: proposal)
    }

    private func publish(_ cue: SalesIntelligence.Cue, proposal: DialogueCoach.Advice) {
        modelSelected = answer != nil
        evidence = proposal.evidence
        let detail = answer.map { proposal.reason + " · " + $0.reason } ?? proposal.reason
        current = .init(id: cue.id, line: cue.line, kind: cue.kind, question: answer?.question ?? proposal.question,
                        reason: detail, status: cue.status, reply: cue.reply)
    }

    func isSnoozed(_ time: Double) -> Bool { policy.isSnoozed(at: time) }

    func resume(_ s: Session) {
        policy.resume()
        if let active { select(s, input: active) }
        s.objectWillChange.send()
    }

    func dismiss(_ cue: SalesIntelligence.Cue, in s: Session, snooze: Bool = false) {
        guard current == cue else { return }
        invalidateAdvice()
        evidence = []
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
        invalidateAdvice()
        advice = [:]
        evidence = []
        learned = nil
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
        assistant.reset()
        otherTracks[from] = votes
        votes = otherTracks.removeValue(forKey: to) ?? []
    }

    func reset() {
        stop()
        assistant.reset()
        votes = []
        otherTracks = [:]
    }
}
