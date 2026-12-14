import AVFoundation

/// Independent local labels in, aggregated scores out. Never serialize a
/// transcript, source path, face track, speaker ID, feature vector or box.
enum VoiceValidation {
    struct Labels: Decodable {
        var audioTrack: Int?
        let speech: [SpeechInterval]
        var corrected: [SpeechInterval]?
        var sync: [MouthSynchronization.Window]?
        var labelProvenance: String?
    }

    struct Report: Encodable {
        let schemaVersion = 1
        let kind = "voiceValidation"
        let audioTrack, audioWindows, groupedTurns, unassignedTurns: Int
        let before: SpeechIntervals.Score
        var after: SpeechIntervals.Score?
        var errorRateChange: Double?
        var sync: MouthSynchronization.Summary?
    }

    static func run(video: URL, annotations: URL) async throws -> String {
        guard video.isFileURL, let data = try ValidationInput.read(annotations) else { throw SpeechIntervals.Failure.invalid }
        let labels = try JSONDecoder().decode(Labels.self, from: data)
        if let provenance = labels.labelProvenance {
            let normalized = provenance.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty, !ResearchValidation.forbiddenProvenances.contains(normalized) else {
                throw SpeechIntervals.Failure.invalid
            }
        }
        let track = labels.audioTrack ?? 1
        guard track > 0 else { throw SpeechIntervals.Failure.invalid }
        let duration = try await AVURLAsset(url: video).load(.duration).seconds
        let windows = labels.sync ?? []
        guard windows.count <= 2000 else { throw SpeechIntervals.Failure.invalid }
        var last = 0.0
        for window in windows {
            guard window.start >= last, window.end <= duration else { throw SpeechIntervals.Failure.invalid }
            _ = try MouthSynchronization(window: window, audio: [])
            last = window.end
        }
        let validated = try SpeechIntervals.score(reference: labels.speech, hypothesis: labels.corrected ?? [],
                                                    duration: duration, anonymous: false)
        var points: [VoicePoint] = []
        try await VoiceScan.run(video, trackIndex: track - 1) { points += $0 }
        guard !points.isEmpty else { throw AudioReader.Failure.noAudio }
        guard points.allSatisfy({ $0.source == .file(track: track - 1) }) else {
            throw SpeechIntervals.Failure.invalid
        }
        let turns = AcousticTurns.analyze(points)
        try Task.checkCancellation()
        let inferred = turns.compactMap { turn -> SpeechInterval? in
            guard turn.start < duration else { return nil }
            return SpeechInterval(start: turn.start, end: min(duration, turn.end), speaker: turn.cluster ?? 0)
        }
        let before = try SpeechIntervals.score(reference: labels.speech, hypothesis: inferred,
                                                duration: duration, anonymous: true)
        let unknown = turns.filter { $0.cluster == nil }.count
        var report = Report(audioTrack: track, audioWindows: points.count, groupedTurns: turns.count - unknown,
                            unassignedTurns: unknown, before: before)
        if labels.corrected != nil {
            report.after = validated
            if let before = before.errorRate, let after = validated.errorRate { report.errorRateChange = after - before }
        }
        if !windows.isEmpty {
            // No video analysis unless the caller explicitly requests a sync evaluation.
            // Discard each window's transient geometry on advancing to the next.
            var summary = MouthSynchronization.Summary()
            var offset = 0
            var samples: [MouthSynchronization] = []
            for w in windows {
                while offset < points.count, points[offset].time < w.start { offset += 1 }
                let start = offset
                while offset < points.count, points[offset].time <= w.end + 1e-6 { offset += 1 }
                samples.append(try MouthSynchronization(window: w, audio: points[start..<offset]))
            }
            var next = 0
            func finish() {
                summary.record(samples[next])
                samples[next].clear()
                next += 1
            }
            try await Analyzer.scan(video, through: last) { batch in
                let cuts = Set(batch.cuts)
                for frame in batch.frames {
                    while next < windows.count, windows[next].end <= frame.time { finish() }
                    guard next < windows.count else { break }
                    samples[next].observe(frame, cut: cuts.contains(frame.time))
                }
            }
            while next < samples.count { finish() }
            report.sync = summary
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(report), as: UTF8.self)
    }
}
