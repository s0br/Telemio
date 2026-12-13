import CMotion

/// A measurement of the source mix. A periodic signal need not be speech.
struct VoicePoint: Sendable, Equatable {
    let time: Double
    let pitchHz: Double?
    let levelDB: Double?
    var jitterPercent: Double?
    var shimmerPercent: Double?
    var harmonicityDB: Double?
    var spectrum: [Float]?
}

/// Own one instance per serial 16 kHz mono PCM stream. Replace on seek.
final class VoiceEngine {
    private let state = telemio_voice_create()!

    deinit { telemio_voice_destroy(state) }

    /// Supply the timestamp of the first sample. Only complete, contiguous
    /// 100 ms windows are returned, stamped at their end to avoid lookahead.
    func push(_ samples: [Float], at start: Double) -> [VoicePoint] {
        guard !samples.isEmpty else { return [] }
        let capacity = (samples.count - 1) / Int(TELEMIO_VOICE_WINDOW) + 1
        var values = Array(repeating: TelemioVoicePoint(), count: capacity)
        let count = telemio_voice_push(state, start, samples, samples.count, &values, capacity)
        return values.prefix(count).map { value in
            let bands = value.spectrum
            let spectrum: [Float]? = bands.0.isFinite ?
                [bands.0, bands.1, bands.2, bands.3, bands.4, bands.5,
                 bands.6, bands.7, bands.8, bands.9, bands.10, bands.11] : nil
            return VoicePoint(time: value.time, pitchHz: value.pitchHz.isFinite ? value.pitchHz : nil,
                              levelDB: value.levelDB.isFinite ? value.levelDB : nil,
                              jitterPercent: value.jitterPercent.isFinite ? value.jitterPercent : nil,
                              shimmerPercent: value.shimmerPercent.isFinite ? value.shimmerPercent : nil,
                              harmonicityDB: value.harmonicityDB.isFinite ? value.harmonicityDB : nil,
                              spectrum: spectrum)
        }
    }
}
