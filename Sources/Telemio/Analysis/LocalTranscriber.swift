import AVFoundation
import Speech

/// File-only draft captions. Never request speech permission on app launch,
/// submit audio for remote recognition, or guess a transcript speaker.
enum LocalTranscriber {
    enum Failure: String, LocalizedError {
        case badSource = "Choose a local recording to transcribe."
        case unbundled = "Open the packaged Telemio app to request Speech Recognition access."
        case denied = "Allow Telemio under System Settings → Privacy & Security → Speech Recognition."
        case unsupported = "On-device speech recognition is unavailable for the current language. Import timed captions instead."
        case unavailable = "Local speech recognition is currently unavailable. Retry later or import captions."
        case timedOut = "Local speech recognition timed out. Retry or import timed captions."
        case noSpeech = "No timed speech was recognized. Check the language and audio or import captions."
        var errorDescription: String? { rawValue }
    }

    static func requireLocalSpeech(authorized: Bool, supported: Bool, available: Bool) throws {
        guard authorized else { throw Failure.denied }
        guard supported else { throw Failure.unsupported }
        guard available else { throw Failure.unavailable }
    }

    static func transcribe(_ url: URL, trackIndex: Int = 0) async throws -> [TranscriptLine] {
        try Task.checkCancellation()
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else { throw Failure.badSource }
        guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
            throw Failure.unbundled
        }
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        try Task.checkCancellation()
        guard status == .authorized else { throw Failure.denied }
        let locale = Locale.current
        guard let recognizer = SFSpeechRecognizer(locale: locale),
              let language = locale.language.languageCode,
              recognizer.locale.language.languageCode == language else { throw Failure.unsupported }
        try requireLocalSpeech(authorized: status == .authorized,
                               supported: recognizer.supportsOnDeviceRecognition,
                               available: recognizer.isAvailable)
        let callbacks = OperationQueue()
        callbacks.maxConcurrentOperationCount = 1
        recognizer.queue = callbacks

