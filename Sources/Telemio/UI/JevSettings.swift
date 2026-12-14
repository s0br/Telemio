import SwiftUI

struct JevSettings: View {
    @State private var saved: JevUsage?
    @State private var draft = JevUsage()
    @State private var key = ""
    @State private var saving = false
    @State private var removing = false
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label("Jev sales review", systemImage: "text.magnifyingglass").font(.headline)
                Spacer()
                Link("TypeSafe console ↗", destination: URL(string: "https://console.typesafe.ai")!)
            }
            Text("Classify a selected turn and suggest a follow-up. Only an approved request leaves this Mac. Playback and indexing never call Jev.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let saved {
                Toggle("Enable manual Jev reviews", isOn: $draft.enabled)
                    .accessibilityIdentifier("jev.enable")
                HStack {
                    SecureField(saved.configured ? "Replacement API key (optional)" : "TypeSafe API key", text: $key)
                        .textFieldStyle(.roundedBorder).accessibilityIdentifier("jev.key")
                    if saved.configured {
                        Button("Remove key", role: .destructive) { removing = true }
                            .confirmationDialog("Remove the Jev key from this Mac and disable Jev?", isPresented: $removing) {
                                Button("Remove key", role: .destructive) { save(remove: true) }
                            }
                    }
                }
                Text(saved.configured ? "Key saved in Keychain. Leave blank to keep it." :
                     "Saved only in this Mac’s Keychain. Saving makes no API request.")
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                HStack {
                    Picker("Calls per day", selection: $draft.daily) {
                        ForEach(JevUsage.dailyOptions, id: \.self) { Text($0.formatted()).tag($0) }
                    }
                    Picker("Input tokens per month", selection: $draft.monthly) {
                        ForEach(JevUsage.monthlyOptions, id: \.self) { Text($0.formatted()).tag($0) }
                    }
                }
                Text("Monthly estimate at your limit  ·  " + JevReview.cost(draft.monthly))
                    .font(.callout.weight(.medium)).foregroundStyle(HUDStyle.aqua)
                JevMeter(usage: saved)
                HStack {
                    Button("Save Jev settings") { save(remove: false) }
                        .buttonStyle(.borderedProminent).foregroundStyle(.black)
                        .disabled(draft.enabled && !saved.configured && key.isEmpty)
                        .accessibilityIdentifier("jev.save")
                    if saving { ProgressView().controlSize(.small) }
                    Spacer()
                    Link("Pricing ↗", destination: URL(string: "https://typesafe.ai/pricing")!)
                }
            }
            if !message.isEmpty {
                Text(message).foregroundStyle(HUDStyle.gold).fixedSize(horizontal: false, vertical: true)
            }
            Text("Limits apply to Telemio on this Mac and reset at UTC boundaries. Estimates use $0.042 per million input tokens. Check TypeSafe for current account billing.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.disabled(saving)
            .task { await load() }
            .onDisappear { key = "" }
    }

    private func load() async {
        do {
            let value = try await JevClient.shared.usage()
            saved = value
            draft = value
        } catch { message = JevError.storage.rawValue }
    }

    private func save(remove: Bool) {
        guard let saved, !saving else { return }
        saving = true
        let value = key
        key = ""
        Task {
            defer { saving = false }
            do {
                let result = try await JevClient.shared.configure(revision: saved.revision, key: value,
                    enabled: draft.enabled, daily: draft.daily, monthly: draft.monthly, remove: remove)
                self.saved = result
                draft = result
                message = remove ? "Key removed. Jev is off." : "Saved on this Mac. No request sent."
            } catch {
                message = (error as? JevError ?? .storage).rawValue
                await load()
            }
        }
    }
}

struct JevMeter: View {
    let usage: JevUsage
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(usage.attempts)/\(usage.daily) calls today  ·  \(usage.total.formatted())/\(usage.monthly.formatted()) tokens this month")
                .monospacedDigit()
            ProgressView(value: Double(min(usage.total, usage.monthly)), total: Double(usage.monthly))
            Text("Reported \(usage.tokens.formatted())  ·  est. \(JevReview.cost(usage.tokens))  ·  reserved \(usage.held.formatted())")
                .foregroundStyle(.secondary)
        }.font(.caption).help("Outstanding and unconfirmed requests keep their reservation until the UTC month ends.")
    }
}
