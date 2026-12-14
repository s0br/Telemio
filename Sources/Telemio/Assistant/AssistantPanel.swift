import SwiftUI

/// Positive ranges look back from the frozen playhead. Only a recorded
/// source can include later turns, and the preview names the actual range.
struct AssistantWindow {
    static let whole = -1, opening = -2, focused = -3
    let playhead: Double
    let duration: Double?
    let focus: TranscriptLine?
    let live: Bool

    init(time: Double, duration: Double?, live: Bool, focus: TranscriptLine? = nil) {
        playhead = time.isFinite && time >= 0 ? time : 0
        self.duration = !live && duration?.isFinite == true && (duration ?? 0) > 0 ? duration : nil
        self.focus = focus
        self.live = live
    }

    var initial: Int {
        if focus != nil { return Self.focused }
        guard let duration, playhead == 0 else { return 120 }
        return duration > 120 ? Self.opening : Self.whole
    }
    func end(_ range: Int) -> Double {
        if range == Self.focused, let focus, focus.end.isFinite, focus.end > 0 {
            return min(duration ?? playhead, focus.end)
        }
        guard let duration else { return playhead }
        if range == Self.whole { return duration }
        if range == Self.opening { return min(120, duration) }
        return playhead
    }
    func excerpt(_ lines: [TranscriptLine], range: Int) -> AssistantExcerpt {
        if range == Self.focused {
            let match = focus.flatMap { CoachRouting.anchor($0, in: lines, through: duration ?? playhead, live: live) }
            return AssistantExcerpt(match.map { [$0] } ?? [], through: end(range), seconds: 0)
        }
        return AssistantExcerpt(lines, through: end(range), seconds: max(0,range))
    }
}

