import SwiftUI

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
    @State private var question = "What did we agree to, and which questions are still open?"
    @State private var approved = false
    @State private var answer = ""
    @State private var sent: AssistantExcerpt?
    @State private var message = ""
    @State private var operation: Task<Void, Never>?
    @State private var operationID = UUID()
    @State private var activity = ""
    @State private var snapshot: [TranscriptLine]
    @State private var cutoff: Double
    let allowLogin: Bool
    let canSeek: Bool
    let onSeek: (Double) -> Void
    private let events: [MotionEvent]
    private let voice: [VoicePoint]
    private let milestones: [Milestone]
    private let live: Bool

    init(lines: [TranscriptLine], time: Double, allowLogin: Bool = true,
         canSeek: Bool = true, onSeek: @escaping (Double) -> Void,
         events: [MotionEvent] = [], voice: [VoicePoint] = [], milestones: [Milestone] = [],
         live: Bool = false) {
        self.events = events
        self.voice = voice
        self.milestones = milestones
        self.live = live
        _snapshot = State(initialValue: lines)
        _cutoff = State(initialValue: time)
        _excerpt = State(initialValue: AssistantExcerpt(lines, through: time, seconds: 120))
        self.allowLogin = allowLogin
        self.canSeek = canSeek
        self.onSeek = onSeek
    }

    private var profile: ChatGPTAccess.Profile? { accounts.first { $0.id == account } }
    private var model: AssistantModel? { models.first { $0.id == modelID } }
    private var busy: Bool { operation != nil }

    private var lineCount: Int { excerpt.lines.count - excluded.count }
    private var selectedSignals: AssistantSignals? { includeSignals ? signals : nil }
    private var destinationReady: Bool {
        local ? (try? LocalModel(port: port, model: alias)) != nil : model != nil && profile?.connected == true
    }
    private var canSend: Bool {
        approved && !busy && destinationReady && (lineCount > 0 || selectedSignals != nil)
            && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && question.utf8.count <= 4096
    }
    private var selectionLabel: String {
        var parts: [String] = []
        if lineCount > 0 { parts.append("\(lineCount) " + (lineCount == 1 ? "line" : "lines")) }
        if let selectedSignals { parts.append("\(selectedSignals.rows.count) signals") }
        return parts.isEmpty ? "selection" : parts.joined(separator: " + ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Ask about this meeting", systemImage: "text.bubble").font(.title2.weight(.semibold))
                Picker("Destination", selection: $local) {
                    Text("ChatGPT").tag(false)
                    Text("Local model").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 208).disabled(busy)
                    .onChange(of: local) { _, _ in
                        invalidateSelection()
                        showSignals = false
                        models = []
                    }
                Spacer()
                if busy {
                    ProgressView().controlSize(.small)
                    Text(activity).font(.callout)
                    Button("Cancel", action: stop)
                }
                Button("Close") { stop(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            Group {
                if local { localControls } else { accountControls }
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
            TextField("Ask about the selected evidence", text: $question, axis: .vertical)
                .lineLimit(1...3).textFieldStyle(.roundedBorder).disabled(busy)
                .onChange(of: question) { _, _ in approved = false }
            HStack {
                Toggle(local ? "I have permission to send this selection to my local server."
                             : "I have permission to share this selection with OpenAI.", isOn: $approved)
                    .toggleStyle(.checkbox).disabled(busy || (lineCount == 0 && selectedSignals == nil))
                Spacer()
                Button("Send \(selectionLabel) to " + (local ? "127.0.0.1" : "OpenAI"), action: ask)
                    .buttonStyle(.borderedProminent).foregroundStyle(.black).disabled(!canSend)
            }
            Text("Only your question, checked captions with labels and times, and any explicitly included signal preview are sent. Audio and video stay on this Mac."
                 + (local ? "" : " ChatGPT may use plan credits."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20).frame(width: 864, height: 610).background(HUDStyle.panel).tint(HUDStyle.aqua)
        .task(id: local) {
            guard !local else { return }
            do { try await loadProfiles() } catch { if !Task.isCancelled { show(error) } }
        }
        .onDisappear(perform: stop)
        .alert("You’re using your ChatGPT plan", isPresented: $welcome) {
            Button("Got it") { noticeSeen = true }
        } message: {
            Text("Eligible requests use your plan or available credits. Manage app access and limits in ChatGPT settings.")
        }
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
            Text("Start llama-server separately with a model on this Mac. Use a server you trust. LieToMe sends local requests only to this port and never falls back to ChatGPT.")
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
                        run("Signing out") {
                            let revoked = try await ChatGPTAccess.shared.signOut(id: account)
                            models = []
                            clearAnswer()
                            try await loadProfiles()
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
                        .onChange(of: modelID) { _, _ in validateEffort(); approved = false }
                        Picker("Reasoning", selection: $effort) {
                            Text("Model default").tag("")
                            ForEach(model?.efforts ?? [], id: \.self) { Text($0.capitalized).tag($0) }
                        }.frame(maxWidth: 235).onChange(of: effort) { _, _ in approved = false }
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
                Text("Through \(Self.clock(cutoff))").font(.headline)
                Spacer()
                Picker("Window", selection: $range) {
                    Text("Last 30 sec").tag(30)
                    Text("Last 2 min").tag(120)
                    Text("Last 10 min").tag(600)
                    Text("All so far").tag(0)
                }.labelsHidden().frame(width: 132)
                .onChange(of: range) { _, value in
                    excerpt = AssistantExcerpt(snapshot, through: cutoff, seconds: value)
                    excluded = []
                    invalidateSelection()
                    if showSignals { prepareSignals() }
                }
            }
            Picker("Source", selection: $showSignals) {
                Text("Captions · \(lineCount)").tag(false)
                Text(includeSignals ? "Signals included" : "Preview signals").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
                .onChange(of: showSignals) { _, value in
                    if value && signals == nil { prepareSignals() }
                }
            if showSignals {
                signalPreview
            } else if excerpt.lines.isEmpty {
                Text("No completed lines here. Choose a longer time range or preview signals without captions.")
                    .foregroundStyle(.secondary)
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
            Text("Up to 32 entries from the last \(range == 0 ? 300 : min(300, range)) seconds."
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
            Text("Meeting review").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if answer.isEmpty {
                        Text("Choose captions, review timed signals or use both. The answer can link back to the exact entries you send.")
                            .foregroundStyle(.secondary)
                        ForEach(["What changed between the first and last proposals?",
                                 "List action items with owners and deadlines.",
                                 "Which questions still need a direct answer?",
                                 "When did movement and voice changes occur close together? Cite the times."], id: \.self) { prompt in
                            Button(prompt) { question = prompt }.disabled(busy)
                                .buttonStyle(.link).multilineTextAlignment(.leading)
                        }
                    } else {
                        Text(verbatim: answer).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        if let sent, !busy {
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
        approved = false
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
        let catalog = try await AssistantClient.models(id: account)
        try Task.checkCancellation()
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

    private func selectedExcerpt() -> AssistantExcerpt {
        AssistantExcerpt(excerpt.lines.indices.filter { !excluded.contains($0) }.map { excerpt.lines[$0] },
                         through: cutoff, seconds: 0)
    }

    private func prepareSignals() {
        let lines = selectedExcerpt().lines
        let complete = excluded.isEmpty && !excerpt.clipped
        let time = cutoff, span = range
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
        guard canSend else { return }
        let source = selectedExcerpt()
        let context = selectedSignals
        let useLocal = local, port = port, alias = alias, question = question
        let chosen = model, effort = effort, account = account
        clearAnswer()
        sent = source
        sentSignals = context
        run(useLocal ? "Reading locally" : "Asking ChatGPT") {
            let id = operationID
            let result: String
            if useLocal {
                let client = try LocalModel(port: port, model: alias)
                result = try await client.ask(source, question: question, signals: context)
            } else {
                guard let chosen else { throw AssistantError.context }
                let request = try source.request(model: chosen, effort: effort, question: question, signals: context)
                result = try await AssistantClient.ask(id: account, request: request) { part in
                    Task { @MainActor in
                        if id == operationID && operation != nil { answer = part }
                    }
                }
            }
            try Task.checkCancellation()
            if id == operationID { answer = result }
        }
    }

    private func show(_ error: Error) {
        if let localFailure = error as? LocalModel.Failure { message = localFailure.localizedDescription }
        else if local, error as? AssistantError != .context { message = LocalModel.Failure.offline.localizedDescription }
        else { message = (error as? AssistantError ?? .unavailable).localizedDescription }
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
