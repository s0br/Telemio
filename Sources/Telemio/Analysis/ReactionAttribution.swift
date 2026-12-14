import Foundation

/// A short-lived rendering hint for one completed utterance. This API never creates
/// a speaker link, changes the transcript or assigns a role to a participant.
enum ReactionAttribution {
    private struct Coverage {
        var seen = 0
        var usable = 0

        mutating func observe(_ gap: Double?) {
            seen += 1
            if let gap, (0...100).contains(gap) { usable += 1 }
        }
    }

    static func suggestedTrack(for line: TranscriptLine, lines: [TranscriptLine],
                               frames: [AnalysisFrame], audio: [VoicePoint], epoch: UInt64) -> Int? {
        // A replay query can include many frames outside this one utterance.
        let samples = frames.lazy.filter { $0.time >= line.start && $0.time < line.end }
        return suggestedTrack(for: line, lines: lines, samples: samples.map(MouthSynchronization.Snapshot.init),
                              audio: audio, epoch: epoch)
    }

    static func suggestedTrack(for line: TranscriptLine, lines: [TranscriptLine],
                               samples frames: [MouthSynchronization.Snapshot], audio: [VoicePoint], epoch: UInt64) -> Int? {
        guard epoch > 0, line.start.isFinite, line.start >= 0, line.end.isFinite,
              (2...12).contains(line.end - line.start), !line.text.isEmpty else { return nil }
        var found = false
        for other in lines where other.start < line.end && other.end > line.start {
            guard !found, other == line else { return nil }
            found = true
        }
        let points = audio.filter { $0.time >= line.start + 0.1 - 1e-6 && $0.time <= line.end }
        guard found, let first = points.first, let last = points.last,
              first.time <= line.start + 0.201, last.time >= line.end - 0.101 else { return nil }
        switch first.source {
        case .file, .application: break
        case .microphone, .unspecified: return nil
        }
        let window = MouthSynchronization.Window(start: line.start, end: line.end)
        guard var sync = try? MouthSynchronization(window: window, audio: points[...]) else { return nil }
        var previous = line.start
        var count = 0
        var observations = [Int: Coverage]()
        for frame in frames where frame.time >= line.start && frame.time < line.end {
            guard frame.sourceEpoch == epoch, frame.time - previous <= 0.25,
                  count == 0 || frame.time > previous else { return nil }
            previous = frame.time
            count += 1
            for face in frame.faces {
                observations[face.id, default: Coverage()].observe(face.gap)
            }
            sync.observe(frame, cut: false)
        }
        // If another participant is visible but their mouth cannot be measured,
        // there is no fair comparison. Never pick the one observable mouth by default.
        guard observations.values.allSatisfy({ $0.seen == count && $0.usable * 5 >= count * 4 }),
              line.end - previous <= 0.25, let pick = sync.assessment().suggestion else { return nil }
        // A box collision during a turn can make the strongest apparent match
        // ambiguous even when only one of two mouths yielded measurements.
        for frame in frames where frame.time >= line.start && frame.time < line.end {
            guard frame.uniqueBox(for: pick.track) != nil else { return nil }
        }
        return pick.track
    }
}
