import Foundation

/// Ephemeral hints from two independent capture streams. Neither audio stream
/// establishes the identity of a face, caption author or individual speaker.
@MainActor
final class DeliveryCoach {
    struct Cue: Equatable {
        enum Kind { case overlap, wait, invite, pace, pitch }
        let kind: Kind
        let title: String
        let reason: String
        let time: Double
        var urgent: Bool { kind == .overlap || kind == .wait }
    }

    private(set) var cue: Cue?
    private(set) var timing = TurnTiming.Report()
    private var pending: Task<Void, Never>?
    private var last = -Double.infinity
    private var cooldown: [Cue.Kind: Double] = [:]
    private var mutedUntil = 0.0
    private var frequency: CoachPolicy.Frequency?
    private var usingApp = false
    private var enabled = false

    func reset() {
        pending?.cancel()
        pending = nil
        last = -.infinity
        timing = .init()
        cue = nil
        enabled = false
        cooldown = [:]
        mutedUntil = 0
    }

    func dismiss(at time: Double) {
        cue = nil
        mutedUntil = time + 8
    }

    func wait() async { await pending?.value }

    func update(_ s: Session) {
        let now = s.time
        guard s.mode == .live, !s.liveEnded, now.isFinite, now >= 0,
              s.options.coachNow, s.options.audioContext, s.options.deliveryCoaching, s.micAudio else {
            if enabled { reset() }
            return
        }
        if now < last || frequency != s.options.coachFrequency || usingApp != s.appAudio { reset() }
        enabled = true
        frequency = s.options.coachFrequency
        usingApp = s.appAudio
        // The timer also fires between audio drains. Never enqueue a backlog
        // or keep an old speech state while waiting for a stalled producer.
        if now - last > 0.6 {
            cue = nil
            timing = .init()
        }
        guard now - last >= 0.19, pending == nil else { return }
        last = now
        let mic = s.microphone.points
        let meeting = usingApp ? s.voice.points : []
        guard !mic.isEmpty else { return }
        let work = Task.detached(priority: .userInitiated) {
            let turns = TurnTiming.analyze(mic: mic, meeting: meeting, at: now)
            let trend = turns.micActive ? DeliveryTrend.analyze(mic: mic, at: now) : nil
            return (turns, trend)
        }
        pending = Task { [weak self, weak s] in
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, let s else { return }
            self.pending = nil
            guard s.mode == .live, !s.liveEnded, s.micAudio, self.usingApp == s.appAudio,
                  (0...0.45).contains(s.time - now) else { return }
            self.accept(result.0, trend: result.1, at: now)
            s.objectWillChange.send()
        }
    }

    private func accept(_ turns: TurnTiming.Report, trend: DeliveryTrend.Report?, at now: Double) {
        timing = turns
        guard now >= mutedUntil, turns.micActive, !usingApp || turns.ready else { cue = nil; return }
        if let current = cue, now - current.time >= 5 || (turns.meetingActive && current.kind != .overlap) {
            cue = nil
        }
        func offer(_ kind: Cue.Kind, _ title: String, _ reason: String) {
            guard now >= cooldown[kind, default: 0] else { return }
            cue = Cue(kind: kind, title: title, reason: reason, time: now)
            cooldown[kind] = now + (kind == .overlap ? 12 : frequency == .all ? 20 : 45)
        }
        if turns.yieldFloor {
            offer(.overlap, "Give them room.", "Mic and meeting speech overlapped at least twice in 15s.")
        } else if !turns.meetingActive && cue == nil && frequency != .essential {
            if turns.waiting {
                offer(.wait, "Wait a beat.", "Your mic picked up again before a reply from the meeting.")
            } else if turns.monologue >= 45, let share = turns.micShare, share > 0.72 {
                let percent = Int((share * 100).rounded())
                offer(.invite, "Invite a response.", "\(Int(turns.monologue))s mic turn · \(percent)% of recent speech on mic.")
            } else if let faster = trend?.fasterPercent {
                offer(.pace, "Slow down a little.", "Mic rhythm is up \(faster)% from earlier in the call.")
            } else if let narrower = trend?.narrowerPercent {
                offer(.pitch, "Vary your emphasis.", "Mic pitch range is \(narrower)% narrower than earlier.")
            }
        }
    }
}