        var chunks = Chunks()
        var lines: [TranscriptLine] = []
        try await AudioReader.readPCM(url, trackIndex: trackIndex) { samples, start in
            for chunk in chunks.append(samples, at: start) {
                lines += try await recognize(chunk, using: recognizer)
            }
        }
        if let tail = chunks.finish() { lines += try await recognize(tail, using: recognizer) }
        try Task.checkCancellation()
        guard !lines.isEmpty else { throw Failure.noSpeech }
        return lines
    }

    struct Chunk {
        let start: Double
        let samples: [Float]
        var duration: Double { Double(samples.count) / 16_000 }
    }

    /// AudioReader delivers 16 kHz mono PCM. Bound each recognition task to
    /// 45 seconds and start a new time base after an edit or a real audio gap.
    struct Chunks {
        private var samples: [Float] = []
        private var start = 0.0

        mutating func append(_ input: [Float], at time: Double) -> [Chunk] {
            guard time.isFinite, time >= 0, !input.isEmpty else { return [] }
            var ready: [Chunk] = []
            let expected = start + Double(samples.count) / 16_000
            if abs(time - expected) > 0.02, let pending = finish() { ready.append(pending) }
            if samples.isEmpty { start = time }
            samples.append(contentsOf: input)
            while samples.count >= 45 * 16_000 {
                // Prefer a quiet 200 ms boundary near the end to avoid bisecting a word.
                var cut = 45 * 16_000
                for end in stride(from: cut, through: 40 * 16_000, by: -1600) {
                    if samples[(end - 3200)..<end].allSatisfy({ abs($0) < 0.004 }) {
                        cut = end - 1600
                        break
                    }
                }
                ready.append(Chunk(start: start, samples: Array(samples.prefix(cut))))
                samples = Array(samples.dropFirst(cut))
                start += Double(cut) / 16_000
            }
            return ready
        }

        mutating func finish() -> Chunk? {
            guard !samples.isEmpty else { return nil }
            defer { samples = [] }
            return Chunk(start: start, samples: samples)
        }
    }

    private static func recognize(_ chunk: Chunk, using recognizer: SFSpeechRecognizer) async throws -> [TranscriptLine] {
        try Task.checkCancellation()
        guard chunk.samples.contains(where: { $0 != 0 }) else { return [] }
        try requireLocalSpeech(authorized: SFSpeechRecognizer.authorizationStatus() == .authorized,
                               supported: recognizer.supportsOnDeviceRecognition, available: recognizer.isAvailable)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else {
            throw Failure.unavailable
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let (results, sink) = AsyncThrowingStream<[TranscriptLine], Error>.makeStream()
        let start = chunk.start, duration = chunk.duration
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let error = error as NSError? {
                // Speech can report silence as an error in the middle of a long file.
                if error.domain == "kAFAssistantErrorDomain", error.code == 1110 {
                    sink.yield([])
                    sink.finish()
                } else { sink.finish(throwing: error) }
            } else if let result, result.isFinal {
                let words = result.bestTranscription.segments.map {
                    Word(start: $0.timestamp, duration: $0.duration, text: $0.substring)
                }
                sink.yield(captions(words, offset: start, duration: duration))
                sink.finish()
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(90))
            sink.finish(throwing: Failure.timedOut)
        }
        defer {
            timeout.cancel()
            sink.finish()
            if task.state != .completed { task.cancel() }
        }
        for offset in stride(from: 0, to: chunk.samples.count, by: 4096) {
            try Task.checkCancellation()
            let count = min(4096, chunk.samples.count - offset)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channel = buffer.floatChannelData?[0] else { throw Failure.unavailable }
            buffer.frameLength = buffer.frameCapacity
            chunk.samples.withUnsafeBufferPointer { data in
                if let base = data.baseAddress { channel.update(from: base + offset, count: count) }
            }
            request.append(buffer)
        }
        request.endAudio()
        for try await cues in results {
            try Task.checkCancellation()
            return cues
        }
        try Task.checkCancellation()
        throw Failure.unavailable
    }

    struct Word {
        let start: Double
        let duration: Double
        let text: String
    }

    static func captions(_ words: [Word], offset: Double, duration: Double) -> [TranscriptLine] {
        guard offset.isFinite, offset >= 0, duration.isFinite, duration > 0 else { return [] }
        var lines: [TranscriptLine] = []
        var text = "", start = 0.0, end = 0.0
        func flush() {
            guard !text.isEmpty else { return }
            lines.append(TranscriptLine(start: offset + start, end: offset + end, speaker: "", text: text))
            text = ""
        }
        for word in words {
            let part = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty, word.start.isFinite, word.duration.isFinite, word.duration > 0,
                  word.start >= start, word.start < duration else { continue }
            let stop = min(duration, word.start + word.duration)
            if word.start - end >= 0.7 || stop - start > 6 || text.count + part.count > 82 { flush() }
            if text.isEmpty { start = word.start }
            else { text += " " }
            text += part
            end = max(stop, end)
            if let last = text.last, ".?!。？！".contains(last) { flush() }
        }
        flush()
        return lines
    }
}

extension LocalTranscriber {
    /// One monotonic sweep over start-sorted input. Even a tiny overlap with
    /// existing speech suppresses the whole incoming cue. Never trim the time
    /// and pretend the same words were spoken in a shorter interval.
    static func fillingGaps(in existing: [TranscriptLine], using incoming: [TranscriptLine],
                            duration: Double) -> [TranscriptLine] {
        let prior = existing.sorted { $0.start < $1.start }
        var cursor = 0, latestEnd: Double = 0
        var fresh = [TranscriptLine]()
        let valid = incoming.filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start
                && (duration <= 0 || $0.end <= duration)
        }.sorted { $0.start < $1.start }
        for cue in valid {
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            while cursor < prior.count && prior[cursor].start <= cue.start {
                latestEnd = max(latestEnd, prior[cursor].end)
                cursor += 1
            }
            guard cue.start >= latestEnd, cursor == prior.count || cue.end <= prior[cursor].start else { continue }
            fresh.append(TranscriptLine(start: cue.start, end: cue.end, speaker: "", text: text))
            latestEnd = cue.end
        }
        return fresh.isEmpty ? existing : (prior + fresh).sorted { $0.start < $1.start }
    }
}
