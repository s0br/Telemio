import CMotion

/// A measurement of the source mix. A periodic signal need not be speech.
struct VoicePoint: Sendable, Equatable {
    let time: Double
    let pitchHz: Double?
    let levelDB: Double?
}

/// Own one instance per serial 16 kHz mono PCM stream. Replace on seek.
final class VoiceEngine {
    private let state = ltm_voice_create()!

    deinit { ltm_voice_destroy(state) }

    /// Supply the timestamp of the first sample. Only complete, contiguous
    /// 100 ms windows are returned, stamped at their end to avoid lookahead.
    func push(_ samples: [Float], at start: Double) -> [VoicePoint] {
        guard !samples.isEmpty else { return [] }
        let capacity = (samples.count - 1) / Int(LTM_VOICE_WINDOW) + 1
        var values = Array(repeating: LTMVoicePoint(), count: capacity)
        let count = ltm_voice_push(state, start, samples, samples.count, &values, capacity)
        return values.prefix(count).map { value in
            VoicePoint(time: value.time, pitchHz: value.pitchHz.isFinite ? value.pitchHz : nil,
                       levelDB: value.levelDB.isFinite ? value.levelDB : nil)
        }
    }
}
