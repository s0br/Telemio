import AVFoundation
import Speech

/// One instance per opted-in app audio stream. Only text and timing counters
/// leave this worker. No microphones, speaker assignments, file writes or
/// network fallback.
final class LiveTranscriber: @unchecked Sendable {
    enum Mode: String, Codable, CaseIterable, Sendable {
        case fast, balanced, accuracy
    }

    /// Aggregate counters and elapsed time only. A silent window may have zero
    /// final captions. Speech can finalize autonomously without an endAudio call.
    struct Metrics: Equatable, Sendable {
        let mode: Mode
        private(set) var completedWindows = 0
        private(set) var finalTurns = 0
        private(set) var lastAudioSeconds = 0.0
        private(set) var lastFinalizeMS: Double?
        private(set) var lastBacklogSeconds = 0.0

        mutating func record(audioSeconds: Double, turns: Int, backlogFrames: Int,
                             closed: UInt64?, completed: UInt64) {
            completedWindows += 1
            finalTurns += turns
            lastAudioSeconds = audioSeconds
            lastBacklogSeconds = Double(backlogFrames) / 16_000
            if let closed, completed >= closed {
                lastFinalizeMS = Double(completed - closed) / 1_000_000
            } else {
                lastFinalizeMS = nil
            }
        }
    }

    typealias Report = @MainActor (Metrics) -> Void
    typealias Lines = @MainActor ([TranscriptLine]) -> Void
    typealias Message = @MainActor (String) -> Void
    private let onLines: Lines
    private let onError: Message
    private let onDraft: Message
    private let onMetrics: Report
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
    private var window: Window
    private var metrics: Metrics
    private var closedAt: UInt64?
    private var lastAudioAt: UInt64 = 0
    private var pending: [Packet] = []
    private var pendingFrames = 0
    private var inputOrder = InputOrder()
    private var onFinished: (@MainActor () -> Void)?

    @MainActor
    static func start(mode: Mode = .balanced, onLines: @escaping Lines, onError: @escaping Message,
                      onDraft: @escaping Message = { _ in },
                      onMetrics: @escaping Report = { _ in }) async throws -> LiveTranscriber {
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
        return LiveTranscriber(recognizer, format, mode, onLines, onError, onDraft, onMetrics)
    }

    private init(_ recognizer: SFSpeechRecognizer, _ format: AVAudioFormat, _ mode: Mode,
                 _ onLines: @escaping Lines, _ onError: @escaping Message, _ onDraft: @escaping Message,
                 _ onMetrics: @escaping Report) {
        self.window = Window(mode: mode)
        self.metrics = Metrics(mode: mode)
        self.onMetrics = onMetrics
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

        /// Trusted slices of PCM already validated at capture admission.
        private init(slice: ArraySlice<Float>, at time: Double) {
            self.samples = Array(slice)
            self.time = time
        }

        func split(after count: Int) -> (Packet, Packet?) {
            guard count > 0, count < samples.count else { return (self, nil) }
            return (Packet(slice: samples.prefix(count), at: time),
                    Packet(slice: samples.dropFirst(count), at: time + Double(count) / 16_000))
        }
    }

    /// Use fixed 20 ms energy windows across arbitrary PCM packets. This only
    /// decides when to request a final transcript. It never labels words.
    struct Endpoint {
        private struct Config {
            // All boundaries except idle are counts of 20 ms windows.
            let minimum, silence, softCap, briefSilence, hardCap: Int
            let idle: Double
        }
        private let config: Config
        var idleSeconds: Double { config.idle }
        var limit: Int { config.hardCap * 320 }
        private(set) var frames = 0
        private var winSumSq = 0.0, noiseFloor = 0.002, speechRms = 0.0
        private var winCount = 0, voicedFrames = 0, silenceFrames = 0

        init(mode: Mode = .balanced) {
            config = switch mode {
            case .fast:
                Config(minimum: 25, silence: 15, softCap: 150, briefSilence: 6, hardCap: 250, idle: 0.4)
            case .balanced:
                Config(minimum: 38, silence: 20, softCap: 260, briefSilence: 8, hardCap: 400, idle: 0.6)
            case .accuracy:
                Config(minimum: 50, silence: 25, softCap: 700, briefSilence: 25, hardCap: 700, idle: 0.8)
            }
        }

        var ready: Bool {
            // Even low-level noise that never crosses the onset threshold
            // must not leave a recognition request open indefinitely.
            if frames >= limit { return true }
            let elapsed = frames / 320
            guard elapsed >= config.minimum, voicedFrames >= 4 else { return false }
            let lowLevel = speechRms < max(0.02, noiseFloor * 5)
            let normalHold = config.silence + (lowLevel ? 10 : 0)
            let briefHold = config.briefSilence + (lowLevel ? 4 : 0)
            guard silenceFrames >= normalHold ||
                  (elapsed >= config.softCap && silenceFrames >= briefHold) else { return false }
            // A new word may already be starting in the partial window.
            return winCount == 0 || winSumSq < Double(winCount) * threshold * threshold
        }

        mutating func append(_ samples: [Float]) {
            // Append the whole admitted packet, including any partial frame.
            // A pause inside a packet followed by speech is no longer a break.
            frames += samples.count
            for sample in samples {
                let x = Double(sample)
                winSumSq += x * x
                winCount += 1
                if winCount == 320 {
                    let rms = (winSumSq / 320).squareRoot()
                    winSumSq = 0
                    winCount = 0
                    processFrame(rms)
                }
            }
        }

