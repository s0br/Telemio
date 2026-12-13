import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

enum DeskSheet: String, Identifiable {
    case sources, live, transcript, notebook, history, compare, moments, assistant, sequences, voices, replay
    var id: String { rawValue }
}

@MainActor
final class Session: ObservableObject {
    enum Mode { case idle, recording, live }
    @Published private(set) var mode = Mode.idle
    @Published private(set) var title = ""
    @Published var sheet: DeskSheet?
    @Published var message = ""
    @Published var status = ""
    @Published var busy = false
    @Published var analyzing = false
    @Published var showHUD = true
    @Published var showDetails = true
    @Published var selected: Int?
    @Published private(set) var time = 0.0
    @Published var duration = 0.0
    @Published var aspect: CGFloat = 16/9
    @Published var playing = false
    @Published var speed: Float = 1
    @Published private var track = CaptionTrack([])
    var lines: [TranscriptLine] {
        get { track.ordered }
        set { track = CaptionTrack(newValue) }
    }
    @Published var liveEnded = false
    @Published var reviewToEdit: Review?
    private var mailbox = LiveMailbox()
    private var draftTime: Double?
    private var quoteTime: Double?
    private var reviewDraft: TranscriptLine?
    private var conversion: Task<Void, Never>?
    @Published private(set) var converting = false
    private var lastGeometry = 0.0
    private var coachingTask: Task<Void, Never>?
    private var coachingRevision = UUID()
    @Published var trace: [AnalysisFrame] = []
    @Published var events: [MotionEvent] = []
    @Published var through: Double = 0
    @Published var goal = MeetingCoach.goals[0] { didSet { updateCoach(force: true) } }
    // Remains a local preference across sources. Disable for personal footage.
    @Published var goalsEnabled = true {
        didSet {
            guard oldValue != goalsEnabled else { return }
            if goalsEnabled {
                updateCoach(force: true)
            } else {
                coachingTask?.cancel()
                coachingRevision = UUID()
                coach = CoachSnapshot()
                endCoach = CoachSnapshot()
                showSetup = false
            }
        }
    }
    @Published var buyers: Set<String> = [] { didSet { updateCoach(force: true) } }
    @Published var salesOutcome: SalesOutcome = .unknown
    @Published var decision = SalesCommitment() {
        didSet {
            if decision.verified && !oldValue.verified { checkedAgainst = decisionContext }
            if !decision.verified { checkedAgainst = nil }
        }
    }
    @Published var removeSavedDecision = false
    private var seededDecision = SalesCommitment()
    private struct DecisionContext: Equatable {
        var goal: String
        var suggestion: SalesCommitment?
        var unmatched: [SalesAnchor]
    }
    private var checkedAgainst: DecisionContext?
    private var decisionContext: DecisionContext {
        DecisionContext(goal: goal, suggestion: reviewedSnapshot.commitment,
                        unmatched: decision.evidence.filter { $0.resolve(in: lines) == nil })
    }
    var decisionNeedsReview: Bool {
        guard goalsEnabled, decision.verified, !removeSavedDecision else { return false }
        let context = decisionContext
        if let checkedAgainst { return checkedAgainst != context }
        // A reopened review has no transcript until one is attached.
        if !lines.isEmpty && !context.unmatched.isEmpty { return true }
        guard let current = context.suggestion else { return false }
        return current.stage != decision.stage || current.evidence != decision.evidence
    }
    func keepDecision() {
        checkedAgainst = decisionContext
        decision.verified = true
    }
    func useSuggestion(_ suggestion: SalesCommitment) {
        removeSavedDecision = false
        seededDecision = suggestion
        decision = suggestion
    }
    @Published var rollingReplay: RollingReplay?
    @Published var deliveryTiming = ""
    var activeReview: Review? { history.first { $0.id == sourceID } }
    var reviewedSnapshot: CoachSnapshot { mode == .live ? coach : endCoach }
    var goalReport: String { MeetingCoach.learning(reviews: history) }
    var currentGoalMarkers: [Milestone] { goalsEnabled ? coach.milestones : [] }
    private(set) var assistantVoice: [VoicePoint] = []
    private(set) var assistantEvents: [MotionEvent] = []
    private(set) var assistantMarkers: [Milestone] = []
    // A decoded still is used only for explicit snapshot exports.
    var exportImage: CGImage?
    @Published var me = "" { didSet { updateCoach(force: true) } }
    @Published var sellers: Set<String> = [] { didSet { updateCoach(force: true) } }
    @Published var coach = CoachSnapshot()
    @Published var endCoach = CoachSnapshot()
    @Published var history: [Review] = []
    @Published var note = ""
    @Published var agreed: Bool?
    @Published var windows: [CaptureWindow] = []
    @Published var meetings: [MeetingSummary] = []
    @Published var endpoint = "http://127.0.0.1:8797"
    @Published var transcribeApp = false
    @Published var speechDraft = ""
    private var liveSpeech: LiveTranscriber?
    private var liveShoulders = ShoulderHistory()
    @Published var recognizeCaptions = false
    @Published var proposedCaption = ""
    @Published var quote = "" { didSet { if quote.isEmpty { quoteTime = nil; reviewDraft = nil } } }
    @Published var isBuyer = true
    @Published var showEvents = false
    @Published var showSetup = false
    @Published var compareImages: [CGImage] = []
    @Published var compareError = ""
    @Published var compareTimes: [Double] = []
    @Published var liveImage: CGImage?
    @Published var liveOverlayEnabled = true
    private(set) var assistantLines: [TranscriptLine] = []
    private(set) var assistantTime = 0.0
    @Published var marks: [MomentMark] = []
    @Published var appAudio = false
    @Published var micAudio = false
    @Published var postureEnabled = false
    @Published var voice = VoiceTrace()
    @Published var microphone = VoiceTrace()
    @Published var voiceStatus = ""
    @Published var transcribing = false
    @Published var showSignals = true
    private(set) var performance = LivePerformance()
    private var liveVoice = LiveVoiceInbox()
    private var liveMic = LiveVoiceInbox()
    private var voiceTask: Task<Void, Never>?
    private var transcriptionTask: Task<Void, Never>?
    private var transcriptionID = UUID()
    private var scanRevision = UUID()

