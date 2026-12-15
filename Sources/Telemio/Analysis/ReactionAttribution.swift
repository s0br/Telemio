import Foundation

/// A short-lived rendering hint for one completed utterance. This API never creates
/// a speaker link, changes the transcript or assigns a role to a participant.
enum ReactionAttribution {
    private static func prepareSync(for line: TranscriptLine, lines: [TranscriptLine],
                                    audio: [VoicePoint], epoch: UInt64) -> MouthSynchronization? {
        guard epoch > 0, line.start.isFinite, line.start >= 0, line.end.isFinite,
              (2...12).contains(line.end - line.start), !line.text.isEmpty else { return nil }
        var found = false
        for other in lines where other.start < line.end && other.end > line.start {
            guard !found, other == line else { return nil }
            found = true
        }
        guard found else { return nil }

        let minAudioTime = line.start + 0.1 - 1e-6
        let maxAudioTime = line.end
        var firstIdx = -1
        var lastIdx = -1
        var contiguous = true
        for i in 0..<audio.count {
            let t = audio[i].time
            if t >= minAudioTime && t <= maxAudioTime {
                if firstIdx < 0 { firstIdx = i }
                else if lastIdx != i &- 1 { contiguous = false }
                lastIdx = i
            }
        }
        guard firstIdx >= 0 else { return nil }
        let first = audio[firstIdx]
        let last = audio[lastIdx]
        guard first.time <= line.start + 0.201, last.time >= line.end - 0.101 else { return nil }
        switch first.source {
        case .file, .application: break
        case .microphone, .unspecified: return nil
        }
        let window = MouthSynchronization.Window(start: line.start, end: line.end)
        if contiguous {
            return try? MouthSynchronization(window: window, audio: audio[firstIdx...lastIdx])
        }
        let filtered = audio.filter { $0.time >= minAudioTime && $0.time <= maxAudioTime }
        return try? MouthSynchronization(window: window, audio: filtered[...])
    }

    @inline(__always)
    private static func hasUniqueBox(_ faces: [FaceSample], for id: Int, hint: inout Int) -> Bool {
        faces.withUnsafeBufferPointer { buf in
            let n = buf.count
            guard let p = buf.baseAddress else { return false }
            var hit = -1
            if hint >= 0 && hint < n && p[hint].id == id {
                hit = hint
            } else {
                for i in 0..<n where p[i].id == id { hit = i; break }
                hint = hit
            }
            guard hit >= 0 else { return false }
            let box = p[hit].box
            guard !box.isEmpty else { return false }
            for i in 0..<n where i != hit {
                if p[i].id == id || MouthSynchronization.overlapsAtLeastQuarter(p[i].box, box) { return false }
            }
            return true
        }
    }

    @inline(__always)
    private static func hasUniqueBox(_ faces: [MouthSynchronization.Snapshot.Mouth], for id: Int, hint: inout Int) -> Bool {
        faces.withUnsafeBufferPointer { buf in
            let n = buf.count
            guard let p = buf.baseAddress else { return false }
            var hit = -1
            if hint >= 0 && hint < n && p[hint].id == id {
                hit = hint
            } else {
                for i in 0..<n where p[i].id == id { hit = i; break }
                hint = hit
            }
            guard hit >= 0 else { return false }
            let box = p[hit].box
            guard !box.isEmpty else { return false }
            for i in 0..<n where i != hit {
                if p[i].id == id || MouthSynchronization.overlapsAtLeastQuarter(p[i].box, box) { return false }
            }
            return true
        }
    }

    static func suggestedTrack(for line: TranscriptLine, lines: [TranscriptLine],
                               frames: [AnalysisFrame], audio: [VoicePoint], epoch: UInt64) -> Int? {
        guard var sync = prepareSync(for: line, lines: lines, audio: audio, epoch: epoch),
              let span = sync.observeValidatedTurn(frames: frames, start: line.start, end: line.end, epoch: epoch),
              let pick = sync.assessment().suggestion else { return nil }
        // A box collision during a turn can make the strongest apparent match
        // ambiguous even when only one of two mouths yielded measurements.
        if span.firstIdx >= 0 {
            let uniqueOK = frames.withUnsafeBufferPointer { fBuf -> Bool in
                guard let fPtr = fBuf.baseAddress else { return false }
                var hint = -1
                for i in span.firstIdx...span.lastIdx {
                    let t = fPtr[i].time
                    guard t >= line.start && t < line.end else { continue }
                    guard hasUniqueBox(fPtr[i].faces, for: pick.track, hint: &hint) else { return false }
                }
                return true
            }
            guard uniqueOK else { return nil }
        }
        return pick.track
    }

    static func suggestedTrack(for line: TranscriptLine, lines: [TranscriptLine],
                               samples frames: [MouthSynchronization.Snapshot], audio: [VoicePoint], epoch: UInt64) -> Int? {
        guard var sync = prepareSync(for: line, lines: lines, audio: audio, epoch: epoch),
              let span = sync.observeValidatedTurn(samples: frames, start: line.start, end: line.end, epoch: epoch),
              let pick = sync.assessment().suggestion else { return nil }
        // A box collision during a turn can make the strongest apparent match
        // ambiguous even when only one of two mouths yielded measurements.
        if span.firstIdx >= 0 {
            let uniqueOK = frames.withUnsafeBufferPointer { fBuf -> Bool in
                guard let fPtr = fBuf.baseAddress else { return false }
                var hint = -1
                for i in span.firstIdx...span.lastIdx {
                    let t = fPtr[i].time
                    guard t >= line.start && t < line.end else { continue }
                    guard hasUniqueBox(fPtr[i].faces, for: pick.track, hint: &hint) else { return false }
                }
                return true
            }
            guard uniqueOK else { return nil }
        }
        return pick.track
    }
}