        private var threshold: Double {
            // Bound ambient adaptation by the current phrase level so quiet
            // speakers can still trigger a break without being cut short.
            let stay = max(0.0025, noiseFloor * 1.6)
            let resume = max(0.005, noiseFloor * 2.8)
            return min(silenceFrames == 0 ? stay : resume, max(0.0001, speechRms * 0.08))
        }

        private mutating func processFrame(_ rms: Double) {
            if rms < threshold {
                if rms < noiseFloor {
                    noiseFloor = max(0.0005, noiseFloor * 0.88 + rms * 0.12)
                } else if silenceFrames >= 3 {
                    noiseFloor = min(0.05, noiseFloor * 0.985 + rms * 0.015)
                }
                silenceFrames += 1
                // Discard a short isolated click from the pause detector.
                // PCM stays intact and still goes through recognition.
                if voicedFrames < 4 && silenceFrames >= 10 {
                    voicedFrames = 0
                    speechRms = 0
                }
            } else {
                voicedFrames += 1
                silenceFrames = 0
                speechRms = speechRms == 0 ? rms : speechRms * 0.88 + rms * 0.12
            }
        }
    }

    /// Timings are relative to the first app-audio packet for each request.
    /// Restart at discontinuities so dropped audio never compresses the clock.
    struct Window {
        private(set) var start = 0.0
        private var endpoint: Endpoint
        init(mode: Mode = .balanced) { endpoint = Endpoint(mode: mode) }
        var duration: Double { Double(endpoint.frames) / 16_000 }
        var ready: Bool { endpoint.ready }
        var idleSeconds: Double { endpoint.idleSeconds }

        func idleRemaining(last: UInt64, now: UInt64) -> Double {
            guard now >= last else { return idleSeconds }
            return max(0, idleSeconds - Double(now - last) / 1_000_000_000)
        }

        func partition(_ packet: Packet) -> (Packet, Packet?) {
            packet.split(after: endpoint.limit - endpoint.frames)
        }

        func needsRestart(_ packet: Packet) -> Bool {
            endpoint.frames > 0 && abs(packet.time - (start + duration)) > 0.02
        }

        mutating func accept(_ packet: Packet) -> Bool {
            if endpoint.frames == 0 {
                guard packet.samples.contains(where: { $0 != 0 }) else { return false }
                start = packet.time
            }
            endpoint.append(packet.samples)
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
        let (packet, suffix) = window.partition(packet)
        guard window.accept(packet) else { return }
        lastAudioAt = DispatchTime.now().uptimeNanoseconds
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
        // A large packet can straddle the cap. Its suffix takes the same
        // bounded handoff path as the next packet without losing any PCM.
        if let suffix { consume(suffix) }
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
                let received = DispatchTime.now().uptimeNanoseconds
                if let error = error as NSError? {
                    // Speech may report no speech on quiet input. Resume at
                    // the next packet, keeping the original media time base.
                    if error.domain == "kAFAssistantErrorDomain", error.code == 1110 {
                        self.complete([], received: received)
                    } else {
                        self.fail("Live transcription stopped. On-device recognition failed (\(error.code)).")
                    }
                } else if let result, result.isFinal {
                    let words = result.bestTranscription.segments.map {
                        LocalTranscriber.Word(start: $0.timestamp, duration: $0.duration, text: $0.substring)
                    }
                    let lines = LocalTranscriber.captions(words, offset: self.window.start, duration: self.window.duration)
                    self.complete(lines, received: received)
                } else if let result {
                    let draft = result.bestTranscription.formattedString
                    DispatchQueue.main.async { [onDraft = self.onDraft] in onDraft(draft) }
                }
            }
        }
        flushIfIdle(token, after: window.idleSeconds)
    }

    // Some apps stop producing audio packets entirely between utterances.
    // Waiting for an explicit run of zeroes could leave a draft unfinished
    // until someone starts talking again. Keep at most one check per task.
    private func flushIfIdle(_ token: Int, after delay: Double) {
        worker.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == token, !self.finishing else { return }
            let remaining = self.window.idleRemaining(last: self.lastAudioAt,
                                                      now: DispatchTime.now().uptimeNanoseconds)
            if remaining <= 0 {
                self.endUtterance()
            } else {
                self.flushIfIdle(token, after: remaining)
            }
        }
    }

    private func endUtterance() {
        guard !finishing, let request else { return }
        finishing = true
        closedAt = DispatchTime.now().uptimeNanoseconds
        request.endAudio()
        task?.finish()
        let token = generation
        worker.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.generation == token else { return }
            self.fail("Live transcription stopped. On-device recognition timed out.")
        }
    }

    private func complete(_ lines: [TranscriptLine], received: UInt64) {
        generation += 1
        task = nil
        request = nil
        metrics.record(audioSeconds: window.duration, turns: lines.count, backlogFrames: pendingFrames,
                       closed: closedAt, completed: received)
        closedAt = nil
        window = Window(mode: metrics.mode)
        finishing = false
        DispatchQueue.main.async { [onLines, onDraft, onMetrics, snapshot = metrics] in
            onDraft("")
            if !lines.isEmpty { onLines(lines) }
            onMetrics(snapshot)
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
