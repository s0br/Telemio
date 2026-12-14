import Foundation

/// A local review of one caption and one recording track. A suggestion never
/// changes a name, a role or another turn, even when its track number repeats.
enum SpeakerLinker {
    struct Scope: Equatable, Sendable {
        let generation, scan, voice, transcript: UUID
        let track: Int
    }

    struct Sample: Equatable, Sendable {
        let track: Int
        let time: Double
        let epoch: UInt64
        let box: CGRect

        func matches(_ frame: AnalysisFrame?) -> Bool {
            guard let frame, frame.time == time, epoch > 0, frame.sourceEpoch == epoch else { return false }
            let faces = frame.faces.filter { $0.id == track }
            return faces.count == 1 && faces[0].box == box
        }

        // Session.seek rounds to 60,000 ticks per second. Seek inside the
        // sampled frame instead of landing one frame early.
        var position: Double { (time * 60_000).rounded(.up) / 60_000 }
    }

    struct Inspection: Sendable {
        let scope: Scope
        let anchor: SalesAnchor
        let prior: TurnLink?
        fileprivate(set) var samples: [Sample] = []
        fileprivate(set) var assessment: MouthSynchronization.Assessment?
        fileprivate(set) var warning: String?
        fileprivate(set) var priorVerified = false

        var suggested: Sample? {
            guard warning == nil, let id = assessment?.suggestion?.track else { return nil }
            return samples.first { $0.track == id }
        }

        func change(to sample: Sample?) -> Change? {
            if let sample, !samples.contains(sample) { return nil }
            guard sample != nil || prior != nil else { return nil }
            return Change(scope: scope, anchor: anchor, prior: prior, sample: sample)
        }
    }

    /// A single explicit confirmation. Check the revision, the unique original
    /// turn, the previous decision and the *exact* archived sample at commit.
    struct Change: Sendable {
        let scope: Scope
        let anchor: SalesAnchor
        let prior: TurnLink?
        let sample: Sample?

        var link: TurnLink? {
            sample.map { TurnLink(anchor: anchor, track: $0.track, sampleTime: $0.time, box: $0.box) }
        }

        func applying(to review: ReactionReview, scope current: Scope, lines: [TranscriptLine],
                      frames: RecordedFrameStore) -> ReactionReview? {
            guard scope == current, scope.track >= 0,
                  let line = anchor.resolve(in: lines), anchor == SalesAnchor(line),
                  review.links.first(where: { $0.anchor == anchor }) == prior, link != prior else { return nil }
            if let sample {
                guard sample.track > 0, sample.time >= anchor.start, sample.time < anchor.end,
                      sample.matches(frames.exact(at: sample.time)?.frame) else { return nil }
            }
            var updated = review
            updated.links.removeAll { $0.anchor == anchor }
            if let link { updated.links.append(link) }
            return updated
        }
    }

    /// Rejections live only while Voice is open. Confirmations share Session's
    /// reaction undo history so a second undo never re-applies a removed link.
    struct Review {
        private enum Step { case rejected(SalesAnchor), applied(Change) }
        private var scope: Scope?
        private var history: [Step] = []
        private var rejected = Set<SalesAnchor>()

        mutating func resetIfNeeded(_ current: Scope) {
            guard scope != current else { return }
            scope = current
            history.removeAll()
            rejected.removeAll()
        }

        func isRejected(_ inspection: Inspection) -> Bool {
            scope == inspection.scope && rejected.contains(inspection.anchor)
        }

        mutating func reject(_ inspection: Inspection) {
            guard scope == inspection.scope, inspection.suggested != nil,
                  rejected.insert(inspection.anchor).inserted else { return }
            push(.rejected(inspection.anchor))
        }

        mutating func record(_ change: Change) {
            guard change.scope == scope else { return }
            push(.applied(change))
        }

        private mutating func push(_ step: Step) {
            history.append(step)
            if history.count > 32 { history.removeFirst() }
        }

        func canUndo(scope current: Scope, links: [TurnLink], canRestore: Bool) -> Bool {
            guard scope == current, let step = history.last else { return false }
            switch step {
            case .rejected: return true
            case .applied(let change):
                return canRestore && links.first(where: { $0.anchor == change.anchor }) == change.link
            }
        }

