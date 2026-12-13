import SwiftUI

@MainActor
struct AssistantPanel: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("assistant.model") private var modelID = ""
    @AppStorage("assistant.effort") private var effort = ""
    @AppStorage("assistant.planNoticeSeen") private var noticeSeen = false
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

    init(lines: [TranscriptLine], time: Double, allowLogin: Bool = true,
         canSeek: Bool = true, onSeek: @escaping (Double) -> Void) {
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Ask about this meeting", systemImage: "text.bubble").font(.title2.weight(.semibold))
                Spacer()
                if busy {
                    ProgressView().controlSize(.small)
                    Text(activity).font(.callout)
                    Button("Cancel", action: stop)
                }
                Button("Close") { stop(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            accountControls.disabled(busy)
            if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(HUDStyle.gold).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(alignment: .top, spacing: 16) {
                sourceList.frame(width: 336).disabled(busy)
                Divider()
                responseView
            }
            Divider()
            TextField("Ask a question about the selected lines", text: $question, axis: .vertical)
                .lineLimit(1...3).textFieldStyle(.roundedBorder).disabled(busy)
            HStack {
                Toggle("I have permission to share this text with OpenAI.", isOn: $approved)
                    .toggleStyle(.checkbox).disabled(busy)
                Spacer()
                Button("Send \(excerpt.lines.count - excluded.count) lines to OpenAI", action: ask)
                    .buttonStyle(.borderedProminent).foregroundStyle(.black)
                    .disabled(!approved || busy || model == nil || profile?.connected != true ||
                              excerpt.lines.count <= excluded.count ||
                              question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("Sends only your question and checked lines, including speaker labels and times. Uses your ChatGPT plan or credits. Audio, video and measurements stay on this Mac.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20).frame(width: 820, height: 610).background(HUDStyle.panel).tint(HUDStyle.aqua)
        .task {
            do { try await loadProfiles() } catch { show(error) }
        }
        .onDisappear(perform: stop)
        .alert("You’re using your ChatGPT plan", isPresented: $welcome) {
            Button("Got it") { noticeSeen = true }
        } message: {
            Text("Eligible requests use your plan or available credits. Manage app access and limits in ChatGPT settings.")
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
                        .onChange(of: modelID) { _, _ in validateEffort() }
                        Picker("Reasoning", selection: $effort) {
                            Text("Model default").tag("")
                            ForEach(model?.efforts ?? [], id: \.self) { Text($0.capitalized).tag($0) }
                        }.frame(maxWidth: 235)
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
                    clearAnswer()
                }
            }
            if excerpt.clipped {
                Text("Showing the most recent lines that fit the request limit.")
                    .font(.caption).foregroundStyle(HUDStyle.gold)
            }
            if excerpt.lines.isEmpty {
                Text("No completed lines here. Add captions or choose a longer time range.")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                HStack {
                    Button("Select all") { excluded.removeAll(); clearAnswer() }
                    Button("Clear") { excluded = Set(excerpt.lines.indices); clearAnswer() }
                }.controlSize(.small)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(excerpt.lines.indices, id: \.self) { i in
                            let row = excerpt.lines[i]
                            Toggle(isOn: Binding(get: { !excluded.contains(i) }, set: { selected in
                                if selected { excluded.remove(i) } else { excluded.insert(i) }
                                clearAnswer()
                            })) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(Self.clock(row.start))  \(row.speaker)")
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

    private var responseView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Transcript review").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if answer.isEmpty {
                        Text("Choose the lines you want to share. The assistant can compare statements, find unanswered questions and link its findings to the transcript.")
                            .foregroundStyle(.secondary)
                        ForEach(["What changed between the first and last proposals?",
                                 "List action items with owners and deadlines.",
                                 "Which questions still need a direct answer?"], id: \.self) { prompt in
                            Button(prompt) { question = prompt }.disabled(busy)
                                .buttonStyle(.link).multilineTextAlignment(.leading)
                        }
                    } else {
                        Text(verbatim: answer).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        if let sent, !busy {
                            let references = sent.citations(answer)
                            Text(references.isEmpty ? "No line references. Verify the answer manually." : "Check cited lines")
                                .font(.headline).foregroundStyle(HUDStyle.gold)
                            ForEach(references, id: \.self) { index in
                                let row = sent.lines[index]
                                let source = Text(verbatim: "[L\(index + 1)]  \(Self.clock(row.start))  \(row.text)")
                                    .multilineTextAlignment(.leading)
                                if canSeek {
                                    Button {
                                        dismiss()
                                        onSeek(row.start)
                                    } label: { source.lineLimit(3) }.buttonStyle(.link)
                                } else {
                                    source.textSelection(.enabled)
                                }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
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

    private func ask() {
        guard approved, let model, profile?.connected == true else { return }
        let source = AssistantExcerpt(excerpt.lines.indices.filter { !excluded.contains($0) }.map { excerpt.lines[$0] },
                                      through: cutoff, seconds: 0)
        clearAnswer()
        sent = source
        run("Reading transcript") {
            let request = try source.request(model: model, effort: effort, question: question)
            let id = operationID
            let result = try await AssistantClient.ask(id: account, request: request) { part in
                Task { @MainActor in
                    if id == operationID && operation != nil { answer = part }
                }
            }
            try Task.checkCancellation()
            if id == operationID { answer = result }
        }
    }

    private func show(_ error: Error) {
        message = (error as? AssistantError ?? .unavailable).localizedDescription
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
