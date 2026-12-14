import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

enum DeskSheet: String, Identifiable {
    case settings, sources, live, transcript, notebook, history, compare, moments, assistant, sequences, voices, replay
    var id: String { rawValue }
}

@MainActor
final class Session: ObservableObject {
    enum Mode { case idle, recording, live }
    @Published private(set) var mode = Mode.idle
    @Published private(set) var title = ""
    @Published var sheet: DeskSheet?
    @Published var message = ""
    @Published var cleanupWarning = false
    @Published var status = ""
    @Published var busy = false
    @Published var analyzing = false
    @Published var diagnostics = false
    private var preferences: UserDefaults?
    let reactionFeed = ReactionFeed()
    private(set) var participantLinks = ParticipantLinkIndex()
    private var liveMatchConsent = false
    var canSuggestSpeaker: Bool {
        options.showReactions && options.suggestSpeakers &&
        (mode == .recording || (mode == .live && !liveEnded && liveMatchConsent && appAudio && transcribeApp))
    }
    @Published var options = ReviewOptions() {
        didSet {
            if let preferences { options.save(preferences) }
            if options.coachNow != oldValue.coachNow || options.coachFrequency != oldValue.coachFrequency ||
               options.deliveryCoaching != oldValue.deliveryCoaching || options.audioContext != oldValue.audioContext ||
               options.localCoaching != oldValue.localCoaching || options.personalCoaching != oldValue.personalCoaching {
                guidance.invalidateAdvice()
                updateGuidance(force: true)
            }
            reactionFeed.reset(clearHistory: !options.showReactions || !options.suggestSpeakers)
            reactionFeed.schedule(self)
            if goalsEnabled != options.goals { goalsEnabled = options.goals }
            cachedMoments = nil
        }
    }
    private(set) var scanOptions = ReviewOptions()
    private(set) var activeDevice = FaceDetector.ComputePreference.automatic
    func usePreferences(_ defaults: UserDefaults) {
        preferences = defaults
        options = ReviewOptions.read(defaults)
    }
    @Published var check: MacCheck?
    @Published var checkingDevice = false
    @Published var settingsTab = 0
    @Published var updateState = UpdateChecker.State.idle
    func checkMac() {
        guard !checkingDevice else { return }
        let preference = options.device
        checkingDevice = true
        Task {
            let report = await Task.detached(priority: .userInitiated) { MacCheck.run(preference: preference) }.value
            check = report
            checkingDevice = false
        }
    }
    func checkForUpdates() {
        guard !updateState.isBusy else { return }
        updateState = .checking
        Task {
            do {
                updateState = try await UpdateChecker.checkForUpdates()
            } catch {
                updateState = .failed(error.localizedDescription)
            }
        }
    }
    func installAvailableUpdate() {
        guard case .available(_, let latest) = updateState else { return }
        updateState = .downloading(latest: latest, progress: 0)
        Task { [self] in
            do {
                let finalState = try await UpdateChecker.downloadAndInstall(release: latest) { [weak self] progressState in
                    Task { @MainActor in self?.updateState = progressState }
                }
                updateState = finalState
            } catch {
                updateState = .failed(error.localizedDescription)
            }
        }
    }
    @Published var reviewPanel = true
    #if DEBUG
    var previewPress: String?
    var previewClick: CGPoint?
    private var exportingRange = false
    func renderInstant(_ pts: Double, image: CGImage) {
        exportingRange = true
        exportImage = image
        position(pts)
    }
    func finishRange() { exportingRange = false; exportImage = nil }
    #else
    var previewPress: String? { nil }
    #endif
    @Published var replayFocus: String?
    @Published private(set) var tilts: [ReplayMoment] = [] {
        didSet {
            cachedMoments = nil
            reactionFeed.updateMovements(events, tilts: tilts)
        }
    }
    @Published private(set) var coachTurns: [ConversationCoach.Turn] = [] { didSet { cachedCoach = nil } }
    var cachedCoach: [ReplayMoment]?
    var cachedMoments: [ReplayMoment]? { didSet { cachedCoach = nil } }
    @Published var showHUD = true
    @Published var showDetails = true
    let focus = PinController()
    @Published var pendingPick: PausedPick?
    var pickTask: Task<Void, Never>?
    @Published var selected: Int? {
        didSet {
            mailbox.focus(on: mode == .live ? selected : nil)
            guard selected != oldValue else { return }
            focus.reset(selected.map { TrackPin(id: $0, epoch: currentFrame?.sourceEpoch) })
            focus.observe(session: self)
        }
    }
    var pinnedFace: FaceSample? {
        guard !seekPending, let frame = currentFrame, (0..<0.35).contains(time-frame.time) else { return nil }
        return focus.pin?.face(in: frame)
    }
    var focusedRecordingURL: URL? { mode == .recording && mediaStillMatches ? source?.url : nil }
    let guidance = CoachStream()
    @Published private(set) var time = 0.0 { didSet { updateGuidance() } }
    @Published var duration = 0.0 { didSet { cachedMoments = nil } }
    @Published var aspect: CGFloat = 16/9
    @Published var playing = false { didSet { if oldValue != playing { focus.observe(session: self) } } }
    @Published var speed: Float = 1
    @Published var loop = IntervalPlayback()
    @Published private var context = ReviewContext() { didSet { reactionCache = nil } }
    @Published private var extracted: [ReactionEvent] = [] { didSet { reactionCache = nil } }
    private(set) var reactionRevision = UUID()
    private var reactionCache: [ReactionEvent]? {
        didSet {
            cachedMoments = nil
            if reactionCache == nil {
                reactionRevision = UUID()
                participantLinks = ParticipantLinkIndex()
                reactionFeed.reset()
                reactionFeed.schedule(self)
            }
        }
    }
    private var reactionScan: Task<Void,Never>?
    private var channelReviews: [Int:ReviewContext] = [:]
    private let participantStore: ParticipantStore?
    private var restoredParticipants: String?
    private var unavailableParticipants = false
    @Published private var track = CaptionTrack([])
    var lines: [TranscriptLine] {
        get { track.ordered }
        set {
            track = CaptionTrack(newValue)
            transcriptVersion = nil
            transcriptRevision = UUID()
            refreshExpressions()
            updateGuidance(force: true)
        }
    }
    private(set) var transcriptRevision = UUID()
    private var transcriptUndo = TranscriptUndo()
    var canUndoTranscript: Bool { canEditTranscript && !transcriptUndo.isEmpty }
    var canEditTranscript: Bool { !transcriptPending && (mode == .recording || liveEnded) }
    var transcriptPending: Bool { transcribing || finalizingTranscript }
    @Published private(set) var finalizingTranscript = false
    @Published var liveEnded = false
    @Published var reviewToEdit: Review?
    private var pausedEditor: Review?
    private var mailbox = LiveMailbox()
    private var stopLiveAnalyzer: (() -> Void)?
    var liveMailboxStats: LiveMetrics.Mailbox { mailbox.stats() }
    private var draftTime: Double?
    private var quoteTime: Double?
    private var reviewDraft: TranscriptLine?
    private var conversion: Task<Void, Never>?
    private var pendingImport: Task<Void, Never>?
    @Published private(set) var converting = false
    private var lastGeometry = 0.0
    private var coachingTask: Task<Void, Never>?
    private var coachingRevision = UUID()
    @Published var trace: [AnalysisFrame] = [] {
        didSet {
            if trace.isEmpty { reactionFeed.reset(clearHistory: true) }
            else { reactionFeed.schedule(self) }
            if pendingPick != nil { resolvePick() }
            if selected != nil { focus.observe(session: self) }
        }
    }
    @Published var events: [MotionEvent] = [] {
        didSet {
            cachedTrackEvents = nil
            cachedMoments = nil
            reactionFeed.updateMovements(events, tilts: tilts)
        }
    }
    private var cachedTrackEvents: (id: Int, items: [MotionEvent])?
    private(set) var participantHistory = ParticipantHistory()