        mutating func undo(scope current: Scope, links: [TurnLink], canRestore: Bool, restore: () -> Void) {
            guard canUndo(scope: current, links: links, canRestore: canRestore),
                  let step = history.popLast() else { return }
            switch step {
            case .rejected(let anchor): rejected.remove(anchor)
            case .applied: restore()
            }
        }
    }

    /// Inspect one requested turn on a worker. Read only indexed source
    /// samples, never decode the movie or start a second tracking pass.
    static func inspect(scope: Scope, line: TranscriptLine, lines: [TranscriptLine], prior: TurnLink?,
                        frames: RecordedFrameStore, trace: VoiceTrace, experimental: Bool) -> Inspection {
        let anchor = SalesAnchor(line)
        var result = Inspection(scope: scope, anchor: anchor, prior: prior)
        guard line.start.isFinite, line.end.isFinite, line.start >= 0, line.end > line.start,
              anchor.resolve(in: lines) == line, prior == nil || prior?.anchor == anchor else {
            result.warning = "Caption missing, edited or ambiguous."
            return result
        }
        if let prior, let frame = frames.exact(at: prior.sampleTime)?.frame,
           let face = frame.faces.first(where: { $0.id == prior.track }) {
            let common = face.box.intersection(prior.box)
            let area = common.isNull ? 0 : common.width * common.height
            let union = face.box.width * face.box.height + prior.box.width * prior.box.height - area
            result.priorVerified = prior.sampleTime >= line.start && prior.sampleTime <= line.end + 1
                && union > 0 && area >= 0.7 * union
        }

        let duration = line.end - line.start
        var sync: MouthSynchronization?
        if experimental {
            if !(2...12).contains(duration) {
                result.warning = "Timing comparison needs a turn lasting 2–12 seconds."
            } else if lines.contains(where: { $0 != line && $0.start < line.end && $0.end > line.start }) {
                result.warning = "Overlapping captions. The mix cannot isolate this turn."
            } else {
                let audio = trace.recent(at: line.end + 1e-6, span: duration + 1e-6)
                if !audio.allSatisfy({ $0.source == .file(track: scope.track) }) {
                    result.warning = "Audio source changed. Refresh after the scan."
                } else {
                    sync = try? MouthSynchronization(window: .init(start: line.start, end: line.end),
                                                     audio: audio[...])
                }
            }
        }

        // Manual review also works with box-only tracks and no audio. Cap
        // long captions to their last 12 seconds and keep one sample per face.
        let start = max(line.start, line.end - 12)
        let middle = start + (line.end - start) / 2
        let lo = frames.pastEnd(at: start.nextDown)
        let hi = frames.pastEnd(at: line.end.nextDown)
        guard hi > lo, hi - lo <= 2_880 else {
            result.warning = "No usable video window. Check the scan or review the turn in replay."
            return result
        }
        var epoch: UInt64?
        var samples: [Int: Sample] = [:]
        for i in lo..<hi {
            guard !Task.isCancelled, let pts = frames.timestamp(i), let entry = frames.exact(at: pts),
                  let id = entry.frame.sourceEpoch, id > 0 else {
                result.warning = "Frame unavailable. Refresh or revisit the source."
                return result
            }
            guard epoch == nil || (id == epoch && !entry.cut) else {
                result.warning = "Scene changed within the turn. Inspect the speaker in replay."
                return result
            }
            epoch = id
            sync?.observe(entry.frame, cut: entry.cut)
            for face in entry.frame.faces where face.id > 0 && !face.box.isEmpty {
                if let best = samples[face.id], abs(best.time - middle) <= abs(pts - middle) { continue }
                samples[face.id] = Sample(track: face.id, time: pts, epoch: id, box: face.box)
            }
        }
        result.samples = samples.values.sorted { $0.track < $1.track }
        if let sync {
            result.assessment = sync.assessment()
            result.warning = result.assessment?.refusal?.rawValue
            // Don't suggest a speaker on the strength of a partially indexed
            // interval. A manual witness is still valid at its exact time.
            if let last = frames.timestamp(hi - 1), line.end - last > 0.15 {
                result.warning = "Video coverage ends before this turn. Refresh after scanning."
            }
        }
        if result.samples.isEmpty { result.warning = "No visible track. The speaker may be off camera." }
        return result
    }
}
