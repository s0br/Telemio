import SwiftUI

struct ReactionDraft: Identifiable {
    let id = UUID()
    let event: ReactionEvent?
    let track: Int?
    let revision: UUID
    let epoch: UInt64?
    let time: Double

    static func cleanTopic(_ value: String) -> String? {
        let topic = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard topic.count <= 80, !topic.contains(where: { $0.isNewline }) else { return nil }
        return topic
    }
}

struct ReactionEditor: View {
    @ObservedObject var s: Session
    let draft: ReactionDraft
    let close: () -> Void
    @State private var label: ReactionLabel?
    @State private var topic: String
    @FocusState private var editingTopic: Bool

    init(s: Session, draft: ReactionDraft, close: @escaping () -> Void) {
        self.s = s
        self.draft = draft
        self.close = close
        _label = State(initialValue: draft.event?.label)
        _topic = State(initialValue: draft.event?.topic ?? "")
    }

    private var current: Bool {
        guard s.selected == draft.track, !s.seekPending, !s.liveEnded else { return false }
        if let event = draft.event {
            return draft.revision == s.transcriptRevision && s.reactionEvents.contains(event)
        }
        if let track = draft.track {
            guard draft.epoch == s.currentFrame?.sourceEpoch,
                  s.currentFrame?.faces.contains(where: { $0.id == track }) == true else { return false }
        }
        return s.mode == .live || (draft.revision == s.transcriptRevision && abs(draft.time - s.time) < 0.15)
    }

    private func submit() {
        guard current, let label, let safeTopic = ReactionDraft.cleanTopic(topic) else { return }
        if let event = draft.event {
            s.reviewReaction(event, decision: .accepted, label: label, topic: safeTopic)
        } else {
            s.annotateReaction(label, topic: safeTopic, track: draft.track)
        }
        close()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(draft.event == nil ? "Add an impression" : "Review reaction").font(.headline)
                Spacer()
                Text(s.mode == .live && draft.event == nil ? "Live" : HUDTime.precise(draft.time))
                    .monospacedDigit().foregroundStyle(HUDStyle.secondary)
            }
            if let event = draft.event, let line = event.anchor?.resolve(in: s.lines) {
                Text(verbatim: line.text).font(.callout).lineLimit(5).help(line.text)
            }
            Picker("Reaction", selection: $label) {
                Text("Choose…").tag(nil as ReactionLabel?)
                ForEach(ReactionLabel.allCases) { item in Text(item.title).tag(Optional(item)) }
            }.accessibilityIdentifier("reaction.label")
            TextField("Topic (optional)", text: $topic).focused($editingTopic)
                .deskControl("reaction.topic", "Reaction topic")
            Group {
                if !current {
                    Text("Context changed. Close and select the moment again.")
                } else if ReactionDraft.cleanTopic(topic) == nil {
                    Text("Use one line of up to 80 characters.")
                } else if s.mode == .live {
                    Text("Live reactions are temporary and stay out of saved reviews.")
                } else {
                    Text("Your interpretation. Save the review to keep it on this Mac.")
                }
            }.font(.caption).foregroundStyle(HUDStyle.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: close).accessibilityIdentifier("reaction.cancel").keyboardShortcut(.cancelAction)
                Button(draft.event == nil ? "Add" : "Apply", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!current || label == nil || ReactionDraft.cleanTopic(topic) == nil)
                    .accessibilityIdentifier("reaction.apply")
            }
        }
        .padding(16).frame(width: 308)
        .onAppear { editingTopic = draft.event != nil }
    }
}