    let player = AVPlayer()
    let capture = LiveSource()
    private var source: Recording?
    private var sourceID: String?
    private var fileFrames: [AnalysisFrame] = []
    private var seeks = SeekQueue()
    private var analysisTask: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var comparison: Task<Void, Never>?
    private var chooserTask: Task<Void, Never>?
    private var observation: Any?
    private var playerFailure: NSKeyValueObservation?
    private var timer: Timer?
    private var overlay: OverlayPanel?
    private var selectedWindow: CaptureWindow?
    private var generation = UUID()
    private var lastLineCount = -1
    private var captionsRevised = false
    private let store: ReviewStore
    private var frameCount = 0
    private var maxFaces = 0
    private(set) var boxesOnly = false
    private var playbackEnd: NSObjectProtocol?
    private var previousCapture: CFTimeInterval = 0
    private var loadedFrom: String?
    private var connectionID = UUID()

    var speakers: [String] {
        Array(Set(lines.map(\.speaker).filter { !$0.isEmpty })).sorted()
    }
    var caption: TranscriptLine? {
        track.active(at: time)
    }
    var currentFrame: AnalysisFrame? { trace.last }
    var shoulderRate: Double? {
        guard postureEnabled, let selected, currentFrame != nil else { return nil }
        return mode == .live ? liveShoulders.rate(for: selected, at: time)
                             : ShoulderHistory.rate(in: fileFrames, for: selected, at: time)
    }
    var filtered: [MotionEvent] {
        guard let selected else { return events }
        return events.filter { $0.track == selected }
    }
    var learning: String {
        MeetingCoach.learning(samples: history.compactMap { r in
            guard let label = r.agreed, !r.milestones.isEmpty else { return nil }
            return (r.milestones, label)
        })
    }

