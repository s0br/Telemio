import AVFoundation
import Speech

/// One instance per opted-in app audio stream. Only text leaves this worker.
/// No microphones, speaker assignments, file writes or network fallback.
final class LiveTranscriber: @unchecked Sendable {
    typealias Lines = @MainActor ([TranscriptLine]) -> Void
    typealias Message = @MainActor (String) -> Void
    private let onLines: Lines
    private let onError: Message
    private let onDraft: Message
    private let recognizer: SFSpeechRecognizer
    private let format: AVAudioFormat

    // All mutable recognizer state belongs to this queue. Capture already
    // delivers mono 16 kHz PCM on a bounded, non-realtime background worker.
    private let worker = DispatchQueue(label: "Telemio.speech.live", qos: .userInitiated)
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var finishing = false
    private var stopped = false
    private var cancelled = false
    private var window = Window()
    private var pending: [Packet] = []
    private var pendingFrames = 0
    private var inputOrder = InputOrder()
    private var onFinished: (@MainActor () -> Void)?

    @MainActor
    static func start(onLines: @escaping Lines, onError: @escaping Message,
                      onDraft: @escaping Message = { _ in }) async throws -> LiveTranscriber {
        try Task.checkCancellation()
        guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
            throw LocalTranscriber.Failure.unbundled
        }
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        try Task.checkCancellation()
        guard status == .authorized else { throw LocalTranscriber.Failure.denied }
        let locale = Locale.current
        guard let recognizer = SFSpeechRecognizer(locale: locale),
              let language = locale.language.languageCode,
              recognizer.locale.language.languageCode == language else { throw LocalTranscriber.Failure.unsupported }
        try LocalTranscriber.requireLocalSpeech(authorized: status == .authorized,
                                               supported: recognizer.supportsOnDeviceRecognition,
                                               available: recognizer.isAvailable)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else {
            throw LocalTranscriber.Failure.unavailable
        }
        return LiveTranscriber(recognizer, format, onLines, onError, onDraft)
    }

    private init(_ recognizer: SFSpeechRecognizer, _ format: AVAudioFormat,
                 _ onLines: @escaping Lines, _ onError: @escaping Message, _ onDraft: @escaping Message) {
        self.recognizer = recognizer
        self.format = format
        self.onLines = onLines
        self.onError = onError
        self.onDraft = onDraft
        let callbacks = OperationQueue()
        callbacks.maxConcurrentOperationCount = 1
        recognizer.queue = callbacks
    }

    deinit { task?.cancel() }

    func feed(_ samples: [Float], at time: Double) {
        guard let packet = Packet(samples, at: time) else { return }
        worker.sync {
            guard !stopped, !cancelled, inputOrder.admit(packet) else { return }
            consume(packet)
        }
    }

    /// Duplicate callbacks during a request handoff must never enqueue the
    /// same audio twice. A forward jump is still a real gap for Window.
    /// A source replacement gets a new transcriber and a fresh media clock.
    struct InputOrder {
        private var last = -Double.infinity
        mutating func admit(_ packet: Packet) -> Bool {
            guard packet.time > last else { return false }
            last = packet.time
            return true
        }
    }

    /// Flush the final utterance without blocking capture shutdown. Keep this
    /// instance alive until leaving the review to receive any final callbacks.
    func finish(_ completion: @escaping @MainActor () -> Void) {
        worker.async { [self] in
            stopped = true
            onFinished = completion
            endUtterance()
            publishCompletionIfDrained()
        }
    }

    /// Same serial worker and main-queue FIFO as onLines, including the
    /// last buffered utterance. Silence and failed recognition must release
    /// the save barrier too.
    private func publishCompletionIfDrained() {
        guard stopped, request == nil, pending.isEmpty, let callback = onFinished else { return }
        onFinished = nil
        DispatchQueue.main.async { callback() }
    }

    func cancel() {
        worker.async { [self] in
            onFinished = nil
            invalidate()
        }
    }

    private func invalidate() {
        cancelled = true
        generation += 1
        task?.cancel()
        task = nil
        request = nil
        pending.removeAll()
        pendingFrames = 0
    }

    private func fail(_ message: String) {
        invalidate()
        DispatchQueue.main.async { [onDraft, onError] in
            onDraft("")
            onError(message)
        }
        publishCompletionIfDrained()
    }

    struct Packet {
        let samples: [Float]
        let time: Double
        init?(_ samples: [Float], at time: Double) {
            guard time.isFinite, time >= 0, (1...16_000).contains(samples.count),
                  samples.allSatisfy(\.isFinite) else { return nil }
            self.samples = samples
            self.time = time
        }
    }

    /// Timings are relative to the first app-audio packet for each request.
    /// Restart at discontinuities so dropped audio never compresses the clock.
    struct Window {
        private(set) var start = 0.0
        private var frames = 0
        private var quiet = 0
        var duration: Double { Double(frames) / 16_000 }
        var ready: Bool { frames >= 16_000 * 14 || (frames >= 16_000 && quiet >= 8_000) }

        func needsRestart(_ packet: Packet) -> Bool {
            frames > 0 && abs(packet.time - (start + duration)) > 0.02
        }

        mutating func accept(_ packet: Packet) -> Bool {
            if frames == 0 {
                guard packet.samples.contains(where: { $0 != 0 }) else { return false }
                start = packet.time
            }
            frames += packet.samples.count
            quiet = packet.samples.allSatisfy { abs($0) < 0.003 } ? quiet + packet.samples.count : 0
            return true
        }
    }

    private func consume(_ packet: Packet) {
        guard !cancelled else { return }
        if finishing || window.needsRestart(packet) {
            // Never overlap recognition tasks or accumulate an unbounded PCM
            // backlog if the local speech service stops responding.
            guard pendingFrames + packet.samples.count <= 6 * 16_000, pending.count < 1_024 else {
                fail("Live transcription stopped because local speech recognition fell behind.")
                return
            }
            pending.append(packet)
            pendingFrames += packet.samples.count
            endUtterance()
            return
        }
        guard window.accept(packet) else { return }
        if request == nil { beginUtterance() }
        guard let request else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(packet.samples.count)),
              let channel = buffer.floatChannelData?[0] else {
            fail("Live transcription stopped because the audio buffer could not be created.")
            return
        }
        buffer.frameLength = buffer.frameCapacity
        packet.samples.withUnsafeBufferPointer { data in
            if let base = data.baseAddress { channel.update(from: base, count: data.count) }
        }
        request.append(buffer)
        if window.ready { endUtterance() }
    }

    static func localRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        return request
    }

    private func beginUtterance() {
        guard recognizer.supportsOnDeviceRecognition, recognizer.isAvailable,
              SFSpeechRecognizer.authorizationStatus() == .authorized else {
            fail("Live transcription stopped. On-device speech recognition is unavailable.")
            return
        }
        let request = Self.localRequest()
        self.request = request
        let token = generation
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            self?.worker.async { [weak self] in
                guard let self, self.generation == token else { return }
                if let error = error as NSError? {
                    // Speech may report no speech on quiet input. Resume at
                    // the next packet, keeping the original media time base.
                    if error.domain == "kAFAssistantErrorDomain", error.code == 1110 {
                        self.complete([])
                    } else {
                        self.fail("Live transcription stopped. On-device recognition failed (\(error.code)).")
                    }
                } else if let result, result.isFinal {
                    let words = result.bestTranscription.segments.map {
                        LocalTranscriber.Word(start: $0.timestamp, duration: $0.duration, text: $0.substring)
                    }
                    self.complete(LocalTranscriber.captions(words, offset: self.window.start, duration: self.window.duration))
                } else if let result {
                    let draft = result.bestTranscription.formattedString
                    DispatchQueue.main.async { [onDraft = self.onDraft] in onDraft(draft) }
                }
            }
        }
        flushIfIdle(token, duration: window.duration)
    }

    // Some apps stop producing audio packets entirely between utterances.
    // Waiting for an explicit run of zeroes could leave a draft unfinished
    // until someone starts talking again. Keep at most one check per task.
    private func flushIfIdle(_ token: Int, duration: Double) {
        worker.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.generation == token, !self.finishing else { return }
            if self.window.duration == duration {
                self.endUtterance()
            } else {
                self.flushIfIdle(token, duration: self.window.duration)
            }
        }
    }

    private func endUtterance() {
        guard !finishing, let request else { return }
        finishing = true
        request.endAudio()
        task?.finish()
        let token = generation
        worker.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.generation == token else { return }
            self.fail("Live transcription stopped. On-device recognition timed out.")
        }
    }

    private func complete(_ lines: [TranscriptLine]) {
        generation += 1
        task = nil
        request = nil
        window = Window()
        finishing = false
        DispatchQueue.main.async { [onLines, onDraft] in
            onDraft("")
            if !lines.isEmpty { onLines(lines) }
        }
        let buffered = pending
        pending = []
        pendingFrames = 0
        for packet in buffered { consume(packet) }
        if stopped {
            endUtterance()
            publishCompletionIfDrained()
        }
    }
}

/// Narrow boundary for testing delayed recognition without access to a mic,
/// audio stream, Speech permissions, or platform recognizer.
protocol LiveSpeechTask: AnyObject, Sendable {
    func feed(_ samples: [Float], at time: Double)
    func finish(_ completion: @escaping @MainActor () -> Void)
    func cancel()
}
extension LiveTranscriber: LiveSpeechTask {}