    /// Only explicit selections open the inspector. Auto-following a lone face
    /// must never change the timeline or a user's choice to hide the inspector.
    func inspectTrack(_ id: Int?) {
        discardPick()
        guard let id else { selected = nil; return }
        guard id > 0, mode != .idle, !liveEnded else { return }
        selected = id
        reviewPanel = true
        showEvents = true
        showSignals = true
    }
    @Published var through: Double = 0 { didSet { cachedMoments = nil } }
    @Published var goal = MeetingCoach.goals[0] {
        didSet {
            if oldValue != goal { criterion = nil }
            updateCoach(force: true)
        }
    }
    @Published var criterion: GoalCriterion? { didSet { updateCoach(force: true) } }
    // Remains a local preference across sources. Disable for personal footage.
    @Published var goalsEnabled = true {
        didSet {
            guard oldValue != goalsEnabled else { return }
            if options.goals != goalsEnabled { options.goals = goalsEnabled }
            updateGuidance()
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
    @Published var buyers: Set<String> = [] { didSet { cachedCoach = nil; updateCoach(force: true) } }
    @Published var goalFeedback: [GoalCorrection] = []
    @Published var salesOutcome: SalesOutcome = .unknown
    @Published var followUp: SalesFollowUp = .unknown
    @Published var decision = SalesCommitment() {
        didSet {
            if decision.verified && !oldValue.verified { checkedAgainst = decisionContext }
            if !decision.verified { checkedAgainst = nil }
        }
    }
    @Published var removeSavedDecision = false
    private var seededDecision = SalesCommitment()
    fileprivate struct DecisionContext: Equatable {
        var goal: String
        var criterion: GoalCriterion?
        var suggestion: SalesCommitment?
        var unmatched: [SalesAnchor]
        var transcript: Data?
        var audioTrack: Int
    }
    private var checkedAgainst: DecisionContext?
    private var decisionContext: DecisionContext { context(for: decision, primary: true) }
    private func context(for item: SalesCommitment, primary: Bool) -> DecisionContext {
        let own = item.anchorKey.flatMap { key in
            reviewedSnapshot.actions.first { $0.anchorKey == key }
        }
        return DecisionContext(goal: goal, criterion: criterion, suggestion: own ?? (primary ? reviewedSnapshot.commitment : nil),
                               unmatched: item.evidence.filter { $0.resolve(in: lines) == nil },
                               transcript: mode == .recording ? currentTranscriptVersion : nil, audioTrack: audioTrackIndex)
    }

    struct AdditionalDecision: Identifiable {
        let id = UUID()
        var item: SalesCommitment
        fileprivate var checked: DecisionContext?
        init(_ item: SalesCommitment) { self.item = item }
    }
    @Published private(set) var additionalDecisions: [AdditionalDecision] = []

    func addDecision(_ suggestion: SalesCommitment = SalesCommitment()) {
        var item = suggestion
        item.verified = false
        additionalDecisions.append(AdditionalDecision(item))
    }

    func editDecision(_ id: UUID, item: SalesCommitment) {
        guard let i = additionalDecisions.firstIndex(where: { $0.id == id }) else { return }
        additionalDecisions[i].item = item
        additionalDecisions[i].checked = item.verified ? context(for: item, primary: false) : nil
    }

    func removeDecision(_ id: UUID) {
        additionalDecisions.removeAll { $0.id == id }
    }

    func needsReview(_ draft: AdditionalDecision) -> Bool {
        if evidenceTrackChanged { return true }
        let item = draft.item
        guard item.verified, !item.action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        let current = context(for: item, primary: false)
        if let checked = draft.checked { return current != checked }
        if !lines.isEmpty && (transcriptChanged || !current.unmatched.isEmpty) { return true }
        if let suggestion = current.suggestion { return suggestion.evidence != item.evidence }
        return false
    }
    var additionalNeedsReview: Bool {
        goalsEnabled && additionalDecisions.contains(where: needsReview)
    }
    var decisionNeedsReview: Bool {
        guard goalsEnabled, decision.verified, !removeSavedDecision else { return false }
        if evidenceTrackChanged || decision.action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        let context = decisionContext
        if let checkedAgainst { return checkedAgainst != context }
        // A reopened review has no transcript until one is attached.
        if !lines.isEmpty && (transcriptChanged || !context.unmatched.isEmpty) { return true }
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
    private(set) var finalLiveMetrics: LiveMetrics?
    #if DEBUG
    private var fixtureMetrics: FixtureMetricsProbe?
    var hardwareFlashLit: Bool? {
        guard let stamp = currentFrame?.time else { return nil }
        return fixtureMetrics?.flash?.state(at: stamp)
    }
    #endif
    var activeReview: Review? { history.first { $0.id == sourceID } }
    var reviewedSnapshot: CoachSnapshot { mode == .live ? coach : endCoach }
    var goalReport: String { MeetingCoach.learning(reviews: history) }
    var currentGoalMarkers: [Milestone] { goalsEnabled ? coach.milestones : [] }
    private(set) var assistantVoice: [VoicePoint] = []
    private(set) var assistantEvents: [MotionEvent] = []
    private(set) var assistantMarkers: [Milestone] = []
    // A decoded still is used only for explicit snapshot exports.
    var exportImage: CGImage?
    @Published var me = "" { didSet { cachedCoach = nil; updateCoach(force: true) } }
    @Published var sellers: Set<String> = [] { didSet { cachedCoach = nil; updateCoach(force: true) } }
    @Published var coach = CoachSnapshot()
    @Published var endCoach = CoachSnapshot()
    private(set) var learningRevision = UUID()
    @Published var history: [Review] = [] {
        didSet {
            learningRevision = UUID()
            if options.personalCoaching && mode != .idle {
                guidance.invalidateAdvice()
                updateGuidance(force: true)
            }
        }
    }
    @Published var note = ""
    @Published var agreed: Bool?
    @Published var windows: [CaptureWindow] = []
    @Published var windowThumbnails: [CGWindowID: CGImage] = [:]
    @Published var selectedWindowID: CGWindowID?
    @Published var pickingWindow = false
    private var thumbnailTask: Task<Void, Never>?
    private var cursorPicker: WindowCursorPicker?
    @Published var meetings: [MeetingSummary] = []
    @Published var endpoint = "http://127.0.0.1:8797"
    @Published var transcribeApp = false
    @Published var speechDraft = ""
    @Published private(set) var speechMetrics: LiveTranscriber.Metrics?
    private var liveSpeech: LiveSpeechTask?
    private var liveSpeechID: UUID?
    private var speechDraftHost: Double?
    private(set) var speechHasFinal = false
    private var speechDeadline: Task<Void, Never>?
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
    private(set) var comparisonUsedReader = false
    @Published private(set) var livePreview: LivePreview?
    var liveImage: CGImage? { livePreview?.image }
    // The floating overlay uses currentFrame. Only the in-app stage is throttled.
    var stageFrame: AnalysisFrame? { mode == .live ? livePreview?.frame : currentFrame }
    @Published var liveOverlayEnabled = true
    private(set) var replayTarget: Double?
    private(set) var coachLine: TranscriptLine?
    private(set) var jevFocus: Double?
    private(set) var assistantStartsWithWording = false
    private(set) var assistantLines: [TranscriptLine] = []
    private(set) var assistantTime = 0.0
    @Published var marks: [MomentMark] = [] { didSet { cachedMoments = nil } }
    @Published var appAudio = false
    @Published var micAudio = false
    @Published var postureEnabled = false
    @Published var voice = VoiceTrace() { didSet { cachedMoments = nil; reactionFeed.schedule(self) } }
    @Published var microphone = VoiceTrace()
    @Published var voiceStatus = ""
    @Published var transcribing = false
    @Published var showSignals = true
    private(set) var performance = LivePerformance()
    private var liveVoice = LiveVoiceInbox(engine: VoiceEngine(source: .application))
    private var liveMic = LiveVoiceInbox(engine: VoiceEngine(source: .microphone))
    @Published private(set) var audioTrackIndex = 0
    @Published private(set) var audioTrackCount = 0
    private var playbackAudio: PlaybackAudio?
    private var voiceRevision = UUID()
    private struct AudioCaptions {
        let lines: [TranscriptLine]
        let revised: Bool
        let me: String
        let sellers, buyers: Set<String>
        let undo: TranscriptUndo
        let decision, seed: SalesCommitment
        let checked: DecisionContext?
        let extra: [AdditionalDecision]
        let removing: Bool
    }
    private var trackCaptions: [Int: AudioCaptions] = [:]
    private var voiceTask: Task<Void, Never>?
    private var transcriptionTask: Task<Void, Never>?
    private var transcriptionID = UUID()
    private var scanRevision = UUID()

    let player = AVPlayer()
    let capture = LiveSource()
    private var source: Recording?
    private var sourceID: String?
    var currentLearningSource: String? { sourceID }
    var detectorMode = DetectorMode.reference
    // For one-shot comparison runs only. Decode variation changed measured
    // landmarks in the device trial. Never persist this in user settings.
    var benchmarkNativeVideo = false
    private var fileFrames = RecordedFrameStore()
    private var poseFrames: RecordedFrameStore?
    private var poseTask: Task<Void, Never>?
    private var poseRevision = UUID()
    private var poseThrough = -Double.infinity
    private var faceEvents: [MotionEvent]?
    var replayCacheLimited: Bool { fileFrames.limited || poseFrames?.limited == true }
    var replayCacheBytes: Int { fileFrames.bytes + (poseFrames?.bytes ?? 0) }
    private var sourceStamp: SourceIdentity.Stamp?
    private var transcriptVersion: Data?
    private var currentTranscriptVersion: Data? {
        if transcriptVersion == nil { transcriptVersion = SourceIdentity.transcript(lines) }
        return transcriptVersion
    }
    var evidenceTrackChanged: Bool {
        guard mode == .recording, let bound = activeReview?.evidenceTrack else { return false }
        return bound != audioTrackIndex
    }
    var transcriptChanged: Bool {
        if evidenceTrackChanged { return true }
        guard let saved = activeReview?.transcriptDigest else { return false }
        return saved != currentTranscriptVersion
    }
    var canShowSavedEvidence: Bool {
        !evidenceTrackChanged && (!transcriptChanged || (checkedAgainst != nil && !decisionNeedsReview && goalsEnabled))
    }
    var mediaStillMatches: Bool {
        guard let sourceStamp else { return true }
        guard let source else { return false }
        return (try? SourceIdentity.Stamp(source.url)) == sourceStamp
    }
    private(set) var recordingMetrics = RecordingMeasurements()
    var seekPending: Bool { seeks.active != nil }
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
        if mode == .live { return liveShoulders.rate(for: selected, at: time) }
        guard let poseFrames, currentFrame?.poses.contains(where: { $0.track == selected }) == true else { return nil }
        return ShoulderHistory.rate(in: poseFrames.nearby(at: time, seconds: 26), for: selected, at: time)
    }
    var filtered: [MotionEvent] {
        guard let selected else { return events }
        if cachedTrackEvents?.id != selected {
            cachedTrackEvents = (selected, events.filter { $0.track == selected })
        }
        return cachedTrackEvents?.items ?? []
    }
    var learning: String {
        MeetingCoach.learning(samples: OutcomeComparison(history).rows.compactMap { r in
            guard !r.hasConflicts, let label = r.agreed, !r.milestones.isEmpty else { return nil }
            return (r.milestones, label)
        })
    }

    init(readHistory: Bool = true, store: ReviewStore? = nil) {
        self.store = store ?? (readHistory ? ReviewStore() : .disabled)
        let directory = self.store.participantDirectory
        #if DEBUG
        if store != nil && (Bundle.main.bundleIdentifier == "dev.telemio.journey" ||
                             NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.processName.contains("xctest")) {
            participantStore = directory.map { ParticipantStore.testing(directory: $0) }
        } else { participantStore = directory.map { ParticipantStore(directory: $0) } }
        #else
        participantStore = directory.map { ParticipantStore(directory: $0) }
        #endif
        player.actionAtItemEnd = .pause
        observation = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60),
                                                     queue: .main) { [weak self] tick in
            MainActor.assumeIsolated {
                guard let self, self.mode == .recording, self.seeks.active == nil,
                      let item = self.player.currentItem, tick.seconds.isFinite else { return }
                #if DEBUG
                if self.exportingRange { return }
                #endif
                if !self.repeatIfNeeded(at: item.currentTime().seconds) {
                    self.position(item.currentTime().seconds)
                }
            }
        }
        playbackEnd = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                              object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let item = n.object as? AVPlayerItem, item === self.player.currentItem else { return }
                guard !self.seekPending, !self.repeatIfNeeded(at: item.currentTime().seconds, itemEnded: true) else { return }
                self.playing = false
                self.position(self.duration)
            }
        }
        if readHistory { reloadHistory() }
    }

    var reviewArchive: ReviewStore { store }

    func reloadHistory() {
        do {
            let opened = try store.open(participants: participantStore)
            history = opened.rows
            if opened.cleanupPending { message = "History loaded. Participant cleanup is pending." }
        } catch {
            history = []
            message = "Review history could not be read. " + error.localizedDescription
        }
    }

    func disconnect() {
        guidance.reset()
        liveMatchConsent = false
        reactionFeed.reset(clearHistory: true)
        clearLoop()
        reactionScan?.cancel()
        reactionScan = nil
        extracted = []
        context = ReviewContext()
        channelReviews = [:]
        restoredParticipants = nil
        unavailableParticipants = false
        pendingImport?.cancel()
        pendingImport = nil
        #if DEBUG
        fixtureMetrics = nil
        #endif
        cancelConversion()
        rollingReplay?.stop()
        rollingReplay = nil
        generation = UUID()
        coachingTask?.cancel()
        coachingRevision = UUID()
        analysisTask?.cancel()
        cancelPosePass()
        fileFrames.close()
        participantHistory.close()
        voiceTask?.cancel()
        voiceRevision = UUID()
        playbackAudio = nil
        trackCaptions = [:]
        transcriptUndo = TranscriptUndo()
        audioTrackIndex = 0
        audioTrackCount = 0
        cancelTranscription()
        clearLiveSpeech(cancel: true)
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
        if let source, !MeetingsClient.cleanup(source) { cleanupWarning = true }
        discardPick()
        focus.reset()
        source = nil
        selectedWindow = nil
        livePreview = nil
        sourceID = nil
        sourceStamp = nil
        liveVoice.close()
        liveMic.close()
        if mode == .live && !liveEnded {
            mailbox.close()
            stopLiveAnalyzer?()
            stopLiveAnalyzer = nil
            capture.stop()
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

    private func clearReviewDraft() {
        goalFeedback = []
        salesOutcome = .unknown
        followUp = .unknown
        pausedEditor = nil
        decision = SalesCommitment()
        seededDecision = SalesCommitment()
        additionalDecisions = []
        criterion = nil
        removeSavedDecision = false
        marks = []
        agreed = nil
        note = ""
    }

    private func reset(_ mode: Mode, title: String) {
        disconnect()
        liveEnded = false
        mailbox = LiveMailbox()
        liveVoice = LiveVoiceInbox(engine: VoiceEngine(source: .application))
        liveMic = LiveVoiceInbox(engine: VoiceEngine(source: .microphone))
        voice = VoiceTrace()
        microphone = VoiceTrace()
        voiceStatus = ""
        recordingMetrics = RecordingMeasurements()
        speechMetrics = nil
        performance = LivePerformance()
        assistantLines = []
        deliveryTiming = ""
        finalLiveMetrics = nil
        exportImage = nil
        diagnostics = false
        reviewPanel = true
        replayFocus = nil
        tilts = []
        assistantVoice = []
        assistantEvents = []
        assistantMarkers = []
        clearReviewDraft()
        previousCapture = 0
        boxesOnly = false
        showSetup = false
        draftTime = nil
        quoteTime = nil
        self.mode = mode
        coachLine = nil
        replayTarget = nil
        self.title = title
        self.sheet = nil
        playing = false
        busy = false
        analyzing = false
        status = ""
        message = ""
        trace = []
        fileFrames = RecordedFrameStore()
        participantHistory = ParticipantHistory(live: mode == .live)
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
        compareImages = []
        comparisonUsedReader = false
        compareTimes = []
        updateCoach(force: true)
    }

    private func recordingTrace(at time: Double) -> [AnalysisFrame] {
        guard seeks.active == nil, !analyzing || time <= through else { return [] }
        let frames = fileFrames.nearby(at: time)
        guard postureEnabled, let poseFrames else { return frames }
        return RecordedPosePass.overlay(frames, from: poseFrames, through: poseThrough)
    }

    private func position(_ seconds: Double) {
        guard seconds.isFinite else { return }
        time = min(duration, max(seconds, 0))
        trace = recordingTrace(at: time)
        updateCoach()
    }

    private func updateGuidance(force: Bool = false) {
        guidance.update(self, track: track, force: force)
    }

    private func updateCoach(force: Bool = false) {
        updateGuidance()
        guard goalsEnabled else { return }
        let count = track.completed(at: time)
        guard force || lastLineCount != count else { return }
        lastLineCount = count
        coachingTask?.cancel()
        coachingRevision = UUID()
        let revision = coachingRevision
        let input = lines, target = goal, speaker = me, team = sellers, clients = buyers
        let instant = time, until = duration, rule = criterion
        let live = mode == .live
        let needEnd = force || endCoach.status == "Updating evidence"
        let calculate: @Sendable (Double) -> CoachSnapshot = { position in
            var value = MeetingCoach.snapshot(lines: input, at: position, goal: target,
                                              mySpeaker: speaker, sellers: team, buyers: clients, criterion: rule)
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

    private func drainLiveMailbox(token: UUID) {
        guard generation == token, mode == .live, !liveEnded else { return }
        if let clock = capture.elapsed(), clock > time {
            time = clock
            duration = clock
        }
        let app = liveVoice.drain(), mic = liveMic.drain()
        if !app.isEmpty { voice.append(app, live: true) }
        if !mic.isEmpty { microphone.append(mic, live: true) }
        if let fresh = mailbox.take(accepting: capture.canDisplay, currentGeometry: capture.inCurrentGeometry) {
            receive(fresh)
        }
        if let previewUpdate = mailbox.takePreview(accepting: capture.canDisplay) {
            applyPreview(previewUpdate)
        }
        discardInvalidPreview(canDisplay: capture.canDisplay)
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
            if let fresh = mailbox.take(accepting: capture.canDisplay, currentGeometry: capture.inCurrentGeometry) {
                receive(fresh)
            } else if previousCapture > 0, now - previousCapture >= CaptureWatch.staleSeconds || !capture.canDisplay(trace.last?.time ?? -1) {
                previousCapture = 0
                overlay.hide()
                // An idle or minimized source can stop sending complete video.
                // Do not keep presenting the last measured face as a live sample.
                if !trace.isEmpty { trace = [] }
                if livePreview != nil { livePreview = nil }
                if !proposedCaption.isEmpty { proposedCaption = ""; draftTime = nil }
                if status != "Waiting for fresh video" { status = "Waiting for fresh video" }
            }
            if let previewUpdate = mailbox.takePreview(accepting: capture.canDisplay) {
                applyPreview(previewUpdate)
            }
            // A resize or resume can invalidate an older picture while the
            // newest analysis packet is already in the next capture interval.
            discardInvalidPreview(canDisplay: capture.canDisplay)
            expireDrafts(host: now)
            #if DEBUG
            fixtureMetrics?.poll(at: now, session: self, window: selectedWindow)
            #endif
            guard now - lastGeometry > 0.08 else { return }
            lastGeometry = now
            if liveOverlayEnabled, previousCapture > 0, let rect = capture.uncoveredFrame(selectedWindow),
               now - previousCapture < CaptureWatch.staleSeconds,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == selectedWindow.ownerPID {
                overlay.follow(rect)
            } else { overlay.hide() }
        }
    }

    func pause() {
        cancelLoopResume()
        playing = false
        player.pause()
    }

    func togglePlayback() {
        guard mode == .recording, duration > 0 else { return }
        if playing { pause(); return }
        if time >= duration - 0.001 { seek(0) }
        discardPick()
        playing = true
        if mode == .recording { player.playImmediately(atRate: speed) }
    }

    func seek(_ value: Double) {
        guard mode == .recording, value.isFinite else { return }
        discardPick()
        let target = min(duration, max(0, value))
        suspendLoopIfOutside(target)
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
                    self.resumeLoopIfNeeded()
                }
            }
        }
    }

    func step(_ count: Int) {
        guard mode == .recording, count != 0, seeks.active == nil else { return }
        pause()
        // AVPlayer can advance by an approximate interval even on a constant-rate
        // movie. Use actual presentation times wherever the scan has reached.
        let complete = recordingMetrics.video.state == .complete && !fileFrames.indexTruncated
        let indexedThrough = fileFrames.timestamp(fileFrames.count - 1) ?? -1
        if fileFrames.count > 0, complete || time <= min(through, indexedThrough) {
            let cursor = time >= duration ? fileFrames.count : fileFrames.pastEnd(at: time) - 1
            let (target, overflow) = cursor.addingReportingOverflow(count)
            guard !overflow else { return }
            if let pts = fileFrames.timestamp(target) {
                // seek() quantizes to 60,000 ticks/s. Never round into the prior frame.
                seek((pts * 60_000).rounded(.up) / 60_000)
                return
            }
            if target < 0 || complete { return }
        }
        suspendLoop()
        player.currentItem?.step(byCount: count)
    }

    func setSpeed(_ value: Float) {
        speed = value
        if playing, mode == .recording { player.rate = value }
    }

    /// A read-only export of an actual decoded frame and the same analysis
    /// streams as playback. No history or player state is loaded for exports.
    #if DEBUG
    func settleTake() async { await coachingTask?.value; await reactionScan?.value; await guidance.wait() }
    #endif

    func prepareExport(_ url: URL, at instant: Double, captions: URL? = nil,
                       retainShortTrace: Bool = false) async throws {
        let still = try await FrameExport.read(url, at: instant)
        let history = ParticipantHistory()
        let result = try await Task.detached {
            let frames = RecordedFrameStore()
            var markers = [MotionEvent]()
            var leanAngles = [ReplayMoment]()
            var audio = VoiceTrace()
            var count = 0, peak = 0, duration = 0.0, boxes = false
            try await Analyzer.scan(url, through: still.time) { batch in
                history.append(batch.frames, cuts: batch.cuts, events: batch.events)
                // Only the immediate history needs full replay geometry.
                frames.append(retainShortTrace && instant <= 30 ? batch.frames : batch.frames.filter { $0.time >= still.time - 3 })
                markers.append(contentsOf: batch.events)
                leanAngles += batch.tilts
                duration = batch.duration
                count += batch.count
                peak = max(peak, batch.maxFaces)
                boxes = boxes || batch.boxesOnly
            }
            var audioStatus = "Audio track 1"
            do { try await VoiceScan.run(url) { audio.append($0) } }
            catch { audioStatus = error.localizedDescription }
            return (frames, markers, audio, audioStatus, count, peak, duration, boxes, leanAngles)
        }.value
        reset(.recording, title: url.deletingPathExtension().lastPathComponent)
        participantHistory = history
        exportImage = still.image
        aspect = CGFloat(still.image.width) / CGFloat(still.image.height)
        fileFrames = result.0
        events = result.1
        voice = result.2
        voiceStatus = result.3
        duration = result.6
        boxesOnly = result.7
        tilts = result.8
        through = still.time
        status = "\(result.4) frames to playhead  ·  peak faces \(result.5)" + (boxesOnly ? "  ·  Boxes only" : "")
        if retainShortTrace { status = "\(result.4) indexed frames" + (boxesOnly ? "  ·  Boxes only" : "") }
        if let captions { lines = try TranscriptParser.parse(captions) }
        position(still.time)
        updateCoach(force: true)
        await coachingTask?.value
        await reactionScan?.value
        await reactionFeed.settle(self)
    }

    func openMovie() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .quickTimeMovie, .mpeg4Movie]
            + [UTType(filenameExtension: "webm")].compactMap { $0 }
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let token = generation
        panel.beginSheetModal(for:window) { [weak self] reply in
            guard let self, reply == .OK, let url = panel.url, self.generation == token,
                  self.mode != .live, self.sheet == nil else { return }
            self.openSource(url)
        }
    }

    func cancelConversion() {
        conversion?.cancel()
        conversion = nil
        converting = false
    }

    func openSource(_ movie: URL, captions: URL? = nil) {
        guard mode != .live, SourceIntake.movies.contains(movie.pathExtension.lowercased()),
              SourceIntake.readable(movie) else { return }
        pendingImport?.cancel()
        pendingImport = nil
        if movie.pathExtension.lowercased() != "webm" {
            var next = Recording.local(movie)
            if let captions {
                do { next.transcript = try TranscriptParser.parse(captions) }
                catch { message = "Could not import the transcript. " + error.localizedDescription; return }
            }
            guard mode == .recording else { load(next); return }
            let revision = transcriptRevision
            pendingImport = Task { [weak self] in
                do {
                    let stamp = try await SourceIntake.preflight(movie)
                    try Task.checkCancellation()
                    guard let self, self.mode == .recording, self.sheet == nil,
                          self.transcriptRevision == revision else { return }
                    guard try SourceIdentity.Stamp(movie) == stamp else { throw SourceIdentity.Failure.changed }
                    self.pendingImport = nil
                    self.load(next)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.pendingImport = nil
                    self?.message = "Could not open that recording. " + error.localizedDescription
                }
            }
            return
        }
        let save = NSSavePanel()
        save.title = "Create a playback copy"
        save.message = "Choose a new MP4 file. FFmpeg converts the recording locally and leaves the WebM untouched."
        save.allowedContentTypes = [.mpeg4Movie]
        save.nameFieldStringValue = movie.deletingPathExtension().lastPathComponent + ".mp4"
        guard save.runModal() == .OK, let output = save.url else { return }
        convertSource(movie: movie, captions: captions, to: output)
    }

    func convertSource(movie: URL, captions: URL?, to output: URL) {
        guard mode != .live else { return }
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

    private func restoreReview() {
        guard let saved = activeReview else { return }
        restoreParticipants(saved)
        marks = saved.bookmarks ?? []
        note = saved.notes
        agreed = saved.agreed
        goalFeedback = saved.goalFeedback ?? []
        salesOutcome = saved.salesOutcome
        followUp = saved.followUpStatus
        decision = saved.commitment ?? SalesCommitment()
        checkedAgainst = nil
        if !saved.goal.isEmpty { goal = saved.goal }
        criterion = saved.criterion
        additionalDecisions = (saved.additionalActions ?? []).map(AdditionalDecision.init)
        if transcriptChanged {
            message = lines.isEmpty ? "Attach the saved transcript to check the evidence." :
                "The transcript has changed. Review the evidence before using saved references."
        }
    }

    func load(_ recording: Recording, includePosture: Bool? = nil, audioTrackIndex requestedTrack: Int? = nil, expectedReview: String? = nil) {
        let includePosture = includePosture ?? options.posture
        scanOptions = options
        let chosenGoal = goal, chosenCriterion = criterion
        reset(.recording, title: recording.title)
        goal = chosenGoal
        criterion = chosenCriterion
        showEvents = false
        showHUD = true
        showSignals = true
        postureEnabled = includePosture
        if includePosture { recordingMetrics.setPosture(.pending) }
        source = recording
        lines = recording.transcript.sorted { $0.end < $1.end }
        // Local and Meetings IDs are scopes only until the media has been verified.
        let scope = recording.sourceID ?? "file:v2"
        let verify = scope.hasPrefix("file:") || scope.hasPrefix("meetings:") || expectedReview != nil
        status = verify ? "Verifying recording" : "Opening recording"
        if !verify {
            sourceID = recording.sourceID
            audioTrackIndex = requestedTrack ?? activeReview?.audioTrackIndex ?? 0
            restoreReview()
        }
        let token = generation
        loading = Task { [weak self] in
            do {
                let verified = verify ? try await SourceIdentity.verify(recording, expected: expectedReview) : nil
                try Task.checkCancellation()
                let asset = AVURLAsset(url: recording.url)
                guard let video = try await asset.loadTracks(withMediaType: .video).first else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let transform = try await video.load(.preferredTransform)
                let size = try await video.load(.naturalSize).applying(transform)
                let total = try await asset.load(.duration).seconds
                guard total.isFinite && total > 0 && size.height != 0 else { throw CocoaError(.fileReadCorruptFile) }
                guard let self, token == self.generation else { return }
                let playback = try await PlaybackAudio(asset: asset, video: video, transform: transform)
                guard token == self.generation, !Task.isCancelled else { return }
                let savedTrack = verified.flatMap { source in self.history.first { $0.id == source.id }?.audioTrackIndex }
                let selected = requestedTrack ?? savedTrack ?? self.audioTrackIndex
                let playerAsset = try playback.makeAsset(index: selected)
                self.audioTrackIndex = selected
                if let verified {
                    guard try SourceIdentity.Stamp(recording.url) == verified.stamp else {
                        throw SourceIdentity.Failure.changed
                    }
                    self.sourceStamp = verified.stamp
                    self.sourceID = verified.id
                    self.restoreReview()
                }
                self.duration = total
                self.aspect = abs(size.width / size.height)
                self.playbackAudio = playback
                self.audioTrackCount = playback.count
                self.installPlayback(playerAsset, token: token)
                self.updateCoach(force: true)
                // A saved playback position belongs to the media. History evidence
                // seeks additionally require the exact transcript.
                if let saved = self.activeReview, !self.evidenceTrackChanged, expectedReview == nil || !self.transcriptChanged {
                    self.seek(saved.lastPlayed)
                }
                self.analyze(recording.url, id: token)
                self.scanAudio(recording.url, id: token)
            } catch {
                guard let self, token == self.generation else { return }
                self.closeSource()
                self.message = "Could not open that recording. " + error.localizedDescription
            }
        }
    }

    private func installPlayback(_ asset: AVAsset, token: UUID) {
        let item = AVPlayerItem(asset: asset)
        self.playerFailure = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .failed {
                let detail = item.error?.localizedDescription ?? "This video cannot play."
                DispatchQueue.main.async {
                    guard let self, self.generation == token, item === self.player.currentItem else { return }
                    self.pause()
                    self.message = detail
                }
            }
        }
        self.player.replaceCurrentItem(with: item)
    }

    /// Keep imported or revised cues with the stream they describe. Switching
    /// back restores edits, without reusing an anonymous group on another mix.
    func selectAudioTrack(_ index: Int) {
        guard mode == .recording, sheet == nil, index != audioTrackIndex,
              let playbackAudio, let url = source?.url else { return }
        do {
            let replacement = try playbackAudio.makeAsset(index: index)
            clearLoop()
            replayFocus = nil
            channelReviews[audioTrackIndex] = context
            let playhead = time
            pause()
            cancelTranscription()
            player.currentItem?.cancelPendingSeeks()
            seeks = SeekQueue()
            trackCaptions[audioTrackIndex] = AudioCaptions(lines: lines, revised: captionsRevised,
                                                           me: me, sellers: sellers, buyers: buyers, undo: transcriptUndo,
                                                           decision: decision, seed: seededDecision, checked: checkedAgainst,
                                                           extra: additionalDecisions, removing: removeSavedDecision)
            guidance.switchTrack(from: audioTrackIndex, to: index)
            audioTrackIndex = index
            let saved = trackCaptions.removeValue(forKey: index)
            lines = saved?.lines ?? []
            captionsRevised = saved?.revised ?? false
            transcriptUndo = saved?.undo ?? TranscriptUndo()
            me = saved?.me ?? ""
            sellers = saved?.sellers ?? []
            buyers = saved?.buyers ?? []
            let linked = evidenceTrackChanged ? nil : activeReview
            restoredParticipants = nil
            unavailableParticipants = false
            if let savedContext = channelReviews.removeValue(forKey: index) { context = savedContext }
            else {
                context = ReviewContext()
                if let linked { restoreParticipants(linked) }
            }
            decision = saved?.decision ?? linked?.commitment ?? SalesCommitment()
            seededDecision = saved?.seed ?? SalesCommitment()
            checkedAgainst = saved?.checked
            additionalDecisions = saved?.extra ?? (linked?.additionalActions ?? []).map(AdditionalDecision.init)
            removeSavedDecision = saved?.removing ?? false
            pausedEditor = nil
            updateCoach(force: true)
            installPlayback(replacement, token: generation)
            if playhead > 0 { seek(playhead) }
            scanAudio(url, id: generation)
            message = "Audio track \(index + 1) selected. Captions and speaker roles stay with each track until you close the recording."
        } catch { message = error.localizedDescription }
    }

    func togglePosture(_ enabled: Bool) {
        guard mode == .recording, postureEnabled != enabled else { return }
        postureEnabled = enabled
        if enabled { showEvents = true; showSignals = true }
        cancelPosePass()
        if enabled {
            switch recordingMetrics.video.state {
            case .complete: startPosePass()
            case .pending, .scanning: recordingMetrics.setPosture(.pending)
            default: recordingMetrics.setPosture(.failed)
            }
        } else if recordingMetrics.video.state == .complete {
            status = scanSummary
        }
        trace = recordingTrace(at: time)
    }

    private var scanSummary: String {
        let counts = "\(frameCount) frames  ·  peak faces \(maxFaces)"
        let rate = recordingMetrics.video.mediaSecondsPerSecond.map { String(format: "  ·  %.2f× scan", $0) } ?? ""
        return counts + rate + (boxesOnly ? "  ·  Boxes only" : "") + (replayCacheLimited ? "  ·  Partial replay cache" : "")
    }

    private func cancelPosePass() {
        poseRevision = UUID()
        poseTask?.cancel()
        poseTask = nil
        poseThrough = -.infinity
        poseFrames?.close()
        poseFrames = nil
        if let faceEvents {
            participantHistory.replacePostureEvents([])
            events = faceEvents
        }
        faceEvents = nil
        recordingMetrics.setPosture(nil)
    }

    private func startPosePass() {
        guard postureEnabled, let source else { return }
        let token = poseRevision
        let faces = fileFrames
        let output = RecordedFrameStore(byteLimit: 128 << 20)
        let markers = events
        let device = scanOptions.device
        poseFrames = output
        recordingMetrics.setPosture(.scanning)
        status = "Scanning upper body"
        poseTask = Task.detached(priority: .utility) { [weak self] in
            do {
                let slot = DispatchSemaphore(value: 1)
                let result = try await RecordedPosePass.run(source.url, faces: faces, output: output, preference: device) { seconds in
                    guard slot.wait(timeout: .now()) == .success else { return }
                    DispatchQueue.main.async { [weak self] in
                        defer { slot.signal() }
                        guard let self, self.poseRevision == token else { return }
                        self.poseThrough = seconds
                        self.status = "Scanning upper body \(Int(min(1, seconds / self.duration) * 100))%"
                        self.trace = self.recordingTrace(at: self.time)
                    }
                }
                try Task.checkCancellation()
                let combined = (markers + result.events).sorted { $0.start < $1.start }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.poseRevision == token else { return }
                    self.poseThrough = .infinity
                    self.faceEvents = markers
                    self.participantHistory.replacePostureEvents(result.events)
                    self.events = combined
                    self.recordingMetrics.setPosture(result.succeeded ? .complete : .failed, framesWithPose: result.framesWithPose,
                                                     movements: result.events.count, pass: result)
                    self.trace = self.recordingTrace(at: self.time)
                    self.status = self.scanSummary + (result.failures > 0 ? "  ·  Pose request failed" : !result.aligned ? "  ·  Partial pose alignment" : result.framesWithPose == 0 ? "  ·  No poses" : "  ·  Upper body")
                }
            } catch {
                guard !Task.isCancelled else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.poseRevision == token else { return }
                    self.poseFrames?.close()
                    self.poseFrames = nil
                    self.recordingMetrics.setPosture(.failed)
                    self.trace = self.recordingTrace(at: self.time)
                    self.status = self.scanSummary + "  ·  Upper body unavailable"
                    self.message = "Upper body analysis failed. Facial tracking and playback are still available."
                }
            }
        }
    }

    private func analyze(_ url: URL, id: UUID) {
        analysisTask?.cancel()
        scanRevision = UUID()
        let version = scanRevision
        let archive = fileFrames
        let history = participantHistory
        let mode = detectorMode
        var initialPlan = scanOptions.configuration()
        initialPlan.nativeVideo = benchmarkNativeVideo
        let plan = initialPlan
        activeDevice = scanOptions.device
        frameCount = 0
        maxFaces = 0
        tilts = []
        through = 0
        trace = []
        events = []
        analyzing = true
        recordingMetrics.startVideo(at: CACurrentMediaTime())
        status = "Scanning"
        boxesOnly = false
        analysisTask = Task.detached(priority: scanOptions.speed == .light ? .utility : .userInitiated) { [weak self] in
            do {
                // Recording analysis can wait for the main queue. Live capture
                // uses its own nonblocking mailbox instead.
                let slots = DispatchSemaphore(value: 2)
                var settings = plan
                // A working IOSurface does not guarantee a working model. Try a
                // bundled, consent-cleared control before ingesting any frames.
                if FaceDetector.supportsSurfaces, mode == .reference || mode == .parallel,
                   Bundle.main.url(forResource:"DeviceCheck",withExtension:"png") != nil {
                    let report = MacCheck.run(preference: plan.stage1ComputePreference, includeShoulders: false)
                    let choice = MacCheck.route(plan.stage1ComputePreference, report: report) {
                        MacCheck.run(preference: .automatic, includeShoulders: false)
                    }
                    settings.softwareOnly = choice.1
                    settings.stage1ComputePreference = choice.0
                    settings.landmarkComputePreference = choice.0
                    await self?.publishRoute(choice.0, id:id, version:version)
                }
                try Task.checkCancellation()
                try await Analyzer.scan(url, detector: mode, pipelineConfiguration: settings) { batch in
                    archive.append(batch.frames, cuts: batch.cuts)
                    history.append(batch.frames, cuts: batch.cuts, events: batch.events)
                    let sent = CACurrentMediaTime()
                    slots.wait()
                    DispatchQueue.main.async { [weak self] in
                        defer { slots.signal() }
                        guard let self, self.generation == id, self.scanRevision == version else { return }
                        self.recordingMetrics.receive(batch, sent: sent, at: CACurrentMediaTime())
                        if !batch.events.isEmpty { self.events += batch.events }
                        if !batch.tilts.isEmpty { self.tilts += batch.tilts }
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
                    self.recordingMetrics.finishVideo(at: CACurrentMediaTime(), success: true)
                    self.analyzing = false
                    self.trace = self.recordingTrace(at: self.time)
                    self.status = self.scanSummary
                    if self.postureEnabled { self.startPosePass() }
                }
            } catch {
                let description = error.localizedDescription
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == id, self.scanRevision == version else { return }
                    self.recordingMetrics.finishVideo(at: CACurrentMediaTime(), success: false)
                    self.analyzing = false
                    if self.postureEnabled { self.recordingMetrics.setPosture(.failed) }
                    self.status = "Video analysis unavailable"
                    self.message = "Tracking stopped. \(description) You can still use playback and captions."
                }
            }
        }
    }

    private func publishRoute(_ selected: FaceDetector.ComputePreference, id:UUID, version:UUID) {
        guard generation == id, scanRevision == version else { return }
        activeDevice = selected
    }

    private func scanAudio(_ url: URL, id: UUID) {
        voiceTask?.cancel()
        voiceRevision = UUID()
        let revision = voiceRevision, index = audioTrackIndex
        voice = VoiceTrace()
        recordingMetrics.audio = .scanning
        voiceStatus = "Scanning audio \(index + 1)…"
        voiceTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try await VoiceScan.run(url, trackIndex: index) { points in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == id, self.voiceRevision == revision else { return }
                        self.voice.append(points)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == id, self.voiceRevision == revision else { return }
                    self.recordingMetrics.audio = self.voice.points.isEmpty ? .tooShort : .complete
                    self.voiceStatus = self.voice.points.isEmpty ? "Audio too short" : "Audio track \(index + 1)"
                }
            } catch {
                let detail = error.localizedDescription
                let missing = (error as? AudioReader.Failure) == .noAudio
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == id, self.voiceRevision == revision else { return }
                    self.recordingMetrics.audio = missing ? .noTrack : .failed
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

    func transcribe() { runTranscription(fillGaps: false) }

    func runTranscription(fillGaps: Bool) {
        guard mode == .recording, let url = source?.url, !transcribing, lines.isEmpty || fillGaps else { return }
        transcriptionID = UUID()
        let id = transcriptionID, index = audioTrackIndex
        transcribing = true
        transcriptionTask = Task { [weak self] in
            do {
                let result = try await LocalTranscriber.transcribe(url, trackIndex: index)
                guard let self, self.transcriptionID == id, self.audioTrackIndex == index, !Task.isCancelled else { return }
                self.transcribing = false
                if fillGaps { self.mergeSpeechGaps(result); return }
                self.lines = result
                self.transcriptUndo = TranscriptUndo()
                self.captionsRevised = false
                self.updateCoach(force: true)
                self.message = result.isEmpty ? "No speech found." : "On-device transcript ready. Speakers are unassigned."
            } catch {
                guard let self, self.transcriptionID == id, self.audioTrackIndex == index, !Task.isCancelled else { return }
                self.transcribing = false
                self.message = error.localizedDescription
            }
        }
    }

    func applySpeakerLabels(_ revised: [TranscriptLine]) {
        guard mode == .recording, canEditTranscript, revised.count == lines.count,
              zip(revised, lines).allSatisfy({ new, old in
                  new.start == old.start && new.end == old.end && new.text == old.text &&
                  (new.speaker == old.speaker || (old.speaker.isEmpty &&
                  !new.speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
              }) else {
            message = "The transcript changed. Refresh voice analysis before applying labels."
            return
        }
        guard revised != lines else { return }
        replaceTranscript(revised, resetRoles: true, manual: false)
        message = goalsEnabled ? "Labels applied. Choose the speaker roles under Goal." : "Labels applied."
    }

    func replaceTranscript(_ revised: [TranscriptLine], resetRoles: Bool, manual: Bool) {
        transcriptUndo.record(.init(lines: lines, revised: captionsRevised, me: me, sellers: sellers, buyers: buyers))
        captionsRevised = manual || captionsRevised
        lines = revised
        if resetRoles {
            me = ""
            sellers = []
            buyers = []
            message = goalsEnabled ? "Speaker changed. Check the roles under Goal." : "Speaker changed."
        } else { message = "" }
        updateCoach(force: true)
    }

    @discardableResult
    func correctTranscript(_ edit: TranscriptCorrection, revision: UUID) -> Bool {
        guard canEditTranscript, revision == transcriptRevision else {
            message = "The transcript changed or is still being prepared. Reopen the caption."
            return false
        }
        do {
            let revised = try edit.applying(to: lines, duration: duration)
            guard revised != lines else { return true }
            let resetRoles: Bool
            switch edit {
            case let .replace(i, new):
                resetRoles = lines[i].speaker != new.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            case .speakers: resetRoles = true
            case .split, .mergeWithNext: resetRoles = false
            }
            replaceTranscript(revised, resetRoles: resetRoles, manual: true)
            return true
        } catch { message = error.localizedDescription; return false }
    }

    func undoTranscriptEdit() {
        guard canEditTranscript, let previous = transcriptUndo.undo() else { return }
        lines = previous.lines
        captionsRevised = previous.revised
        me = previous.me
        sellers = previous.sellers
        buyers = previous.buyers
        updateCoach(force: true)
        message = "Previous transcript and speaker roles restored."
    }

    func setCaption(at index: Int, speaker: String, text: String) {
        guard lines.indices.contains(index) else { return }
        let old = lines[index]
        correctTranscript(.replace(index, .init(start: old.start, end: old.end,
                                                speaker: speaker, text: text)), revision: transcriptRevision)
    }

    func bookmark() {
        guard mode != .idle, time.isFinite, time >= 0 else { return }
        marks.append(MomentMark(time: time, label: "Bookmark " + HUDTime.clock(time)))
    }

    func previewTranscript() -> TranscriptPreview? {
        guard canEditTranscript, !lines.isEmpty else { return nil }
        do {
            return TranscriptPreview(revision: transcriptRevision, count: lines.count, data: try TranscriptParser.export(lines))
        } catch { message = error.localizedDescription; return nil }
    }

    func exportTranscript(_ preview: TranscriptPreview) {
        guard canEditTranscript, preview.revision == transcriptRevision else {
            message = "The transcript changed. Preview it again before export."
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Transcript.json"
        panel.message = "Save a plain-text copy of all captions, speaker labels and timestamps."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard canEditTranscript, preview.revision == transcriptRevision else {
            message = "The transcript changed. Preview it again before export."
            return
        }
        do { try preview.data.write(to: url, options: .atomic) }
        catch { message = "Could not export the transcript. " + error.localizedDescription }
    }

    func captions(_ input: URL? = nil, openSetup: Bool = true) {
        guard mode == .recording else { return }
        let url: URL
        if let input { url = input }
        else {
            let panel = NSOpenPanel()
            panel.title = "Open timed transcript"
            panel.allowedContentTypes = ["vtt", "srt", "json"].compactMap { UTType(filenameExtension: $0) }
            guard panel.runModal() == .OK, let picked = panel.url else { return }
            url = picked
        }
        do {
            let parsed = try TranscriptParser.parse(url)
            guard !parsed.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            cancelTranscription()
            captionsRevised = false
            transcriptUndo = TranscriptUndo()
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
        let targets = [previous, time]
        let indexed = targets.map { comparisonFrame($0)?.time }
        compareTimes = zip(targets, indexed).map { $1 ?? $0 }
        compareError = ""
        comparisonUsedReader = false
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
        let requests = times.enumerated().map { FrameExport.requestTime($0.element, indexed: indexed[$0.offset] != nil) }
        comparison = Task {
            do {
                var slots = Array<(image: CGImage, time: Double)?>(repeating: nil, count: times.count)
                let uniqueRequests: [CMTime] = requests.count == 2 && requests[0] == requests[1] ? [requests[0]] : requests
                var nextSlot = 0
                for await item in generator.images(for: uniqueRequests) {
                    try Task.checkCancellation()
                    let requestedTime: CMTime
                    switch item {
                    case let .success(requested, _, _): requestedTime = requested
                    case let .failure(requested, _): requestedTime = requested
                    }
                    let matchedIndices: [Int]
                    if uniqueRequests.count == 1 && requests.count == 2 {
                        matchedIndices = [0, 1]
                    } else if let idx = requests.indices.first(where: { slots[$0] == nil && requests[$0] == requestedTime }) {
                        matchedIndices = [idx]
                    } else {
                        while nextSlot < slots.count && slots[nextSlot] != nil { nextSlot += 1 }
                        matchedIndices = nextSlot < slots.count ? [nextSlot] : []
                    }
                    guard let primaryIdx = matchedIndices.first else { continue }
                    let moment = times[primaryIdx]
                    let result: (image: CGImage, time: Double)
                    do {
                        switch item {
                        case let .success(_, image, actualTime):
                            if indexed[primaryIdx] != nil && !FrameExport.matches(actualTime.seconds, moment) {
                                throw FrameExport.Failure.missing
                            }
                            result = (image, actualTime.seconds)
                        case let .failure(_, error):
                            throw error
                        }
                    } catch {
                        // Some hosts can index a movie but cannot use the still-image
                        // generator. Retry only local media via our timestamped reader.
                        try Task.checkCancellation()
                        guard let url = self.source?.url, url.isFileURL else { throw error }
                        result = try await FrameExport.read(url, at: moment)
                        try Task.checkCancellation()
                        comparisonUsedReader = true
                    }
                    try Task.checkCancellation()
                    guard result.time.isFinite, result.time >= 0,
                          indexed[primaryIdx] == nil || FrameExport.matches(result.time, moment) else {
                        throw FrameExport.Failure.missing
                    }
                    for idx in matchedIndices {
                        slots[idx] = result
                    }
                }
                guard slots.allSatisfy({ $0 != nil }) else { throw FrameExport.Failure.missing }
                for idx in slots.indices {
                    if let resolved = slots[idx] {
                        compareTimes[idx] = resolved.time
                        compareImages.append(resolved.image)
                    }
                }
            } catch {
                if !Task.isCancelled { compareError = error.localizedDescription }
            }
        }
    }

    func comparisonFrame(_ t: Double) -> AnalysisFrame? {
        // 1.4 - 1 can round below the stored 0.4 timestamp. Allow only the
        // roundoff of the original playhead, never an entire frame interval.
        let limit = t + max(1, abs(t) + 1).ulp * 2
        return recordingTrace(at: limit).last
    }

    func replayRecentDelivery() {
        guard mode == .live, !liveEnded, let range = rollingReplay?.window()?.range else {
            message = "Live replay is not available yet."
            return
        }
        // The replay player adds a 1.5 second lead-in and starts on a target.
        replayLive(at: range.lowerBound + min(1.5, (range.upperBound - range.lowerBound) / 2))
    }

    func replayLive(at time: Double) {
        guard mode == .live, !liveEnded, time.isFinite, let range = rollingReplay?.window()?.range,
              range.contains(time) else {
            message = "This moment is outside the live replay buffer."
            return
        }
        choose(.replay)
        replayTarget = time
    }

    func choose(_ choice: DeskSheet, reviewWording: Bool = false, jevAt: Double? = nil,
                coachLine: TranscriptLine? = nil) {
        replayTarget = nil
        self.coachLine = choice == .assistant ? coachLine : nil
        jevFocus = choice == .assistant ? jevAt : nil
        assistantStartsWithWording = choice == .assistant && reviewWording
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
        if choice == .history {
            reloadHistory()
            reviewToEdit = pausedEditor.flatMap { draft in
                history.contains { $0.id == draft.id && $0.updatedAt == draft.updatedAt } ? draft : nil
            }
            pausedEditor = nil
        }
        sheet = choice
        if choice == .sources || choice == .live { refresh(choice) }
    }

    func dismiss() {
        coachLine = nil
        replayTarget = nil
        assistantVoice = []
        assistantEvents = []
        assistantMarkers = []
        sheet = nil
        assistantLines = []
        busy = false
        connectionID = UUID()
        chooserTask?.cancel()
        clearWindowPickerState()
    }

    private func clearWindowPickerState() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
        cursorPicker?.cancel()
        cursorPicker = nil
        pickingWindow = false
        windowThumbnails = [:]
        selectedWindowID = nil
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func pickWindowWithCursor() {
        guard !windows.isEmpty, !pickingWindow else { return }
        pickingWindow = true
        let host = NSApp.windows.first(where: { $0.isVisible && !$0.isSheet })
        let picker = WindowCursorPicker()
        cursorPicker = picker
        picker.begin(windows: windows, hostWindow: host) { [weak self] picked in
            guard let self else { return }
            self.pickingWindow = false
            self.cursorPicker = nil
            if let picked {
                self.selectedWindowID = picked.id
            }
        }
    }

    func refresh(_ choice: DeskSheet, id: String? = nil) {
        chooserTask?.cancel()
        busy = true
        message = ""
        let request = UUID()
        connectionID = request
        let address = endpoint
        if choice == .sources && id == nil { meetings = []; loadedFrom = nil }
        if choice == .live {
            windows = []
            clearWindowPickerState()
        }
        chooserTask = Task {
            defer { if request == connectionID { busy = false } }
            do {
                if choice == .sources {
                    let client = MeetingsClient(baseURL: address)
                    if let id {
                        guard address == loadedFrom else { throw MeetingsClient.Failure.address }
                        let recording = try await client.recording(id: id)
                        guard connectionID == request, sheet == choice, !Task.isCancelled else {
                            if !MeetingsClient.cleanup(recording) { cleanupWarning = true }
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
                    if selectedWindowID == nil { selectedWindowID = result.first?.id }
                    loadWindowThumbnails(result, request: request)
                }
            } catch { if request == connectionID { message = error.localizedDescription } }
        }
    }

    private func loadWindowThumbnails(_ list: [CaptureWindow], request: UUID) {
        thumbnailTask?.cancel()
        guard !list.isEmpty else { return }
        let cap = capture
        thumbnailTask = Task { [weak self] in
            // Capture small in-memory thumbnails up to 4 at a time so the picker grid populates smoothly.
            var index = 0
            while index < list.count {
                guard let self, self.connectionID == request, self.sheet == .live, !Task.isCancelled else { return }
                let batch = Array(list[index..<min(index + 4, list.count)])
                index += batch.count
                await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
                    for win in batch {
                        group.addTask { @MainActor in
                            (win.id, await cap.thumbnail(for: win))
                        }
                    }
                    for await (id, image) in group {
                        guard self.connectionID == request, self.sheet == .live, !Task.isCancelled else { return }
                        if let image {
                            self.windowThumbnails[id] = image
                        }
                    }
                }
            }
        }
    }

    func seekArchivedEvidence(_ anchor: SalesAnchor, in draft: Review) {
        guard mode == .recording, mediaStillMatches, let activeReview, activeReview.id == draft.id,
              activeReview.updatedAt == draft.updatedAt, !transcriptChanged,
              let turn = anchor.resolve(in: lines), turn.start >= 0, turn.start < duration else {
            message = "Reopen the original recording and captions to review this exchange."
            return
        }
        pausedEditor = draft
        dismiss()
        seek(turn.start)
    }

    func seekEvidence(_ seconds: Double) {
        guard mode == .recording, mediaStillMatches, canShowSavedEvidence else {
            message = "Verify the movie and transcript before seeking to evidence."
            return
        }
        dismiss()
        seek(seconds)
    }

    func canRelink(_ review: Review) -> Bool {
        guard mode == .recording, let sourceID, sourceStamp != nil else { return false }
        return SourceIdentity.canLink(review.id, to: sourceID)
    }

    func linkConfirmed(_ review: Review) {
        guard canRelink(review), let sourceID, mediaStillMatches else {
            message = SourceIdentity.Failure.changed.localizedDescription
            return
        }
        do {
            try store.relink(review, to: sourceID)
            reloadHistory()
            restoreReview()
            reviewToEdit = activeReview
        } catch { message = error.localizedDescription }
    }

    func reopen(_ review: Review, file: URL? = nil, captions: URL? = nil) {
        guard mode != .live, sheet == .history, !busy else { return }
        let request = UUID()
        connectionID = request
        busy = true
        message = ""
        chooserTask?.cancel()
        chooserTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.connectionID == request { self.busy = false } }
            do {
                let input: Recording
                if let remote = SourceIdentity.remoteID(review.id) {
                    input = try await MeetingsClient(baseURL: self.endpoint).recording(id: remote, expectedReview: review.id)
                } else if review.id.hasPrefix("file:v2:"), let file {
                    var local = Recording.local(file)
                    if let captions { local.transcript = try await Task.detached { try TranscriptParser.parse(captions) }.value }
                    input = local
                } else { throw SourceIdentity.Failure.unavailable }
                guard self.connectionID == request, self.sheet == .history, !Task.isCancelled else {
                    if !MeetingsClient.cleanup(input) { self.cleanupWarning = true }
                    return
                }
                self.load(input, audioTrackIndex: review.audioTrackIndex, expectedReview: review.id)
            } catch {
                if self.connectionID == request { self.message = error.localizedDescription }
            }
        }
    }

    func save() {
        guard mode != .idle else { return }
        guard !transcriptPending else {
            message = "Wait for transcription to finish before saving."
            return
        }
        guard let sourceID else { message = "Wait for recording verification to finish."; return }
        guard mediaStillMatches else { message = SourceIdentity.Failure.changed.localizedDescription; return }
        guard coach.status != "Updating evidence" && endCoach.status != "Updating evidence" else {
            message = "Please wait until the transcript review finishes."
            return
        }
        if evidenceTrackChanged, var prior = activeReview {
            if goalsEnabled {
                message = "Return to the saved audio track to edit this review. Disable meeting goals to save notes only."
                return
            }
            prior.notes = note
            prior.bookmarks = marks.isEmpty ? nil : marks
            persist(prior, close: true)
            return
        }
        guard !decisionNeedsReview, !additionalNeedsReview else {
            message = "The evidence changed. Check the next step before saving."
            return
        }
        let final = mode == .live ? coach : endCoach
        let saved = history.first { $0.id == sourceID }
        if goalsEnabled, transcriptChanged, saved?.commitment != nil, !removeSavedDecision, !decision.verified {
            message = "Check or remove the saved next step before replacing its transcript."
            return
        }
        // Reopening a recording restores notes, but no speaker assignments.
        // A notes-only save must not erase previously reviewed evidence.
        // Only an explicit caption correction can invalidate markers while roles
        // are unmapped. Reattaching a sidecar or generating labels is not an edit.
        let mapped = (!me.isEmpty || !sellers.isEmpty) && !buyers.isEmpty && final.hasCounterparty
        let preserve = !goalsEnabled || (!captionsRevised && !mapped)
        let markers = preserve ? (saved?.milestones ?? []) : final.milestones
        var review = Review(sourceID: sourceID, title: title, goal: goalsEnabled ? goal : (saved?.goal ?? ""), notes: note, lastPlayed: time,
                            milestones: markers, agreed: goalsEnabled ? agreed : saved?.agreed, bookmarks: marks.isEmpty ? nil : marks)
        review.goalFeedback = goalsEnabled ? GoalCorrection.applicable(goalFeedback, to: markers) : saved?.goalFeedback
        review.coachingFeedback = guidance.merging(saved?.coachingFeedback, lines: lines,
                                                    edited: captionsRevised)
        review.followUp = goalsEnabled ? followUp : saved?.followUp
        review.outcome = saved?.outcome ?? ""
        review.commitment = saved?.commitment
        review.criterion = goalsEnabled ? criterion : saved?.criterion
        review.additionalActions = goalsEnabled ? additionalDecisions.map(\.item) : saved?.additionalActions
        if goalsEnabled {
            review.salesOutcome = salesOutcome
            if removeSavedDecision { review.commitment = nil }
            else if decision.verified { review.commitment = decision }
        }
        review.participantGeneration = saved?.participantGeneration
        review.transcriptDigest = saved?.transcriptDigest
        if mode == .recording { review.audioTrackIndex = audioTrackIndex }
        if mode == .recording, !lines.isEmpty, review.coachingFeedback?.isEmpty == false,
           review.transcriptDigest == nil {
            review.transcriptDigest = currentTranscriptVersion
        }
        if mode == .recording, goalsEnabled, !lines.isEmpty,
           decision.verified || !additionalDecisions.isEmpty || !preserve || saved == nil {
            review.transcriptDigest = currentTranscriptVersion
        }
        if mode == .recording, context.dirty {
            guard participantStore != nil, !unavailableParticipants, !evidenceTrackChanged else {
                message = "Cannot safely update participant history. Reopen the original review."
                return
            }
        }
        persist(review, close: true)
    }

    func persist(_ review: Review, close: Bool = false) {
        do {
            let changes = close && mode == .recording && context.dirty && !evidenceTrackChanged &&
                sourceID == review.id ? context.review : nil
            let saved = try store.commit(review, participants: participantStore, changes: changes,
                                         expected: history.first { $0.id == review.id }?.updatedAt)
            let review = saved.review
            if saved.cleanupPending { message = "Saved. Participant cleanup is pending." }
            if sourceID == review.id {
                if close, mode == .recording, context.dirty, !evidenceTrackChanged {
                    context.dirty = false
                    restoredParticipants = review.participantGeneration
                    if let participantStore {
                        if let key = review.participantGeneration {
                            let snapshot = participantHistory, archive = store
                            Task.detached(priority: .utility) {
                                try? participantStore.cache(history: snapshot, source: review.id, generation: key, archive: archive)
                            }
                        }
                    }
                }
                goalFeedback = review.goalFeedback ?? []
                salesOutcome = review.salesOutcome
                followUp = review.followUpStatus
                if !evidenceTrackChanged {
                    // Only a checked notebook save can establish a new evidence context.
                    // Assigning decision also triggers its didSet, so explicitly clear it on archive edits.
                    let checked = close && goalsEnabled && (mode != .recording || review.transcriptDigest == currentTranscriptVersion)
                    decision = review.commitment ?? SalesCommitment()
                    checkedAgainst = checked && decision.verified ? decisionContext : nil
                    additionalDecisions = (review.additionalActions ?? []).map { action in
                        var draft = AdditionalDecision(action)
                        if checked { draft.checked = context(for: action, primary: false) }
                        return draft
                    }
                    seededDecision = SalesCommitment()
                    removeSavedDecision = false
                }
                agreed = review.agreed
                note = review.notes
            }
            reviewToEdit = nil
            reloadHistory()
            if close { dismiss() }
        } catch { message = error.localizedDescription }
    }

    func deleteReview(_ id: String) {
        do {
            let cleanupPending = try store.delete(id: id)
            if reviewToEdit?.id == id { reviewToEdit = nil }
            if pausedEditor?.id == id { pausedEditor = nil }
            if sourceID == id {
                context = ReviewContext()
                channelReviews = [:]
                restoredParticipants = nil
                unavailableParticipants = false
                clearReviewDraft()
                goal = MeetingCoach.goals[0]
                // Keep the open recording and its per-track transcript edits.
                // Switching tracks must never bring back a deleted decision.
                trackCaptions = trackCaptions.mapValues { old in
                    AudioCaptions(lines: old.lines, revised: old.revised, me: old.me,
                                  sellers: old.sellers, buyers: old.buyers, undo: old.undo,
                                  decision: SalesCommitment(), seed: SalesCommitment(),
                                  checked: nil, extra: [], removing: false)
                }
                updateCoach(force: true)
            }
            reloadHistory()
            if cleanupPending { message = "Deleted. Participant cleanup is pending." }
        }
        catch { message = error.localizedDescription }
    }

    func beginLiveReview(title: String) {
        let chosenGoal = goal, chosenCriterion = criterion
        reset(.live, title: title)
        liveMatchConsent = options.showReactions && options.suggestSpeakers && appAudio && transcribeApp
        speechHasFinal = false
        goal = chosenGoal
        criterion = chosenCriterion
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
        #if DEBUG
        guard FixtureMetricsProbe.permits(window) else {
            message = "This QA monitor accepts only the Telemio fixture window."
            return
        }
        let fixtureFlash = HardwareFlash.permitted(window)
        #endif
        beginLiveReview(title: window.title)
        postureEnabled = includePosture
        let token = generation
        selectedWindow = window
        let processor = Analyzer(readCaptions: recognizeCaptions, includePosture: postureEnabled,
                                 asyncPosture: postureEnabled)
        let liveDetector = LiveFaceDetector()
        stopLiveAnalyzer = {
            processor.stopLiveHelpers()
            liveDetector.stop()
        }
        let wantsSpeech = appAudio && transcribeApp
        let wantsAudio = appAudio
        let voiceInbox = liveVoice
        let speechID = UUID()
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
        var fallbackContext: CIContext?
        let delivery = LiveMailbox { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.drainLiveMailbox(token: token)
                }
            }
        }
        mailbox.close()
        mailbox = delivery
        var lastPreview = -1.0
        var lastPostureSubmit = -Double.infinity
        let wantsPosture = postureEnabled
        overlay = OverlayPanel(session: self)
        startTicker()
        loading = Task { [self] in
            do {
                if micInput != nil {
                    let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                    guard self.generation == token, !Task.isCancelled else { return }
                    if !allowed {
                        micInput = nil
                        self.loseInput(.mic, detail: "Microphone access denied.")
                    }
                }
                if wantsSpeech {
                    do {
                        let speech = try await LiveTranscriber.start(mode: self.options.speechMode, onLines: { [weak self] newLines in
                            self?.receiveSpeech(newLines, id: speechID)
                        }, onError: { [weak self] detail in
                            self?.speechFailed(id: speechID, detail: detail)
                        }, onDraft: { [weak self] draft in
                            self?.receiveSpeechDraft(draft, id: speechID, host: CACurrentMediaTime())
                        }, onMetrics: { [weak self] report in
                            guard let self, self.liveSpeechID == speechID, self.generation == token else { return }
                            self.speechMetrics = report
                        })
                        guard self.generation == token, !Task.isCancelled else { speech.cancel(); return }
                        self.activateSpeech(speech, id: speechID)
                    } catch {
                        guard self.generation == token, !Task.isCancelled else { return }
                        self.loseInput(.speech, detail: (error as? LocalTranscriber.Failure)?.localizedDescription
                            ?? "On-device transcription is unavailable.")
                    }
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
                try await capture.start(window, audio: appInput, microphone: micInput,
                                        optionalFailure: { [weak self] input, detail in
                    guard let self, self.generation == token else { return }
                    self.loseInput(input, detail: detail)
                }, frame: { [weak self] buffer, time, analyzed in
                    do {
                        #if DEBUG
                        fixtureFlash?.observe(buffer, at: time)
                        #endif
                        let prepared = try liveDetector.detect(buffer, orientation: .up, at: time)
                        let packet = try processor.consume(buffer, orientation: .up, at: time, prepared: prepared)
                        guard let packet else { return }
                        analyzed()
                        let aspect = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(CVPixelBufferGetHeight(buffer))
                        // Deliver analysis packet immediately so preview scaling never inflates PTS->UI latency.
                        delivery.send(packet, aspect: aspect)

                        if packet.cut {
                            liveDetector.reset()
                            lastPostureSubmit = -Double.infinity
                        }
                        var didPreview = false
                        if delivery.wantsPreview(packet.frame, after: lastPreview) {
                            let preview = LiveImageScaler.previewImage(from: buffer, maxWidth: 1200) ?? {
                                let ctx = fallbackContext ?? CIContext(options: [.cacheIntermediates: false])
                                fallbackContext = ctx
                                let image = CIImage(cvPixelBuffer: buffer)
                                let scale = min(1, 1200 / image.extent.width)
                                let reduced = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                                return ctx.createCGImage(reduced, from: reduced.extent)
                            }()
                            delivery.sendPreview(preview, for: packet.frame, aspect: aspect)
                            lastPreview = time
                            didPreview = true
                        }
                        replay?.append(buffer, analysis: packet.frame)
                        // Stagger background GPU posture and idle-gap Stage-1 rect refresh across separate frames.
                        var didPosture = false
                        if wantsPosture && !didPreview && time - lastPostureSubmit >= 0.160 - 1e-8 {
                            processor.submitPostureIfDue(buffer, orientation: .up, at: time, faces: packet.frame.faces)
                            lastPostureSubmit = time
                            didPosture = true
                        }
                        if !didPreview && !didPosture {
                            liveDetector.refreshRectanglesIfDue(buffer, orientation: .up, at: time)
                        }
                    } catch {
                        let description = error.localizedDescription
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == token else { return }
                            self.stopLive(reason: description)
                        }
                    }
                }, failure: { [weak self] error in
                    guard let self, self.generation == token else { return }
                    self.stopLive(reason: error)
                })
                #if DEBUG
                if self.generation == token, !self.liveEnded {
                    self.fixtureMetrics = FixtureMetricsProbe.start(window: window, now: CACurrentMediaTime())
                    self.fixtureMetrics?.flash = fixtureFlash
                }
                #endif
            } catch {
                if self.generation == token { self.stopLive(reason: error.localizedDescription) }
            }
        }
    }

    func loseInput(_ input: LiveInput, detail: String) {
        guard mode == .live, !liveEnded else { return }
        rollingReplay?.disable(input)
        if input == .mic || input == .app { guidance.delivery.reset() }
        switch input {
        case .mic:
            microphone.append(liveMic.close(), live: true)
            micAudio = false
        case .app, .speech:
            liveMatchConsent = false
            reactionFeed.reset(clearHistory: true)
            if input == .app {
                voice.append(liveVoice.close(), live: true)
                appAudio = false
            }
            transcribeApp = false
            clearLiveSpeech(cancel: true)
        }
        message = [message, detail].filter { !$0.isEmpty }.joined(separator: " ")
    }

    func discardInvalidPreview(canDisplay: (Double) -> Bool) {
        if let preview = livePreview, !canDisplay(preview.frame.time) {
            livePreview = nil
        }
        if let draftTime, !canDisplay(draftTime) {
            proposedCaption = ""
            self.draftTime = nil
        }
    }

    func applyPreview(_ update: LiveMailbox.PreviewUpdate) {
        guard mode == .live, !liveEnded else { return }
        if case .replace(let preview) = update {
            if let preview {
                guard preview.aspect == aspect, preview.frame.sourceEpoch == currentFrame?.sourceEpoch else { livePreview = nil; return }
                if let current = livePreview, preview.frame.time < current.frame.time { return }
            }
            livePreview = preview
        }
    }

    func receive(_ entry: LiveMailbox.Entry) {
        guard mode == .live, !liveEnded else { return }
        let packet = entry.packet
        if case .replace(let preview) = entry.preview { livePreview = preview }
        if let preview = livePreview, preview.aspect != entry.aspect ||
            preview.frame.sourceEpoch != packet.frame.sourceEpoch ||
            (packet.cut && preview.frame.time < packet.frame.time) { livePreview = nil }
        if let captionError = packet.captionError { message = captionError }
        if self.aspect != entry.aspect { self.aspect = entry.aspect }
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
        var updatedTrace = trace
        if let firstFresh = updatedTrace.firstIndex(where: { time - $0.time <= 3 }) {
            if firstFresh > 0 { updatedTrace.removeFirst(firstFresh) }
        } else {
            updatedTrace.removeAll(keepingCapacity: true)
        }
        participantHistory.append([packet.frame], cuts: packet.cut ? [packet.frame.time] : [], events: entry.events)
        if packet.cut { reactionFeed.reset(clearHistory: true) }
        if canSuggestSpeaker { reactionFeed.append(packet.frame, cut: packet.cut) }
        updatedTrace.append(packet.frame)
        trace = updatedTrace
        status = "Live  ·  faces \(packet.frame.faces.count)  ·  \(Int(packet.costMS)) ms analysis"
        if packet.clearCaption || packet.captionError != nil {
            proposedCaption = ""
            draftTime = nil
        } else if let caption = entry.caption {
            proposedCaption = caption.text
            draftTime = caption.time
        }
        if packet.cut { tilts = [] }
        if !packet.tilts.isEmpty { tilts = Array((tilts + packet.tilts).suffix(64)) }
        if !entry.events.isEmpty { events = Array((events + entry.events).suffix(200)) }
    }

    func activateSpeech(_ speech: LiveSpeechTask, id: UUID) {
        guard mode == .live, !liveEnded else { speech.cancel(); return }
        clearLiveSpeech(cancel: true)
        liveSpeechID = id
        liveSpeech = speech
    }

    private func clearLiveSpeech(cancel: Bool) {
        liveSpeechID = nil
        speechDeadline?.cancel()
        speechDeadline = nil
        if cancel { liveSpeech?.cancel() }
        liveSpeech = nil
        speechDraft = ""
        speechDraftHost = nil
        finalizingTranscript = false
    }

    func receiveSpeechDraft(_ text: String, id: UUID, host: Double) {
        guard liveSpeechID == id, !liveEnded, host.isFinite else { return }
        speechDraft = text
        speechDraftHost = text.isEmpty ? nil : host
    }

    func expireDrafts(host: Double) {
        if let draftTime, time - draftTime >= 3 {
            proposedCaption = ""
            self.draftTime = nil
        }
        if let speechDraftHost, host - speechDraftHost >= 3 {
            speechDraft = ""
            self.speechDraftHost = nil
        }
    }

    func receiveSpeech(_ cues: [TranscriptLine], id: UUID) {
        guard liveSpeechID == id else { return }
        speechDraft = ""
        speechDraftHost = nil
        let prior = lines.count
        appendLiveTranscript(cues)
        if lines.count > prior { speechHasFinal = true }
    }

    func speechFailed(id: UUID, detail: String) {
        guard liveSpeechID == id else { return }
        if liveEnded {
            clearLiveSpeech(cancel: true)
            status = "Capture ended · check the last caption"
            message = [message, detail].filter { !$0.isEmpty }.joined(separator: " ")
        } else {
            loseInput(.speech, detail: detail)
        }
    }

    private func finishSpeech() {
        speechDraft = ""
        speechDraftHost = nil
        guard let speech = liveSpeech, let id = liveSpeechID else { return }
        finalizingTranscript = true
        status = "Finishing on-device transcript"
        speechDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.speechFailed(id: id, detail: "The final speech result timed out. Check for missing captions.")
        }
        speech.finish { [weak self] in
            guard let self, self.liveSpeechID == id else { return }
            self.clearLiveSpeech(cancel: false)
            self.status = "Capture ended · review before leaving"
        }
    }

    // Speech estimates stay unassigned. Only a confirmed speaker label can
    // supply evidence for a meeting objective.
    func appendLiveTranscript(_ batch: [TranscriptLine]) {
        guard mode == .live, !liveEnded || finalizingTranscript else { return }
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
        expireDrafts(host: CACurrentMediaTime())
        guard !proposedCaption.isEmpty, !liveEnded else { return }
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

    // Speech can finish only the PCM it has already received. Capture stop
    // immediately invalidates any in-flight conversions, even on revocation.
    nonisolated static func liveStopMessage(reason: String?, recognizing: Bool,
                                            capture: LiveMetrics.Capture?) -> String {
        let stopped = reason.map { "Live capture stopped. " + $0 } ?? ""
        guard recognizing, let pending = capture?.appAudioPackets?.inFlight, pending > 0 else {
            return stopped
        }
        let warning = "App audio was still processing at stop. Check the transcript for missing final words."
        return stopped.isEmpty ? warning : stopped + " " + warning
    }

    func stopLive(reason: String? = nil) {
        guard mode == .live, !liveEnded else { return }
        #if DEBUG
        fixtureMetrics?.ended(interrupted: reason != nil)
        fixtureMetrics = nil
        #endif
        finalLiveMetrics = liveMetricsSnapshot()
        generation = UUID()
        loading?.cancel()
        timer?.invalidate()
        timer = nil
        overlay?.hide()
        overlay = nil
        selectedWindow = nil
        livePreview = nil
        trace = []
        participantHistory.close()
        context = ReviewContext()
        selected = nil
        mailbox.close()
        mailbox = LiveMailbox()
        stopLiveAnalyzer?()
        stopLiveAnalyzer = nil
        rollingReplay?.stop()
        rollingReplay = nil
        liveEnded = true
        guidance.stop()
        coachLine = nil
        replayTarget = nil
        proposedCaption = ""
        draftTime = nil
        liveShoulders = ShoulderHistory()
        voice.append(liveVoice.close(), live: true)
        microphone.append(liveMic.close(), live: true)
        status = "Capture ended · review before leaving"
        sheet = nil
        assistantLines = []
        capture.stop()
        message = Self.liveStopMessage(reason: reason, recognizing: liveSpeech != nil,
                                       capture: finalLiveMetrics?.capture)
        finishSpeech()
    }
}

extension Session {
    /// Language analysis is a separate consumer of finalized turns, independent of goals.
    private func refreshExpressions() {
        reactionScan?.cancel()
        extracted = []
        coachTurns = []
        let input = lines, version = transcriptRevision
        guard !input.isEmpty else { return }
        if input.count <= 12 {
            coachTurns = ConversationCoach.turns(input)
            extracted = ReactionExtractor.events(in: input)
            return
        }
        reactionScan = Task.detached(priority: .utility) { [weak self] in
            let turns = ConversationCoach.turns(input)
            let result = ReactionExtractor.events(in: input)
            guard !Task.isCancelled else { return }
            await self?.publishExpressions(result, turns: turns, revision: version)
        }
    }

    private func publishExpressions(_ values: [ReactionEvent], turns: [ConversationCoach.Turn], revision: UUID) {
        guard revision == transcriptRevision else { return }
        coachTurns = turns
        extracted = values
    }

    private func restoreParticipants(_ saved: Review) {
        guard let key = saved.participantGeneration, !evidenceTrackChanged,
              let participantStore, restoredParticipants != key else { return }
        do {
            let savedReview = try participantStore.read(source: saved.id, generation: key)
            context = ReviewContext(review: savedReview)
            restoredParticipants = key
        } catch {
            unavailableParticipants = true
            message = "Saved reactions are unavailable. The original history is unchanged."
        }
    }

    /// A face reference is scoped to one sampled instant within this verified media.
    /// The engine creates new epochs on every scan. Use the original frame and overlap
    /// when reattaching instead of treating a random epoch as a durable identifier.
    private func matchesSample(_ item: ReactionEvent) -> Bool {
        guard let id = item.track, let time = item.sampleTime, let box = item.box else { return false }
        let frame: AnalysisFrame?
        if mode == .recording { frame = fileFrames.exact(at: time)?.frame }
        else { frame = trace.first { $0.time == time } }
        guard let face = frame?.faces.first(where: { $0.id == id }) else { return false }
        let common = box.intersection(face.box)
        guard !common.isNull else { return false }
        let area = common.width * common.height
        let union = box.width*box.height + face.box.width*face.box.height - area
        return union > 0 && area >= 0.7 * union
    }

    var graphGeneration: String? {
        guard mode == .recording, !evidenceTrackChanged, let key = restoredParticipants, activeReview?.participantGeneration == key else { return nil }
        return key
    }

    func archivedGraph(for track: Int, end: Double, span: Double, anchor: Double) async -> ParticipantHistory.Window? {
        guard let sourceID, let participantStore, let key = graphGeneration, !playing else { return nil }
        let result = await Task.detached(priority: .utility) {
            try? participantStore.window(source: sourceID, generation: key, track: track,
                                          at: end, seconds: span, columns: 290, anchor: anchor)
        }.value
        guard !Task.isCancelled, sourceID == self.sourceID, key == graphGeneration else { return nil }
        return result
    }

    var reviewedReactions: [ReactionEvent] {
        if let reactionCache { return reactionCache }
        var base = ReactionTimeline.visible(suggestions: extracted, review: context.review,
                                             lines: lines, through: Double.greatestFiniteMagnitude)
        for i in base.indices {
            if let anchor = base[i].anchor,
               let link = context.review.links.first(where: { $0.anchor == anchor }) {
                base[i].track = link.track
                base[i].sampleTime = link.sampleTime
                base[i].box = link.box
            }
        }
        reactionCache = base
        return base
    }

    var speakerLinkScope: SpeakerLinker.Scope {
        .init(generation: generation, scan: scanRevision, voice: voiceRevision,
              transcript: transcriptRevision, track: audioTrackIndex)
    }
    var speakerLinkFrames: RecordedFrameStore { fileFrames }
    var speakerLinks: [TurnLink] { context.review.links }
    @discardableResult func commitSpeakerLink(_ change: SpeakerLinker.Change) -> Bool {
        guard mode == .recording, !seekPending, mediaStillMatches, !evidenceTrackChanged,
              let updated = change.applying(to: context.review, scope: speakerLinkScope,
                                            lines: lines, frames: fileFrames) else { return false }
        context.change { $0 = updated }
        return true
    }

    func acceptAssistantWording(_ wording: AssistantWording, revision: UUID) -> Bool {
        guard sheet == .assistant, mode != .idle, !liveEnded, revision == transcriptRevision || mode == .live,
              (mode == .recording ? lines : assistantLines).contains(wording.line),
              let event = wording.accepted(in: lines, through: mode == .recording ? duration : time,
                                           live: mode == .live, prior: context.review)
        else { return false }
        context.change { $0.edits.append(event) }
        return true
    }

    var searchReactions: [SearchReaction] {
        reviewedReactions.compactMap { event in
            guard event.decision == .accepted, mode != .live || (event.end <= time && time - event.end <= 30)
            else { return nil }
            guard event.track != nil else { return SearchReaction(event: event, epoch: nil) }
            guard matchesSample(event), let t = event.sampleTime,
                  let frame = mode == .recording ? fileFrames.exact(at: t)?.frame : trace.first(where: { $0.time == t })
            else { return nil }
            return SearchReaction(event: event, epoch: frame.sourceEpoch)
        }
    }

    var reactionEvents: [ReactionEvent] { reactionEvents(through: time) }
    private func reactionEvents(through cutoff: Double) -> [ReactionEvent] {
        reviewedReactions.compactMap { item in
            guard item.valid, item.end <= cutoff + 0.000001, mode != .live || time - item.end <= 30 else { return nil }
            var copy = item
            if item.track != nil && !matchesSample(item) { copy.track = nil }
            return copy
        }
    }

    func reactions(for track: Int?, through cutoff: Double? = nil) -> [ReactionEvent] {
        let values = reactionEvents(through: mode == .recording ? (cutoff ?? time) : time)
        guard let track else { return values }
        guard let frame = currentFrame, frame.faces.contains(where: { $0.id == track }) else { return [] }
        return values.filter {
            guard $0.track == track, let sample = $0.sampleTime else { return false }
            let reference = mode == .recording ? fileFrames.exact(at: sample)?.frame : trace.first { $0.time == sample }
            return reference != nil && reference?.sourceEpoch == frame.sourceEpoch
        }
    }

    var canUndoReaction: Bool { !context.undo.isEmpty }
    var hasParticipantChanges: Bool { context.dirty }
    func undoReaction() { context.undoLast() }

    func reviewReaction(_ event: ReactionEvent, decision: ReactionDecision,
                        label: ReactionLabel? = nil, topic: String? = nil) {
        guard decision != .suggested, var updated = reactionEvents.first(where: { $0.id == event.id }) else { return }
        updated.decision = decision
        if let label, label != updated.label { updated.label = label; updated.evidence = .reviewer }
        if let topic, topic != updated.topic {
            updated.topic = String(topic.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            updated.evidence = .reviewer
        }
        if updated.anchor != nil {
            updated.track = nil
            updated.box = nil
            updated.sampleTime = nil
        }
        context.change { draft in
            draft.edits.removeAll { $0.id == event.id }
            draft.edits.append(updated)
        }
    }

    func annotateReaction(_ label: ReactionLabel, topic: String, track: Int?) {
        guard mode != .idle, !liveEnded, time.isFinite, time > 0, !seekPending else { return }
        var event = ReactionEvent(id: UUID().uuidString, start: max(0, time - 1), end: time,
                                label: label, topic: String(topic.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)),
                                evidence: .reviewer, anchor: nil, decision: .accepted)
        if let id = track {
            guard let frame = currentFrame, let face = frame.faces.first(where: { $0.id == id }),
                  abs(frame.time - time) <= 0.35 else { message = "Select a visible track at this moment."; return }
            event.track = id
            event.sampleTime = frame.time
            event.box = face.box
        }
        context.change { $0.edits.append(event) }
    }

    func linkReaction(_ event: ReactionEvent, to track: Int?) {
        guard let present = reactionEvents.first(where: { $0.id == event.id }),
              let anchor = present.anchor, anchor.resolve(in: lines) != nil else { return }
        var link: TurnLink?
        if let id = track {
            guard !seekPending, let frame = currentFrame, let face = frame.faces.first(where: { $0.id == id }),
                  abs(frame.time - time) < 0.35, frame.time >= anchor.start, frame.time <= anchor.end + 1 else {
                message = "Pause at the end of the statement and select the visible speaker."
                return
            }
            link = TurnLink(anchor: anchor, track: id, sampleTime: frame.time, box: face.box)
        }
        context.change { draft in
            draft.links.removeAll { $0.anchor == anchor }
            if let link { draft.links.append(link) }
        }
    }
}