    init(readHistory: Bool = true, store: ReviewStore = ReviewStore()) {
        self.store = store
        player.actionAtItemEnd = .pause
        observation = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60),
                                                     queue: .main) { [weak self] tick in
            MainActor.assumeIsolated {
                guard let self, self.mode == .recording, self.seeks.active == nil,
                      let item = self.player.currentItem, tick.seconds.isFinite else { return }
                self.position(item.currentTime().seconds)
            }
        }
        playbackEnd = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                              object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let item = n.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.playing = false
                self.position(self.duration)
            }
        }
        if readHistory { reloadHistory() }
    }

    func reloadHistory() {
        do { history = try store.history() }
        catch { message = "Review history could not be read. " + error.localizedDescription }
    }

    func disconnect() {
        cancelConversion()
        rollingReplay?.stop()
        rollingReplay = nil
        generation = UUID()
        coachingTask?.cancel()
        coachingRevision = UUID()
        analysisTask?.cancel()
        voiceTask?.cancel()
        cancelTranscription()
        liveSpeech?.cancel()
        liveSpeech = nil
        speechDraft = ""
        liveShoulders = ShoulderHistory()
        loading?.cancel()
        comparison?.cancel()
        timer?.invalidate()
        timer = nil
        overlay?.hide()
        overlay = nil
        playerFailure = nil
        player.pause()
        seeks = SeekQueue()
        player.currentItem?.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        if let source { MeetingsClient.cleanup(source) }
        source = nil
        selectedWindow = nil
        liveImage = nil
        sourceID = nil
        if mode == .live && !liveEnded {
            let capture = self.capture
            Task { await capture.stop() }
        }
    }

    func shutdown() {
        disconnect()
        chooserTask?.cancel()
        if let observation { player.removeTimeObserver(observation) }
        if let playbackEnd { NotificationCenter.default.removeObserver(playbackEnd) }
        observation = nil
        playbackEnd = nil
    }

    private func reset(_ mode: Mode, title: String) {
        disconnect()
        liveEnded = false
        mailbox = LiveMailbox()
        liveVoice = LiveVoiceInbox()
        liveMic = LiveVoiceInbox()
        voice = VoiceTrace()
        microphone = VoiceTrace()
        voiceStatus = ""
        performance = LivePerformance()
        assistantLines = []
        deliveryTiming = ""
        exportImage = nil
        assistantVoice = []
        assistantEvents = []
        assistantMarkers = []
        salesOutcome = .unknown
        decision = SalesCommitment()
        seededDecision = SalesCommitment()
        removeSavedDecision = false
        marks = []
        previousCapture = 0
        boxesOnly = false
        showSetup = false
        draftTime = nil
        quoteTime = nil
        self.mode = mode
        self.title = title
        self.sheet = nil
        playing = false
        busy = false
        analyzing = false
        status = ""
        message = ""
        trace = []
        fileFrames = []
        lines = []
        captionsRevised = false
        events = []
        selected = nil
        goal = MeetingCoach.goals[0]
        buyers = []
        me = ""
        sellers = []
        quote = ""
        proposedCaption = ""
        time = 0
        duration = 0
        speed = 1
        aspect = 16/9
        through = 0
        frameCount = 0
        maxFaces = 0
        agreed = nil
        note = ""
        compareImages = []
        compareTimes = []
        updateCoach(force: true)
    }

    private func recordingTrace(at time: Double) -> [AnalysisFrame] {
        guard seeks.active == nil, !analyzing || time <= through else { return [] }
        return fileFrames.nearby(at: time)
    }

    private func position(_ seconds: Double) {
        guard seconds.isFinite else { return }
        time = min(duration, max(seconds, 0))
        trace = recordingTrace(at: time)
        updateCoach()
    }

    private func updateCoach(force: Bool = false) {
        guard goalsEnabled else { return }
        let count = track.completed(at: time)
        guard force || lastLineCount != count else { return }
        lastLineCount = count
        coachingTask?.cancel()
        coachingRevision = UUID()
        let revision = coachingRevision
        let input = lines, target = goal, speaker = me, team = sellers, clients = buyers
        let instant = time, until = duration
        let live = mode == .live
        let needEnd = force || endCoach.status == "Updating evidence"
        let calculate: @Sendable (Double) -> CoachSnapshot = { position in
            var value = MeetingCoach.snapshot(lines: input, at: position, goal: target,
                                              mySpeaker: speaker, sellers: team, buyers: clients)
            if live { value.talkShare = nil }
            if !live && value.status == "Choose the seller side"
                && !input.contains(where: { !$0.speaker.isEmpty && $0.end <= position }) {
                value.status = "Label the speakers"
                value.prompt = "Open Voice to group speakers or edit names in Transcript."
            }
            return value
        }
        if input.count < 100 {
            coach = calculate(instant)
            if needEnd { endCoach = calculate(until) }
        } else {
            if needEnd { endCoach = CoachSnapshot(status: "Updating evidence") }
            coach = CoachSnapshot(status: "Updating evidence")
            coachingTask = Task.detached(priority: .userInitiated) { [weak self] in
                let current = calculate(instant)
                guard !Task.isCancelled else { return }
                let complete = needEnd ? calculate(until) : nil
                guard !Task.isCancelled else { return }
                await self?.applyCoach(revision, current, complete)
            }
        }
    }

    private func applyCoach(_ id: UUID, _ current: CoachSnapshot, _ complete: CoachSnapshot?) {
        guard id == coachingRevision else { return }
        coach = current
        if let complete { endCoach = complete }
    }

    func closeSource() {
        guard mode != .live || liveEnded else { return }
        reset(.idle, title: "")
        appAudio = false
        micAudio = false
        recognizeCaptions = false
        transcribeApp = false
        postureEnabled = false
    }

    private func startTicker() {
        let timer = Timer(timeInterval: 1/30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let now = CACurrentMediaTime()
        if mode == .live, let selectedWindow, let overlay {
            if let clock = capture.elapsed(), clock > time {
                time = clock
                duration = clock
            }
            let app = liveVoice.drain(), mic = liveMic.drain()
            if !app.isEmpty { voice.append(app, live: true) }
            if !mic.isEmpty { microphone.append(mic, live: true) }
            if let fresh = mailbox.take(), capture.canDisplay(fresh.packet.frame.time) {
                if let image = fresh.preview { liveImage = image }
                receive(fresh)
            } else if previousCapture > 0, now - previousCapture >= 1.5 || !capture.canDisplay(trace.last?.time ?? -1) {
                previousCapture = 0
                // An idle or minimized source can stop sending complete video.
                // Do not keep presenting the last measured face as a live sample.
                if !trace.isEmpty { trace = [] }
                if liveImage != nil { liveImage = nil }
                if !proposedCaption.isEmpty { proposedCaption = ""; draftTime = nil }
                if status != "Waiting for fresh video" { status = "Waiting for fresh video" }
            }
            guard now - lastGeometry > 0.08 else { return }
            lastGeometry = now
            if liveOverlayEnabled, previousCapture > 0, let rect = capture.uncoveredFrame(selectedWindow),
               now - previousCapture < 1.5,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == selectedWindow.ownerPID {
                overlay.follow(rect)
            } else { overlay.hide() }
        }
    }

    func pause() {
        playing = false
        player.pause()
    }

    func togglePlayback() {
        guard mode == .recording, duration > 0 else { return }
        if playing { pause(); return }
        if time >= duration - 0.001 { seek(0) }
        playing = true
        if mode == .recording { player.playImmediately(atRate: speed) }
    }

    func seek(_ value: Double) {
        guard mode == .recording, value.isFinite else { return }
        let target = min(duration, max(0, value))
        guard let item = player.currentItem else { position(target); return }
        if let start = seeks.request(target) {
            trace = []
            submitSeek(start, item: item)
        }
    }

    private func submitSeek(_ seconds: Double, item: AVPlayerItem) {
        let token = generation
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 60000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, token == self.generation, item === self.player.currentItem else { return }
                if let next = self.seeks.finish() {
                    self.submitSeek(next, item: item)
                } else {
                    self.position(item.currentTime().seconds)
                }
            }
        }
    }

    func step(_ count: Int) {
        guard seeks.active == nil else { return }
        pause()
        player.currentItem?.step(byCount: count)
    }

    func setSpeed(_ value: Float) {
        speed = value
        if playing, mode == .recording { player.rate = value }
    }

    /// A read-only export of an actual decoded frame and the same analysis
    /// streams as playback. No history or player state is loaded for exports.
    func prepareExport(_ url: URL, at instant: Double, captions: URL? = nil) async throws {
        let still = try await FrameExport.read(url, at: instant)
        let result = try await Task.detached {
            var frames = [AnalysisFrame](), markers = [MotionEvent]()
            var audio = VoiceTrace()
            var count = 0, peak = 0, duration = 0.0, boxes = false
            try await Analyzer.scan(url, through: still.time) { batch in
                // Only the immediate history can contribute to the still HUD.
                frames.append(contentsOf: batch.frames.filter { $0.time >= still.time - 25 })
                markers.append(contentsOf: batch.events)
                duration = batch.duration
                count += batch.count
                peak = max(peak, batch.maxFaces)
                boxes = boxes || batch.boxesOnly
            }
            var audioStatus = "Audio track 1"
            do { try await VoiceScan.run(url) { audio.append($0) } }
            catch { audioStatus = error.localizedDescription }
            return (frames, markers, audio, audioStatus, count, peak, duration, boxes)
        }.value
        reset(.recording, title: url.deletingPathExtension().lastPathComponent)
        exportImage = still.image
        aspect = CGFloat(still.image.width) / CGFloat(still.image.height)
        fileFrames = result.0
        events = result.1
        voice = result.2
        voiceStatus = result.3
        duration = result.6
        boxesOnly = result.7
        through = still.time
        status = "\(result.4) frames to playhead  ·  peak faces \(result.5)" + (boxesOnly ? "  ·  Boxes only" : "")
        if let captions { lines = try TranscriptParser.parse(captions) }
        position(still.time)
        updateCoach(force: true)
        await coachingTask?.value
    }

    func openMovie() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .quickTimeMovie, .mpeg4Movie]
            + [UTType(filenameExtension: "webm")].compactMap { $0 }
        if panel.runModal() == .OK, let url = panel.url { openSource(url) }
    }

    func cancelConversion() {
        conversion?.cancel()
        conversion = nil
        converting = false
    }

    func openSource(_ movie: URL, captions: URL? = nil) {
        guard mode != .live, movie.isFileURL else { return }
        if movie.pathExtension.lowercased() != "webm" {
            load(.local(movie))
            if let captions { self.captions(captions, openSetup: false) }
            return
        }
        let save = NSSavePanel()
        save.title = "Create a playback copy"
        save.message = "Choose a new MP4 file. FFmpeg converts the recording locally and leaves the WebM untouched."
        save.allowedContentTypes = [.mpeg4Movie]
        save.nameFieldStringValue = movie.deletingPathExtension().lastPathComponent + ".mp4"
        guard save.runModal() == .OK, let output = save.url else { return }
        pause()
        cancelConversion()
        message = ""
        converting = true
        conversion = Task { [weak self] in
            do {
                try await WebMImport.convert(movie, to: output)
                try Task.checkCancellation()
                guard let self else { return }
                self.conversion = nil
                self.converting = false
                self.openSource(output, captions: captions)
            } catch {
                guard !Task.isCancelled else { return }
                self?.converting = false
                self?.conversion = nil
                self?.message = error.localizedDescription
            }
        }
    }

    func load(_ recording: Recording) {
        let chosenGoal = goal
        reset(.recording, title: recording.title)
        goal = chosenGoal
        showEvents = false
        showHUD = true
        showSignals = true
        postureEnabled = false
        source = recording
        sourceID = recording.sourceID
        lines = recording.transcript.sorted { $0.end < $1.end }
        status = "Opening recording"
        if let saved = history.first(where: { $0.id == sourceID }) {
            marks = saved.bookmarks ?? []
            note = saved.notes
            agreed = saved.agreed
            salesOutcome = saved.salesOutcome
            decision = saved.commitment ?? SalesCommitment()
            checkedAgainst = nil
            if !saved.goal.isEmpty { goal = saved.goal }
        }
        let token = generation
        let asset = AVURLAsset(url: recording.url)
        loading = Task { [weak self] in
            do {
                guard let video = try await asset.loadTracks(withMediaType: .video).first else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let transform = try await video.load(.preferredTransform)
                let size = try await video.load(.naturalSize).applying(transform)
                let total = try await asset.load(.duration).seconds
                guard total.isFinite && total > 0 && size.height != 0 else { throw CocoaError(.fileReadCorruptFile) }
                guard let self, token == self.generation else { return }
                self.duration = total
                self.aspect = abs(size.width / size.height)
                let item = AVPlayerItem(asset: asset)
                self.playerFailure = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                    if item.status == .failed {
                        let detail = item.error?.localizedDescription ?? "This video cannot play."
                        DispatchQueue.main.async {
                            guard let self, self.generation == token else { return }
                            self.pause()
                            self.message = detail
                        }
                    }
                }
                self.player.replaceCurrentItem(with: item)
                self.updateCoach(force: true)
                if let saved = self.history.first(where: { $0.id == self.sourceID }) { self.seek(saved.lastPlayed) }
                self.analyze(recording.url, id: token)
                self.scanAudio(recording.url, id: token)
            } catch {
                guard let self, token == self.generation else { return }
                self.closeSource()
                self.message = "Could not open that recording. " + error.localizedDescription
            }
        }
    }

    func togglePosture(_ enabled: Bool) {
        guard mode == .recording, postureEnabled != enabled else { return }
        postureEnabled = enabled
        if enabled { showHUD = true; showDetails = true; showEvents = true; showSignals = true }
        if let source, duration > 0 {
            analyze(source.url, id: generation)
        }
    }

    private func analyze(_ url: URL, id: UUID) {
        analysisTask?.cancel()
        scanRevision = UUID()
        let version = scanRevision
        let includePosture = postureEnabled
        fileFrames = []
        frameCount = 0
        maxFaces = 0
        through = 0
        trace = []
        events = []
        selected = nil
        analyzing = true
        status = "Scanning"
        boxesOnly = false
        analysisTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                // Recording analysis can wait for the main queue. Live capture
                // uses its own nonblocking mailbox instead.
                let slots = DispatchSemaphore(value: 2)
                try await Analyzer.scan(url, includePosture: includePosture) { batch in
                    slots.wait()
                    DispatchQueue.main.async { [weak self] in
                        defer { slots.signal() }
                        guard let self, self.generation == id, self.scanRevision == version else { return }
                        self.fileFrames.append(contentsOf: batch.frames)
                        self.events += batch.events
                        self.frameCount += batch.count
                        self.boxesOnly = self.boxesOnly || batch.boxesOnly
                        self.maxFaces = max(self.maxFaces, batch.maxFaces)
                        self.through = batch.through
                        self.trace = self.recordingTrace(at: self.time)
                        self.status = "Scanning \(Int(min(1, self.through / self.duration) * 100))%  ·  peak faces \(self.maxFaces)"
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == id, self.scanRevision == version else { return }
                    self.analyzing = false
                    self.trace = self.recordingTrace(at: self.time)
                    self.status = "\(self.frameCount) frames  ·  peak faces \(self.maxFaces)" + (self.boxesOnly ? "  ·  Boxes only" : "")
                }
            } catch {
                let description = error.localizedDescription
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == id, self.scanRevision == version else { return }
                    self.analyzing = false
                    self.status = "Video analysis unavailable"
                    self.message = "Tracking stopped. \(description) You can still use playback and captions."
                }
            }
        }
    }

    private func scanAudio(_ url: URL, id: UUID) {
        voiceStatus = "Scanning audio…"
        voiceTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try await VoiceScan.run(url) { points in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == id else { return }
                        self.voice.append(points)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == id else { return }
                    self.voiceStatus = self.voice.points.isEmpty ? "Audio too short" : "Audio track 1"
                }
            } catch {
                let detail = error.localizedDescription
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == id else { return }
                    self.voiceStatus = detail
                }
            }
        }
    }

    func cancelTranscription() {
        transcriptionID = UUID()
        transcriptionTask?.cancel()
        transcriptionTask = nil
        transcribing = false
    }

    func transcribe() {
        guard mode == .recording, let url = source?.url, !transcribing, lines.isEmpty else { return }
        let id = transcriptionID
        transcribing = true
        transcriptionTask = Task { [weak self] in
            do {
                let result = try await LocalTranscriber.transcribe(url)
                guard let self, self.transcriptionID == id, !Task.isCancelled else { return }
                self.transcribing = false
                self.lines = result
                self.captionsRevised = false
                self.updateCoach(force: true)
                self.message = result.isEmpty ? "No speech found." : "On-device transcript ready. Speakers are unassigned."
            } catch {
                guard let self, self.transcriptionID == id, !Task.isCancelled else { return }
                self.transcribing = false
                self.message = error.localizedDescription
            }
        }
    }

    func applySpeakerLabels(_ revised: [TranscriptLine]) {
        guard mode == .recording, revised.count == lines.count,
              zip(revised, lines).allSatisfy({ new, old in
                  new.start == old.start && new.end == old.end && new.text == old.text &&
                  (new.speaker == old.speaker || old.speaker.isEmpty)
              }) else {
            message = "The transcript changed. Refresh voice analysis before applying labels."
            return
        }
        guard revised != lines else { return }
        lines = revised
        updateCoach(force: true)
        message = goalsEnabled ? "Labels applied. Choose the speaker roles under Goal." : "Labels applied."
    }

    func setCaption(at index: Int, speaker: String, text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode == .recording || liveEnded, lines.indices.contains(index), !value.isEmpty else { return }
        let original = lines[index]
        let name = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        captionsRevised = true
        lines[index] = TranscriptLine(start: original.start, end: original.end, speaker: name, text: value)
        if name != original.speaker {
            me = ""
            sellers = []
            buyers = []
            message = "Speaker changed. Check the roles under Goal."
        }
        updateCoach(force: true)
    }

    func bookmark() {
        guard mode != .idle, time.isFinite, time >= 0 else { return }
        marks.append(MomentMark(time: time, label: "Bookmark " + HUDTime.clock(time)))
    }

    func exportTranscript() {
        guard mode == .recording || liveEnded, !lines.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Transcript.json"
        panel.message = "Save a plain-text copy of all captions, speaker labels and timestamps."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try TranscriptParser.export(lines).write(to: url, options: .atomic) }
        catch { message = "Could not export the transcript. " + error.localizedDescription }
    }

    func captions(_ input: URL? = nil, openSetup: Bool = true) {
        guard mode == .recording else { return }
        let panel = NSOpenPanel()
        panel.title = "Open timed transcript"
        panel.allowedContentTypes = ["vtt", "srt", "json"].compactMap { UTType(filenameExtension: $0) }
        let url = input ?? (panel.runModal() == .OK ? panel.url : nil)
        guard let url else { return }
        do {
            let parsed = try TranscriptParser.parse(url)
            guard !parsed.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            cancelTranscription()
            captionsRevised = false
            lines = parsed.sorted { $0.end < $1.end }
            me = ""
            sellers = []
            buyers = []
            updateCoach(force: true)
            if openSetup && goalsEnabled { showSetup = true }
        } catch { message = "Could not import the transcript. " + error.localizedDescription }
    }

    func compare() {
        guard mode == .recording else { return }
        pause()
        comparison?.cancel()
        let previous = max(0, time - 1)
        compareTimes = [previous, time].map { comparisonFrame($0)?.time ?? $0 }
        compareError = ""
        compareImages = []
        sheet = .compare
        guard let asset = player.currentItem?.asset, duration > 0 else {
            compareError = "No decoded frames are available."
            return
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1400, height: 1000)
        generator.requestedTimeToleranceAfter = .zero
        generator.requestedTimeToleranceBefore = .zero
        let times = compareTimes
        comparison = Task {
            do {
                for moment in times {
                    let image = try await generator.image(at: CMTime(seconds: moment, preferredTimescale: 60000))
                    try Task.checkCancellation()
                    let actual = image.actualTime.seconds
                    guard actual.isFinite, actual >= 0 else { throw FrameExport.Failure.missing }
                    compareTimes[compareImages.count] = actual
                    compareImages.append(image.image)
                }
            } catch {
                if !Task.isCancelled { compareError = error.localizedDescription }
            }
        }
    }

    func comparisonFrame(_ t: Double) -> AnalysisFrame? { recordingTrace(at: t).last }

    func choose(_ choice: DeskSheet) {
        message = ""
        if mode == .recording { pause() }
        if choice == .notebook && goalsEnabled && !decision.verified && decision == seededDecision && !removeSavedDecision {
            useSuggestion(reviewedSnapshot.commitment ?? SalesCommitment())
        }
        if choice == .assistant {
            assistantVoice = voice.points
            assistantEvents = events
            assistantMarkers = currentGoalMarkers
            assistantTime = time
            assistantLines = lines.filter { $0.end <= time }
        }
        if choice == .live {
            appAudio = false
            micAudio = false
            recognizeCaptions = false
            transcribeApp = false
        }
        if choice == .history { reloadHistory(); reviewToEdit = nil }
        sheet = choice
        if choice == .sources || choice == .live { refresh(choice) }
    }

    func dismiss() {
        assistantVoice = []
        assistantEvents = []
        assistantMarkers = []
        sheet = nil
        assistantLines = []
        busy = false
        connectionID = UUID()
        chooserTask?.cancel()
    }

    func refresh(_ choice: DeskSheet, id: String? = nil) {
        chooserTask?.cancel()
        busy = true
        message = ""
        let request = UUID()
        connectionID = request
        let address = endpoint
        if choice == .sources && id == nil { meetings = []; loadedFrom = nil }
        if choice == .live { windows = [] }
        chooserTask = Task {
            defer { if request == connectionID { busy = false } }
            do {
                if choice == .sources {
                    let client = MeetingsClient(baseURL: address)
                    if let id {
                        guard address == loadedFrom else { throw MeetingsClient.Failure.address }
                        let recording = try await client.recording(id: id)
                        guard connectionID == request, sheet == choice, !Task.isCancelled else {
                            MeetingsClient.cleanup(recording)
                            return
                        }
                        load(recording)
                    } else {
                        let result = try await client.list()
                        try Task.checkCancellation()
                        meetings = result
                        loadedFrom = address
                    }
                } else {
                    let result = try await capture.windows()
                    try Task.checkCancellation()
                    windows = result
                }
            } catch { if request == connectionID { message = error.localizedDescription } }
        }
    }

    func save() {
        guard mode != .idle, let sourceID else { return }
        guard coach.status != "Updating evidence" && endCoach.status != "Updating evidence" else {
            message = "Please wait until the transcript review finishes."
            return
        }
        guard !decisionNeedsReview else {
            message = "The evidence changed. Check the next step before saving."
            return
        }
        let final = mode == .live ? coach : endCoach
        let saved = history.first { $0.id == sourceID }
        // Reopening a recording restores notes, but no speaker assignments.
        // A notes-only save must not erase previously reviewed evidence.
        // Only an explicit caption correction can invalidate markers while roles
        // are unmapped. Reattaching a sidecar or generating labels is not an edit.
        let mapped = (!me.isEmpty || !sellers.isEmpty) && !buyers.isEmpty && final.hasCounterparty
        let preserve = !goalsEnabled || (!captionsRevised && !mapped)
        let markers = preserve ? (saved?.milestones ?? []) : final.milestones
        var review = Review(sourceID: sourceID, title: title, goal: goalsEnabled ? goal : (saved?.goal ?? ""), notes: note, lastPlayed: time,
                            milestones: markers, agreed: goalsEnabled ? agreed : saved?.agreed, bookmarks: marks.isEmpty ? nil : marks)
        review.outcome = saved?.outcome ?? ""
        review.commitment = saved?.commitment
        if goalsEnabled {
            review.salesOutcome = salesOutcome
            if removeSavedDecision { review.commitment = nil }
            else if decision.verified { review.commitment = decision }
        }
        persist(review, close: true)
    }

    func persist(_ review: Review, close: Bool = false) {
        do {
            try store.save(review)
            if sourceID == review.id {
                salesOutcome = review.salesOutcome
                decision = review.commitment ?? SalesCommitment()
                if decision.verified { checkedAgainst = decisionContext }
                seededDecision = SalesCommitment()
                removeSavedDecision = false
                agreed = review.agreed
                note = review.notes
            }
            reviewToEdit = nil
            reloadHistory()
            if close { dismiss() }
        } catch { message = error.localizedDescription }
    }

    func deleteReview(_ id: String) {
        do { try store.delete(id: id); reloadHistory() }
        catch { message = error.localizedDescription }
    }

    func beginLiveReview(title: String) {
        let chosenGoal = goal
        reset(.live, title: title)
        goal = chosenGoal
        sourceID = "live:" + generation.uuidString
        me = "Me"
        buyers = ["Buyer"]
        showHUD = true
        showEvents = false
        showSignals = true
        duration = 0
        liveOverlayEnabled = true
        status = "Starting live capture"
    }

    func start(_ window: CaptureWindow, includePosture: Bool = false, wantsReplay: Bool = false) {
        beginLiveReview(title: window.title)
        postureEnabled = includePosture
        let token = generation
        selectedWindow = window
        let processor = Analyzer(readCaptions: recognizeCaptions, includePosture: postureEnabled)
        let wantsSpeech = appAudio && transcribeApp
        let wantsAudio = appAudio
        let voiceInbox = liveVoice
        let liveID = sourceID
        let replay = wantsReplay ? RollingReplay(appAudio: appAudio, microphone: micAudio) : nil
        self.rollingReplay = replay
        let micInbox = liveMic
        var micInput: (([Float], Double) -> Void)?
        if micAudio {
            micInput = { pcm, time in
                micInbox.feed(pcm, at: time)
                replay?.appendMicrophone(pcm, at: time)
            }
        }
        if postureEnabled { showHUD = true; showDetails = true }
        let context = CIContext(options: [.cacheIntermediates: false])
        let delivery = mailbox
        var lastPreview = -1.0
        overlay = OverlayPanel(session: self)
        startTicker()
        loading = Task { [self] in
            do {
                if micInput != nil {
                    let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                    guard self.generation == token, !Task.isCancelled else { return }
                    guard allowed else {
                        self.stopLive(reason: "Microphone access denied. You can start again with the microphone disabled.")
                        return
                    }
                }
                if wantsSpeech {
                    let speech = try await LiveTranscriber.start(onLines: { [weak self] newLines in
                        guard let self, self.sourceID == liveID else { return }
                        self.appendLiveTranscript(newLines)
                    }, onError: { [weak self] detail in
                        guard let self, self.sourceID == liveID else { return }
                        self.transcribeApp = false
                        self.speechDraft = ""
                        self.message = detail
                    }, onDraft: { [weak self] draft in
                        guard let self, self.sourceID == liveID, !self.liveEnded else { return }
                        self.speechDraft = draft
                    })
                    guard self.generation == token, !Task.isCancelled else { speech.cancel(); return }
                    self.liveSpeech = speech
                }
                try Task.checkCancellation()
                guard generation == token else { return }
                let speech = liveSpeech
                var appInput: (([Float], Double) -> Void)?
                if wantsAudio {
                    appInput = { pcm, time in
                        voiceInbox.feed(pcm, at: time)
                        replay?.appendAppAudio(pcm, at: time)
                        speech?.feed(pcm, at: time)
                    }
                }
                try await capture.start(window, audio: appInput, microphone: micInput) { [weak self] buffer, time in
                    do {
                        let packet = try processor.consume(buffer, orientation: .up, at: time)
                        guard let packet else { return }
                        replay?.append(buffer, analysis: packet.frame)
                        var preview: CGImage?
                        if time - lastPreview > 0.1 {
                            let image = CIImage(cvPixelBuffer: buffer)
                            let scale = min(1, 1200 / image.extent.width)
                            let reduced = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                            preview = context.createCGImage(reduced, from: reduced.extent)
                            lastPreview = time
                        }
                        let aspect = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(CVPixelBufferGetHeight(buffer))
                        delivery.send(packet, aspect: aspect, preview: preview)
                    } catch {
                        let description = error.localizedDescription
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == token else { return }
                            self.stopLive(reason: description)
                        }
                    }
                } failure: { [weak self] error in
                    guard let self, self.generation == token else { return }
                    self.stopLive(reason: error)
                }
            } catch {
                if self.generation == token { self.stopLive(reason: error.localizedDescription) }
            }
        }
    }

    func receive(_ entry: LiveMailbox.Entry) {
        guard mode == .live, !liveEnded else { return }
        let packet = entry.packet
        if let captionError = packet.captionError { message = captionError }
        self.aspect = entry.aspect
        time = max(time, packet.frame.time)
        let stats = capture.stats()
        performance.input = stats.input
        performance.dropped = stats.dropped
        boxesOnly = packet.boxesOnly
        performance.observe(packet.costMS)
        deliveryTiming = capture.presentationSummary(at: packet.frame.time)
        duration = time
        previousCapture = CACurrentMediaTime()
        if postureEnabled { liveShoulders.append(packet.frame) }
        trace = trace.filter { time - $0.time <= 3 } + [packet.frame]
        status = "Live  ·  faces \(packet.frame.faces.count)  ·  \(Int(packet.costMS)) ms analysis"
        if let caption = entry.caption {
            proposedCaption = caption.text
            draftTime = caption.time
        }
        if !entry.events.isEmpty { events = Array((events + entry.events).suffix(200)) }
    }

    // Speech estimates stay unassigned. Only a confirmed speaker label can
    // supply evidence for a meeting objective.
    func appendLiveTranscript(_ batch: [TranscriptLine]) {
        guard mode == .live else { return }
        let incoming = batch.compactMap { line -> TranscriptLine? in
            guard line.start.isFinite, line.end.isFinite, line.start >= 0, line.end > line.start,
                  !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return TranscriptLine(start: line.start, end: line.end, speaker: "", text: line.text)
        }
        guard !incoming.isEmpty else { return }
        lines += incoming
        if let last = incoming.map({ $0.end }).max() {
            time = max(time, last)
            duration = time
        }
        updateCoach(force: true)
    }

    func reviewLine(_ line: TranscriptLine) {
        guard mode == .live, !liveEnded, line.speaker.isEmpty, lines.contains(line) else { return }
        quote = line.text
        quoteTime = line.end
        reviewDraft = line
    }

    func useCaption() {
        reviewDraft = nil
        quote = proposedCaption
        quoteTime = draftTime
    }

    func logQuote() {
        let text = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode == .live, !liveEnded, time > 0, !text.isEmpty else { return }
        let end = min(time, max(0.001, quoteTime ?? time))
        let speaker = goalsEnabled ? (isBuyer ? "Buyer" : "Me") : ""
        if let original = reviewDraft, let i = lines.firstIndex(of: original) {
            lines[i] = TranscriptLine(start: original.start, end: original.end, speaker: speaker, text: text)
        } else {
            lines.append(TranscriptLine(start: max(0, end - 1), end: end, speaker: speaker, text: text))
        }
        quoteTime = nil
        draftTime = nil
        quote = ""
        proposedCaption = ""
        updateCoach(force: true)
    }

    func stopLive(reason: String? = nil) {
        guard mode == .live, !liveEnded else { return }
        generation = UUID()
        loading?.cancel()
        timer?.invalidate()
        timer = nil
        overlay?.hide()
        overlay = nil
        selectedWindow = nil
        liveImage = nil
        trace = []
        mailbox = LiveMailbox()
        rollingReplay?.stop()
        rollingReplay = nil
        liveEnded = true
        liveSpeech?.finish()
        speechDraft = ""
        liveShoulders = ShoulderHistory()
        voice.append(liveVoice.drain(), live: true)
        microphone.append(liveMic.drain(), live: true)
        status = "Capture ended · review before leaving"
        sheet = nil
        assistantLines = []
        Task { await capture.stop() }
        // Keep the review visible so the seller can check each action before saving.
        message = reason.map { "Live capture stopped. " + $0 } ?? ""
    }
}