@MainActor
struct AssistantPanel: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("assistant.model") private var modelID = ""
    @AppStorage("assistant.effort") private var effort = ""
    @AppStorage("assistant.planNoticeSeen") private var noticeSeen = false
    @AppStorage("assistant.localEngine") private var local = false
    @AppStorage("assistant.localPort") private var port = "8080"
    @AppStorage("assistant.localAlias") private var alias = "local"
    @State private var signals: AssistantSignals?
    @State private var sentSignals: AssistantSignals?
    @State private var showSignals = false
    @State private var includeSignals = false
    @State private var welcome = false
    @State private var accounts: [ChatGPTAccess.Profile] = []
    @State private var account = ""
    @State private var models: [AssistantModel] = []
    @State private var excerpt: AssistantExcerpt
    @State private var excluded = Set<Int>()
    @State private var range = 120
    private static let meetingPrompt = "What did we agree to, and which questions are still open?"
    private static let coachingPrompt = "How can I follow up on a pricing objection?"
    @State private var question = Self.meetingPrompt
    @State private var wording = false
    @State private var topic = ""
    @State private var suggestions: [AssistantWording]?
    @State private var accepted = Set<String>()
    @State private var previewed: AssistantApproval?
    @State private var sourceChanged = false
    @State private var approved: AssistantApproval?
    @State private var answer = ""
    @State private var sent: AssistantExcerpt?
    @State private var message = ""
    @State private var operation: Task<Void, Never>?
    @State private var operationID = UUID()
    @State private var activity = ""
    @State private var snapshot: [TranscriptLine]
    @State private var window: AssistantWindow
    @State private var justQuestion = false
    // Persist the local-server preference. ChatGPT requires a choice in this
    // sheet before even the model catalog can be requested.
    @State private var deviceChoice: Bool?
    private var device: Bool { deviceChoice ?? !local }
    @State private var jev = false
    @State private var jevSource: UUID
    @State private var jevUsage: JevUsage?
    @State private var jevSelection: [TranscriptLine]?
    private let jevFocus: Double
    private var cutoff: Double { window.end(range) }
    private var standalone: Bool { !wording && justQuestion }
    private var engine: String { jev ? "Jev" : device ? "Mac" : local ? "Server" : "ChatGPT" }
    let allowLogin: Bool
    let canSeek: Bool
    let onSeek: (Double) -> Void
    private let events: [MotionEvent]
    private let voice: [VoicePoint]
    private let milestones: [Milestone]
    private let live: Bool
    private let revision: UUID?
    private let onAccept: ((AssistantWording, UUID) -> Bool)?

    init(lines: [TranscriptLine], time: Double, recordingDuration: Double? = nil,
         startWithWording: Bool = false, jevAt: Double? = nil, coachLine: TranscriptLine? = nil,
         allowLogin: Bool = true,
         canSeek: Bool = true, onSeek: @escaping (Double) -> Void,
         events: [MotionEvent] = [], voice: [VoicePoint] = [], milestones: [Milestone] = [],
         live: Bool = false, revision: UUID? = nil, onAccept: ((AssistantWording, UUID) -> Bool)? = nil) {
        self.revision = revision
        _jevSource = State(initialValue: revision ?? UUID())
        _jev = State(initialValue: coachLine == nil && jevAt != nil)
        jevFocus = coachLine?.start ?? jevAt ?? time
        self.onAccept = onAccept
        self.events = events
        self.voice = voice
        self.milestones = milestones
        self.live = live
        _wording = State(initialValue: coachLine == nil && startWithWording)
        _deviceChoice = State(initialValue: coachLine != nil || startWithWording ? true : nil)
        _question = State(initialValue: coachLine == nil ? Self.meetingPrompt : CoachRouting.followUp)
        _snapshot = State(initialValue: lines)
        let length = recordingDuration.flatMap { duration in
            duration > 0 && duration.isFinite ? duration : lines.lazy.map(\.end).filter(\.isFinite).max()
        }
        let scope = AssistantWindow(time: time, duration: canSeek ? length : nil, live: live, focus: coachLine)
        _window = State(initialValue: scope)
        _range = State(initialValue: scope.initial)
        _excerpt = State(initialValue: scope.excerpt(lines, range: scope.initial))
        self.allowLogin = allowLogin
        self.canSeek = canSeek
        self.onSeek = onSeek
    }

    private var profile: ChatGPTAccess.Profile? { accounts.first { $0.id == account } }
    private var model: AssistantModel? { models.first { $0.id == modelID } }
    private var busy: Bool { operation != nil }
    private var loadingModels: Bool { busy && activity == "Loading models" }

    /// The preview, consent checkbox and dispatch all resolve the same selection.
    struct Selection {
        let excerpt: AssistantExcerpt
        let excluded: Set<Int>
        let cutoff: Double
        let signals: AssistantSignals?
        let question: String
        let destination: AssistantApproval.Destination?
        var topic: String? = nil
        var standalone = false

        var selected: AssistantExcerpt {
            if standalone { return .standalone }
            return AssistantExcerpt(excerpt.lines.indices.filter { !excluded.contains($0) }.map { excerpt.lines[$0] },
                             through: cutoff, seconds: 0)
        }

        // Compute only for an explicitly chosen, configured cloud destination.
        var chatGPTBytes: Int? {
            guard case .chatGPT = destination else { return nil }
            return draft?.request.httpBody?.count ?? 0
        }

        // Use the real serialized prompt, including citation IDs and signal
        // text. Constructing this value never starts inference.
        var tooLongForDevice: Bool {
            do {
                _ = try DeviceAssistant(selected, signals: signals, question: question, topic: topic)
                return false
            } catch DeviceAssistant.Failure.size {
                return true
            } catch {
                return false
            }
        }

        var draft: AssistantApproval? {
            guard let destination else { return nil }
            return try? AssistantApproval(selected, signals: signals, question: question, destination: destination, topic: topic)
        }

        func canSend(approved: AssistantApproval?, busy: Bool) -> Bool {
            !busy && approved?.matches(draft) == true
        }

        func canSend(previewed: AssistantApproval?, approved: AssistantApproval?, busy: Bool) -> Bool {
            previewed?.matches(approved) == true && canSend(approved: approved, busy: busy)
        }

        var label: String {
            if standalone { return "Question only" }
            var parts: [String] = []
            let count = excerpt.lines.count - excluded.count
            if count > 0 { parts.append("\(count) " + (count == 1 ? "line" : "lines")) }
            if let signals { parts.append("\(signals.rows.count) signals") }
            return parts.isEmpty ? "selection" : parts.joined(separator: " + ")
        }

        static func resolve(local: Bool, port: String, alias: String, profile: ChatGPTAccess.Profile?,
                            model: AssistantModel?, effort: String) -> AssistantApproval.Destination? {
            if local {
                guard let target = try? LocalModel(port: port, model: alias) else { return nil }
                return .local(target)
            }
            guard let model, let profile, profile.connected else { return nil }
            return .chatGPT(account: profile.id, model: model, effort: effort)
        }
    }

    private var lineCount: Int { excerpt.lines.count - excluded.count }
    private var destination: AssistantApproval.Destination? {
        if device { return nil }
        return Selection.resolve(local: local, port: port, alias: alias, profile: profile, model: model, effort: effort)
    }
    private var selection: Selection {
        Selection(excerpt: excerpt, excluded: excluded, cutoff: cutoff, signals: !wording && !standalone && includeSignals ? signals : nil,
                  question: question, destination: destination, topic: wording ? topic : nil, standalone: standalone)
    }
    private var destinationReady: Bool { destination != nil }
    private var canSend: Bool {
        !sourceChanged && selection.canSend(previewed: previewed, approved: approved, busy: busy)
    }
    private var draft: AssistantApproval? { sourceChanged ? nil : selection.draft }
    private var selectionLabel: String { selection.label }

    var body: some View {
        // Keep preview and consent in the same view lifetime as the selection.
        // A separate sheet can capture the old draft before SwiftUI re-renders.
        VStack(spacing: 0) {
            if jev && !sourceChanged {
                JevPanel(lines: jevSelection ?? snapshot, through: window.duration ?? window.playhead, focus: jevFocus,
                         source: jevSource, live: live, canSeek: canSeek, onSeek: onSeek) {
                    jev = false
                    jevSelection = nil
                }
            } else if let current = previewed {
                reviewRequest(current)
            } else {
                editor
            }
        }
        .padding(20).frame(width: 864, height: 610).background(HUDStyle.panel).tint(HUDStyle.aqua)
        .task(id: jev) {
            // Read only local limits. Credentials and inference stay behind review.
            jevUsage = nil
            if !jev { jevUsage = try? await JevClient.shared.usage() }
        }
        .task(id: engine) {
            guard !jev, !local, !device, !sourceChanged else { return }
            do {
                try await loadProfiles()
                if profile?.connected == true { run("Loading models") { try await loadModels() } }
            } catch { if !Task.isCancelled { show(error) } }
        }
        .onChange(of: revision) { _, _ in
            // Live uses a frozen excerpt. Newly finalized turns do not change
            // its contents, and acceptance rechecks the cited line and age.
            if !live {
                stop()
                sourceChanged = true
                jev = false
                message = "The transcript changed. Reopen Ask AI to select current turns."
            }
        }
        .onDisappear(perform: stop)
        .alert("You’re using your ChatGPT plan", isPresented: $welcome) {
            Button("Got it") { noticeSeen = true }
        } message: {
            Text("Eligible requests use your plan or available credits. Manage app access and limits in ChatGPT settings.")
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Ask about this meeting", systemImage: "text.bubble").font(.title2.weight(.semibold))
                Picker("Destination", selection: Binding(get: { engine }, set: { changeDestination($0) })) {
                    Text("ChatGPT").tag("ChatGPT")
                    Text("On Mac").tag("Mac")
                    Text("Local server").tag("Server")
                    Text("Jev").tag("Jev")
                }.pickerStyle(.segmented).labelsHidden().frame(width: 314).disabled((busy && !loadingModels) || sourceChanged)
                    .accessibilityIdentifier("assistant.provider")
                Spacer()
                if busy {
                    ProgressView().controlSize(.small)
                    Text(activity).font(.callout)
                    Button("Cancel", action: stop)
                }
                Button("Close") { stop(); dismiss() }.accessibilityIdentifier("assistant.close").keyboardShortcut(.cancelAction)
            }
            Group {
                if device {
                    Text(DeviceAssistant.available ? "Apple Intelligence runs on this Mac. No account or server needed." :
                            DeviceAssistant.Failure.unavailable.rawValue).font(.callout).foregroundStyle(.secondary)
                } else if local { localControls } else { accountControls }
            }.disabled(busy)
            if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(HUDStyle.gold).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(alignment: .top, spacing: 16) {
                sourceList.frame(width: 352).disabled(busy)
                Divider()
                responseView
            }
            Divider()
            promptEditor
            requestControls
            Text(device ? "Only the selected text is processed on this Mac. No audio or video is included." :
                 "Review the exact request before sending. Audio and video stay on this Mac." + (local ? "" : " ChatGPT may use plan credits."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    // Choosing a suggestion changes the editor. Dispatch still needs the
    // existing local action or an exact preview and separate consent.
    private func changeDestination(_ next: String, routeSelection: Bool = false) {
        guard !sourceChanged, !busy || loadingModels, next != engine else { return }
        if loadingModels { stop() }
        if next == "Jev" {
            // An overlapping speaker can share the same timestamp. Constrain
            // the Jev picker to the checked row instead of looking up by time.
            jevSelection = routeSelection || range == AssistantWindow.focused ? selection.selected.lines : nil
        }
        invalidateSelection()
        showSignals = false
        models = []
        if next == "Jev" { jev = true; return }
        deviceChoice = next == "Mac"
        if next != "Mac" { local = next == "Server" }
    }

    private var promptEditor: some View {
        HStack {
            Picker("Task", selection: $wording) {
                Text("Question").tag(false)
                Text("Wording").tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 190)
                .accessibilityIdentifier("assistant.task")
                .onChange(of: wording) { _, _ in
                    invalidateSelection()
                    showSignals = false
                }
            if wording {
                TextField(device ? "Optional topic · leave blank for all checked captions" :
                            "Topic as it appears in the caption, up to 80 characters", text: $topic)
                    .accessibilityIdentifier("assistant.topic")
                    .onChange(of: topic) { _, _ in clearAnswer() }
            } else {
                TextField(standalone ? "Ask a sales coaching question" : "Ask about the selected evidence", text: $question, axis: .vertical)
                    .accessibilityIdentifier("assistant.question")
                    .lineLimit(1...3).onChange(of: question) { _, _ in clearAnswer() }
            }
        }.textFieldStyle(.roundedBorder).disabled((busy && !loadingModels) || sourceChanged)
    }

    private var guidance: String? {
        if sourceChanged { return "The transcript changed. Reopen Ask AI." }
        if busy { return activity + "…" }
        if device {
            if !DeviceAssistant.available { return "Choose another destination or enable Apple Intelligence." }
        } else if local {
            if !destinationReady { return "Check the server port and model alias." }
        } else if profile?.connected != true {
            return allowLogin ? "Choose Continue with ChatGPT, or use On Mac." : "Sign in before capture, or use On Mac."
        } else if model == nil { return "Load available models to continue." }
        if !standalone && lineCount == 0 && selection.signals == nil {
            return wording ? "Select a caption to review." : "Select captions, include signals or choose Just my question."
        }
        if wording {
            let value = topic.trimmingCharacters(in: .whitespacesAndNewlines)
            if (!device && value.isEmpty) || value.count > 80 { return "Enter the topic as it appears in the selected captions." }
        } else {
            let value = question.trimmingCharacters(in:.whitespacesAndNewlines)
            if value.isEmpty { return "Type a question." }
            if value.utf8.count > 4096 { return "Shorten the question to 4,096 bytes." }
        }
        if device && selection.tooLongForDevice { return DeviceAssistant.Failure.size.rawValue }
        if !device && draft == nil { return "Check the topic, model settings and selection size." }
        return nil
    }

    private var requestControls: some View {
        HStack(spacing: 12) {
            if let guidance {
                Label(guidance, systemImage: busy ? "clock" : "info.circle")
                    .foregroundStyle(HUDStyle.gold).accessibilityIdentifier("assistant.next")
            } else {
                Text(selectionLabel + (standalone ? "" : "  ·  through " + Self.clock(cutoff)))
                    .foregroundStyle(HUDStyle.aqua).accessibilityIdentifier("assistant.selection")
            }
            Spacer()
            Button(device ? "Ask on this Mac" : "Review & send…") {
                guard !busy, !sourceChanged else { return }
                if device { askOnDevice() }
                else if let current = draft {
                    approved = nil
                    previewed = current
                }
            }.keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent).foregroundStyle(.black).disabled(guidance != nil)
                .accessibilityIdentifier(device ? "assistant.device" : "assistant.preview")
        }.font(.callout)
    }

    private func reviewRequest(_ current: AssistantApproval) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if current.matches(draft) {
                Text(local ? "Review local server request" : "Review ChatGPT request").font(.title2.bold())
                if let profile, current.account != nil { Text(verbatim: profile.label) }
                Text(selectionLabel + "  ·  " + (wording ? topic : question)).lineLimit(3).textSelection(.enabled)
                Text(verbatim: "POST " + (current.request.url?.absoluteString ?? "") + "\n" + current.headers)
                    .font(.system(.caption, design: .monospaced))
                Text("Exact JSON body, excluding authentication and transport headers.").font(.caption)
                ScrollView {
                    Text(verbatim: current.preview).accessibilityIdentifier("assistant.payload")
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
                }
                Toggle(local ? "I have permission to send this request to my local server." :
                        "I have permission to send this request to OpenAI.",
                       isOn: Binding(get: { approved?.matches(current) == true }, set: { approved = $0 ? current : nil }))
                    .toggleStyle(.checkbox).accessibilityIdentifier("assistant.consent")
            } else {
                Text("Your selection changed. Go back and review the new request.")
                Spacer()
            }
            HStack {
                Button("Back") { approved = nil; previewed = nil }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("assistant.done")
                Spacer()
                Button(local ? "Send to 127.0.0.1" : "Send to OpenAI") {
                    guard canSend else { return }
                    ask()
                }.buttonStyle(.borderedProminent).foregroundStyle(.black).disabled(!canSend)
                    .accessibilityIdentifier("assistant.send").keyboardShortcut(.return, modifiers:.command)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func askOnDevice() {
        guard device, !busy, !sourceChanged else { return }
        do {
            let input = selection
            let call = try DeviceAssistant(input.selected, signals:input.signals, question:question, topic:input.topic)
            clearAnswer()
            sent = call.excerpt
            sentSignals = call.signals
            run("Reading on Mac") {
                let result = try await call.run()
                try Task.checkCancellation()
                guard device, !sourceChanged else { return }
                answer = result.0
                suggestions = result.1
            }
        } catch { show(error) }
    }

    private var localControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("llama.cpp", systemImage: "desktopcomputer")
                Text("127.0.0.1").monospacedDigit().foregroundStyle(HUDStyle.aqua)
                Text("Port")
                TextField("8080", text: $port).frame(width: 72)
                    .onChange(of: port) { _, _ in clearAnswer() }
                Text("Model alias")
                TextField("local", text: $alias).frame(maxWidth: 230)
                    .onChange(of: alias) { _, _ in clearAnswer() }
                if !destinationReady { Text("Check port and alias").foregroundStyle(HUDStyle.gold) }
            }
            Text("Start llama-server separately with a model on this Mac. Use a server you trust. Telemio sends local requests only to this port and never falls back to ChatGPT.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var accountControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                if !accounts.isEmpty {
                    Picker("Account", selection: Binding(get: { account }, set: { newID in
                        account = newID
                        clearAnswer()
                        models = []
                        if accounts.contains(where: { $0.id == newID && $0.connected }) {
                            run("Loading models") { try await loadModels() }
                        }
                    })) {
                        ForEach(accounts) { value in Text(value.label).tag(value.id) }
                        Text("Add account…").tag("")
                    }.frame(maxWidth: 290)
                }
                if allowLogin {
                    Button(profile?.connected == true ? "Sign in again" : "Continue with ChatGPT") {
                        let id = profile?.id
                        clearAnswer()
                        models = []
                        run("Signing in") {
                            try await ChatGPTAccess.shared.signIn(id: id)
                            try await loadProfiles()
                            if !noticeSeen { welcome = true }
                            try await loadModels()
                        }
                    }
                } else if profile?.connected != true {
                    Text("Sign in before starting capture.").foregroundStyle(.secondary)
                }
                if profile?.connected == true {
                    Button("Sign out") {
                        clearAnswer()
                        models = []
                        run("Signing out") {
                            let revoked = try await ChatGPTAccess.shared.signOut(id: account)
                            models = []
                            clearAnswer()
                            try await loadProfiles()
                            if profile?.connected == true { try await loadModels() }
                            if !revoked {
                                message = "Signed out locally. Remote revocation wasn’t confirmed. Disconnect this app in ChatGPT settings."
                            }
                        }
                    }
                }
                Spacer()
                if allowLogin {
                    Link("ChatGPT usage", destination: URL(string: "https://chatgpt.com/settings/usage")!)
                }
            }
            if profile?.connected == true {
                HStack {
                    if !models.isEmpty {
                        Picker("Model", selection: $modelID) {
                            ForEach(models) { Text($0.display_name).tag($0.id) }
                        }.frame(maxWidth: 300)
                        .onChange(of: modelID) { _, _ in validateEffort(); clearAnswer() }
                        Picker("Reasoning", selection: $effort) {
                            Text("Model default").tag("")
                            ForEach(model?.efforts ?? [], id: \.self) { Text($0.capitalized).tag($0) }
                        }.frame(maxWidth: 235).onChange(of: effort) { _, _ in clearAnswer() }
                    }
                    Button(models.isEmpty ? "Load available models" : "Refresh models") {
                        run("Loading models") { try await loadModels() }
                    }
                }
            }
        }
    }

    private var sourceList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(standalone ? "No meeting data" : "Through \(Self.clock(cutoff))").font(.headline)
                Spacer()
                Picker("Window", selection: $range) {
                    if window.focus != nil {
                        Text("Coach turn").tag(AssistantWindow.focused)
                    }
                    if window.duration != nil {
                        Text("Whole recording").tag(AssistantWindow.whole)
                        if (window.duration ?? 0) > 120 { Text("First 2 min").tag(AssistantWindow.opening) }
                        Divider()
                    }
                    Text("Last 30 sec").tag(30)
                    Text("Last 2 min").tag(120)
                    Text("Last 10 min").tag(600)
                    Text("All so far").tag(0)
                }.labelsHidden().frame(width: 169).disabled(standalone)
                .accessibilityIdentifier("assistant.range")
                .onChange(of: range) { _, value in
                    excerpt = window.excerpt(snapshot, range: value)
                    excluded = []
                    invalidateSelection()
                    if value == AssistantWindow.focused { showSignals = false }
                    else if showSignals { prepareSignals() }
                }
            }
            if !wording {
                Toggle("Just my question", isOn: $justQuestion)
                    .toggleStyle(.checkbox).accessibilityIdentifier("assistant.standalone")
                    .onChange(of: justQuestion) { _, enabled in
                        if enabled && question == Self.meetingPrompt { question = Self.coachingPrompt }
                        if !enabled && question == Self.coachingPrompt { question = Self.meetingPrompt }
                        showSignals = false
                        invalidateSelection()
                    }
            }
            if standalone {
                Text("No captions, names or measurements will be included. Ask for general sales coaching.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if wording {
                Text("Checked captions · \(lineCount)").font(.callout.weight(.medium))
            } else if range == AssistantWindow.focused {
                Text("Coaching uses only this turn. Change the window to add context.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Picker("Source", selection: $showSignals) {
                    Text("Captions · \(lineCount)").tag(false)
                    Text(includeSignals ? "Signals included" : "Preview signals").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                    .onChange(of: showSignals) { _, value in
                        if value && signals == nil { prepareSignals() }
                    }
            }
            if standalone {
                Spacer()
            } else if !wording && showSignals {
                signalPreview
            } else if excerpt.lines.isEmpty {
                if range == AssistantWindow.focused {
                    Text("This turn changed, expired or is ambiguous. Choose a different window.")
                        .foregroundStyle(HUDStyle.gold)
                } else if window.duration != nil && range != AssistantWindow.whole && !snapshot.isEmpty {
                    Text("No completed captions in this range.").foregroundStyle(.secondary)
                    Button("Use whole recording") { range = AssistantWindow.whole }
                } else {
                    Text(wording ? "Wording needs completed captions. Import a transcript or transcribe first." :
                         "No completed captions here. Include available signals or choose Just my question.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else {
                if excerpt.clipped {
                    Text("Showing the most recent lines that fit the request limit.")
                        .font(.caption).foregroundStyle(HUDStyle.gold)
                }
                HStack {
                    Button("Select all") { excluded.removeAll(); invalidateSelection() }
                    Button("Clear") { excluded = Set(excerpt.lines.indices); invalidateSelection() }
                }.controlSize(.small)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(excerpt.lines.indices, id: \.self) { i in
                            let row = excerpt.lines[i]
                            Toggle(isOn: Binding(get: { !excluded.contains(i) }, set: { selected in
                                if selected { excluded.remove(i) } else { excluded.insert(i) }
                                invalidateSelection()
                            })) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(Self.clock(row.start)) – \(Self.clock(row.end))  \(row.speaker)")
                                        .font(.caption.monospacedDigit()).foregroundStyle(HUDStyle.aqua)
                                    Text(verbatim: row.text).fixedSize(horizontal: false, vertical: true)
                                }
                            }.toggleStyle(.checkbox)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder private var signalPreview: some View {
        if let signals {
            Toggle("Include these measurements in the request", isOn: $includeSignals)
                .toggleStyle(.checkbox).onChange(of: includeSignals) { _, _ in clearAnswer() }
            Text("Up to 32 entries from the last \(range <= 0 ? min(300, Int(min(300, cutoff.rounded(.up)))) : min(300, range)) seconds."
                 + (excluded.isEmpty && !excerpt.clipped ? "" : " Caption gaps and goals omitted for partial selection."))
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: signals.text).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text(busy ? "Preparing preview on this Mac…" : "No completed measurements in this window. Try a longer range or move to a later point.")
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    private var responseView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(wording ? "Review expressed wording" : standalone ? "Sales coaching" :
                 range == AssistantWindow.focused ? "Coach this turn" : "Meeting review").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !sourceChanged && answer.isEmpty && suggestions == nil && !busy {
                        routeAdvice
                    }
                    if wording {
                        wordingResults
                    } else if answer.isEmpty {
                        Text(standalone ? "Ask for coaching ideas without sharing this meeting." :
                             range == AssistantWindow.focused ? "Check the speaker’s exact words before choosing your next question." :
                             "Choose captions, review timed signals or use both. Open a citation to replay the evidence.")
                            .foregroundStyle(.secondary)
                        ForEach(starterQuestions, id: \.self) { prompt in
                            Button(prompt) { question = prompt }.disabled(busy && !loadingModels)
                                .buttonStyle(.link).multilineTextAlignment(.leading)
                        }
                    } else {
                        Text(verbatim: answer).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        if let sent, !busy, !sent.questionOnly {
                            let references = sent.citations(answer)
                            let rows = sentSignals?.citations(answer) ?? []
                            Text(references.isEmpty && rows.isEmpty ? "No valid references. Verify the answer manually." : "Check cited evidence")
                                .font(.headline).foregroundStyle(HUDStyle.gold)
                            ForEach(references, id: \.self) { index in
                                let row = sent.lines[index]
                                citation("[L\(index + 1)]  \(Self.clock(row.start))  \(row.text)", at: row.start)
                            }
                            ForEach(rows) { row in citation(row.text, at: row.time) }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var starterQuestions: [String] {
        if standalone { return [Self.coachingPrompt, "How can I check understanding without leading the buyer?"] }
        if lineCount == 1 {
            return [CoachRouting.followUp, CoachRouting.classify,
                    "What did this speaker explicitly ask for? Cite the words and say what is unclear."]
        }
        return ["What changed between the first and last proposals?",
                "List action items with owners and deadlines.",
                "Which questions still need a direct answer?",
                "When did movement and voice changes occur close together? Cite the times."]
    }

    @ViewBuilder private var routeAdvice: some View {
        let selected = selection
        let advice = CoachRouting.recommend(question: question, lines: selected.selected.lines,
                                            wording: wording, standalone: standalone,
                                            includesSignals: selected.signals != nil,
                                            deviceAvailable: DeviceAssistant.available,
                                            live: live, through: live ? window.playhead : cutoff, usage: jevUsage,
                                            focused: range == AssistantWindow.focused,
                                            chatGPTBytes: selected.chatGPTBytes)
        if advice.route == .onMac && selected.tooLongForDevice {
            Label("Shorten your selection for On Mac or review it with a configured local server.",
                  systemImage: "lightbulb")
                .font(.callout).foregroundStyle(HUDStyle.gold)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
        } else if !advice.explanation.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label(advice.explanation, systemImage: "lightbulb")
                    .font(.callout).foregroundStyle(HUDStyle.aqua)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("assistant.recommendation")
                switch advice.route {
                case .onMac:
                    if !device { Button("Use On Mac") { changeDestination("Mac") } }
                case .jev:
                    Button("Review classification in Jev") { changeDestination("Jev", routeSelection: true) }
                        .accessibilityIdentifier("assistant.recommendJev")
                case .reasoning:
                    if engine != "ChatGPT" {
                        Button("Choose ChatGPT model") { changeDestination("ChatGPT") }
                            .accessibilityIdentifier("assistant.recommendReasoning")
                    }
                case .none:
                    EmptyView()
                }
            }
            Divider()
        }
    }

    @ViewBuilder private var wordingResults: some View {
        if let suggestions {
            if suggestions.isEmpty {
                Text("No matching expression was found in these captions.").foregroundStyle(.secondary)
            }
            ForEach(suggestions) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: "Suggested · " + item.label.title + (item.topic.isEmpty ? "" : " · " + item.topic)).font(.headline)
                    citation("[\(item.id)]  \(Self.clock(item.line.start))  \(item.line.speaker)", at: item.line.start)
                    Text(verbatim: item.line.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: "Cited words · “\(item.quote)”").foregroundStyle(HUDStyle.aqua)
                    Text(ConversationCoach.prompt(item.label)).font(.callout).foregroundStyle(.secondary)
                    if accepted.contains(item.id) {
                        Label("Added to review", systemImage: "checkmark.circle").foregroundStyle(HUDStyle.aqua)
                    } else {
                        Button("Accept annotation") {
                            guard let revision, let onAccept, onAccept(item, revision) else {
                                message = "This turn changed, expired or already has a review. Nothing was overwritten."
                                return
                            }
                            accepted.insert(item.id)
                            message = "Annotation added. Undo from the reaction review or save when ready."
                        }.disabled(busy || sourceChanged || revision == nil || onAccept == nil)
                        .accessibilityIdentifier("assistant.accept.\(item.id)")
                    }
                    Divider()
                }
            }
        } else {
            Text(device ? "Review up to eight statements about how speakers describe their own reactions. Leave the topic blank for any subject. Check each quote before accepting." :
                 "Enter a topic using the words in the captions. The model can suggest up to eight self-described expressions. Check each cited turn before accepting.")
            Text("Wording is about what was said. No signal data is shared in this mode. Nothing is saved automatically.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func citation(_ text: String, at time: Double) -> some View {
        let source = Text(verbatim: text).multilineTextAlignment(.leading)
        if canSeek {
            Button {
                dismiss()
                onSeek(time)
            } label: { source.lineLimit(3) }.buttonStyle(.link)
        } else {
            source.textSelection(.enabled)
        }
    }

    private static func clock(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < Double(Int32.max) else { return "–" }
        return String(format: "%02d:%02d", Int(value) / 60, Int(value) % 60)
    }

    private func clearAnswer() {
        answer = ""
        suggestions = nil
        accepted.removeAll()
        previewed = nil
        approved = nil
        sent = nil
        sentSignals = nil
    }

    private func validateEffort() {
        if model?.efforts.contains(effort) != true { effort = "" }
    }

    private func loadProfiles() async throws {
        let profiles = try await ChatGPTAccess.shared.profiles()
        try Task.checkCancellation()
        accounts = profiles.0
        account = profiles.1
    }

    private func loadModels() async throws {
        clearAnswer()
        models = []
        let requested = account
        let catalog = try await AssistantClient.live.models(id: requested)
        try Task.checkCancellation()
        guard !jev, !device, !local, requested == account, !catalog.isEmpty else { return }
        models = catalog
        if !catalog.contains(where: { $0.id == modelID }) { modelID = catalog[0].id }
        validateEffort()
    }

    private func invalidateSelection() {
        clearAnswer()
        signals = nil
        includeSignals = false
        message = ""
    }

    private func prepareSignals() {
        let lines = selection.selected.lines
        let complete = excluded.isEmpty && !excerpt.clipped
        let time = cutoff, span = max(0,range)
        let events = events, voice = voice, milestones = milestones, live = live
        run("Preparing signals") {
            let worker = Task.detached(priority: .userInitiated) {
                AssistantSignals(lines: lines, completeSelection: complete, events: events, voice: voice,
                                 milestones: milestones, through: time, seconds: span, live: live)
            }
            let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            try Task.checkCancellation()
            signals = value
        }
    }

    private func ask() {
        guard canSend, let approval = approved else { return }
        clearAnswer()
        sent = approval.excerpt
        sentSignals = approval.signals
        run(approval.account == nil ? "Reading locally" : "Asking ChatGPT") {
            let id = operationID
            let result = try await AssistantClient.live.ask(approval) { part in
                Task { @MainActor in
                    if id == operationID, operation != nil, approval.matches(draft) { answer = part }
                }
            }
            try Task.checkCancellation()
            guard id == operationID, approval.matches(draft) else { return }
            if approval.topic != nil { suggestions = try approval.suggestions(result) }
            else { answer = result }
        }
    }

    private func show(_ error: Error) {
        if let failure = error as? DeviceAssistant.Failure { message = failure.rawValue }
        else { message = Self.failureMessage(error, local: local && !device) }
    }

    static func failureMessage(_ error: Error, local: Bool) -> String {
        if let localFailure = error as? LocalModel.Failure { return localFailure.localizedDescription }
        else if local, error as? AssistantError != .context, error as? AssistantError != .citation,
                error as? AssistantError != .wording { return LocalModel.Failure.offline.localizedDescription }
        else { return (error as? AssistantError ?? .unavailable).localizedDescription }
    }

    private func run(_ title: String, _ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        message = ""
        activity = title
        let id = UUID()
        operationID = id
        operation = Task {
            do { try await action() }
            catch {
                if operationID == id {
                    if sent != nil { clearAnswer() }
                    show(error)
                }
            }
            if operationID == id { operation = nil }
        }
    }

    private func stop() {
        operationID = UUID()
        operation?.cancel()
        operation = nil
        clearAnswer()
    }
}
