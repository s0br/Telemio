import SwiftUI

struct DeskPanel: View {
  @ObservedObject var s: Session
  let choice: DeskSheet
  @State private var pending: Review?
  @State private var consent = false
  @State private var capturePose = false
  @State private var editingLine: Int?
  @State private var speaker = ""
  @State private var words = ""

  private var title: String {
    switch choice {
    case .sources: "Open from Meetings"
    case .live: "Choose a window"
    case .transcript: "Transcript"
    case .compare: "Compare frames"
    case .notebook: "Review this meeting"
    case .history: "Saved reviews"
    case .assistant, .moments: ""
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text(title).font(.title2.weight(.semibold))
        Spacer()
        if s.busy { ProgressView().controlSize(.small) }
        Button("Close", action: s.dismiss).keyboardShortcut(.cancelAction)
      }
      Divider()
      if !s.message.isEmpty {
        Text(s.message).font(.callout).foregroundStyle(HUDStyle.gold).fixedSize(
          horizontal: false, vertical: true)
      }
      switch choice {
      case .sources: sources
      case .live: windowPicker
      case .compare: comparison
      case .notebook: notebook
      case .transcript: transcript
      case .history: history
      case .assistant, .moments: EmptyView()
      }
    }.padding(22).frame(width: choice == .compare ? 790 : 590)
      .background(HUDStyle.panel).tint(HUDStyle.aqua)
      .confirmationDialog(
        "Remove the saved review for \(pending?.title ?? "")?",
        isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })
      ) {
        Button("Delete review", role: .destructive) {
          if let pending { s.deleteReview(pending.id) }
        }
      }
  }

  private var sources: some View {
    Group {
      HStack {
        TextField("Local Meetings address", text: $s.endpoint)
          .onSubmit { s.refresh(.sources) }.disabled(s.busy)
        Button("Refresh") { s.refresh(.sources) }.disabled(s.busy)
      }
      Text(
        "Read-only access. A selected recording is copied to a temporary file until you close it."
      )
      .foregroundStyle(.secondary)
      List(s.meetings) { item in
        Button {
          s.refresh(.sources, id: item.id)
        } label: {
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text(item.title).fontWeight(.medium)
              Text(item.date).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if item.hasTranscript { Image(systemName: "captions.bubble") }
            if let duration = item.duration { Text(HUDTime.clock(duration)).monospacedDigit() }
            Image(systemName: "chevron.right")
          }.contentShape(Rectangle()).padding(.vertical, 5)
        }.buttonStyle(.plain)
      }.frame(height: 280).disabled(s.busy)
        .overlay {
          if !s.busy && s.meetings.isEmpty {
            Text("No recordings available").foregroundStyle(.secondary)
          }
        }
      Button("Open a video file instead") {
        s.dismiss()
        DispatchQueue.main.async { s.openMovie() }
      }
    }
  }

  private var windowPicker: some View {
    Group {
      Text(
        "LieToMe processes the chosen window on this Mac. No audio or video file is saved. Sharing your entire display can expose the overlay."
      )
      .fixedSize(horizontal: false, vertical: true)
      HStack {
        Toggle("App audio", isOn: $s.appAudio)
        if #available(macOS 15, *) { Toggle("Microphone", isOn: $s.micAudio) }
        Toggle("Upper body", isOn: $capturePose)
        Toggle("Caption drafts", isOn: $s.recognizeCaptions)
      }
      if s.appAudio {
        Toggle("Transcribe app audio on this Mac", isOn: $s.transcribeApp)
      }
      Text("App audio includes other windows and tabs in that app. Meeting mute does not mute this microphone. Stop capture to end analysis.")
        .font(.callout).foregroundStyle(s.micAudio || s.appAudio ? HUDStyle.gold : HUDStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if s.recognizeCaptions {
      Text(
        "Turn on captions in Meet first. Confirm each draft and speaker in LieToMe before it counts. The overlay appears when the meeting app is in front."
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Toggle("Everyone has agreed to the selected analysis.", isOn: $consent)
        .onChange(of: [s.appAudio, s.micAudio, capturePose, s.recognizeCaptions, s.transcribeApp]) { _, _ in consent = false }
      .onChange(of: s.appAudio) { _, value in if !value { s.transcribeApp = false } }
      List(s.windows) { window in
        HStack {
          Image(systemName: "macwindow").foregroundStyle(HUDStyle.aqua)
          Text(window.title).lineLimit(1).truncationMode(.middle)
          Spacer()
          Button("Start") { s.start(window, includePosture: capturePose) }.disabled(!consent)
        }.padding(.vertical, 5)
      }.frame(height: 260)
      Button("Refresh windows") { s.refresh(.live) }.disabled(s.busy)
    }
  }

  @ViewBuilder private var transcript: some View {
    if (s.mode == .recording || s.liveEnded) && editingLine == nil {
      HStack {
        Text("Export captions to keep edits after you close this session.").font(.callout)
        Spacer()
        Button("Export JSON…", action: s.exportTranscript)
      }
    }
    if let index = editingLine, s.lines.indices.contains(index) {
      VStack(alignment: .leading, spacing: 9) {
        Text("Correct caption at " + HUDTime.clock(s.lines[index].start)).font(.headline)
        TextField("Speaker name (optional)", text: $speaker)
        TextField("Caption", text: $words, axis: .vertical).lineLimit(1...5)
        HStack {
          Text("Export after applying to save edits").foregroundStyle(.secondary)
          Spacer()
          Button("Cancel") { editingLine = nil }
          Button("Apply") {
            s.setCaption(at: index, speaker: speaker, text: words)
            editingLine = nil
          }.disabled(words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 1) {
          ForEach(s.lines.indices, id: \.self) { i in
            let line = s.lines[i]
            HStack {
            Button {
              s.pause()
              s.seek(line.start)
              s.dismiss()
            } label: {
              HStack(alignment: .top) {
                Text(HUDTime.clock(line.start)).monospacedDigit().foregroundStyle(HUDStyle.aqua)
                VStack(alignment: .leading, spacing: 3) {
                  if !line.speaker.isEmpty { Text(line.speaker).fontWeight(.semibold) }
                  Text(line.text).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(
                    .leading)
                }
                Spacer()
              }.padding(10).contentShape(Rectangle())
                .background(s.caption == line ? HUDStyle.aqua.opacity(0.1) : Color.clear)
            }.buttonStyle(.plain)
            if s.mode == .recording || s.liveEnded {
              Button {
                editingLine = i
                speaker = line.speaker
                words = line.text
              } label: { Image(systemName: "pencil") }
              .help("Correct text or assign speaker")
            }
            }.id(i)
          }
        }
      }.frame(height: 420)
        .onAppear {
          if let i = s.lines.lastIndex(where: { $0.start <= s.time }) {
            reader.scrollTo(i, anchor: .center)
          }
        }
    }
  }

  private var comparison: some View {
    HStack(spacing: 12) {
      ForEach(s.compareTimes.indices, id: \.self) { i in
        let instant = s.compareTimes[i]
        let sample = s.comparisonFrame(instant)
        VStack(alignment: .leading) {
          Text(
            (i == 0 ? "Earlier   " : "Selected   ")
              + instant.formatted(.number.precision(.fractionLength(3))) + " s"
          )
          .font(.headline.monospacedDigit())
          ZStack {
            if i < s.compareImages.count {
              Image(decorative: s.compareImages[i], scale: 1).resizable()
            } else if s.compareError.isEmpty {
              ProgressView()
            }
            FaceHUD(frame: sample, history: [], selected: s.selected, showDetails: false)
          }.frame(width: min(365, 380 * s.aspect), height: min(380, 365 / s.aspect)).clipped()
        }
      }
      if !s.compareError.isEmpty { Text(s.compareError).foregroundStyle(HUDStyle.gold) }
    }
  }

  private var notebook: some View {
    Group {
      Text(s.title).font(.headline)
      if s.goalsEnabled {
        Text("Did both sides agree to a next step?")
        Picker("Outcome", selection: $s.agreed) {
          Text("Unreviewed").tag(Bool?.none)
          Text("Agreed").tag(Bool?.some(true))
          Text("No next step").tag(Bool?.some(false))
        }.labelsHidden().pickerStyle(.segmented)
      }
      Text("Notes").font(.headline)
      TextEditor(text: $s.note).font(.body).frame(height: 130).border(.white.opacity(0.16))
      Text(
        s.goalsEnabled
          ? "Saves the title, goal, position, notes, bookmarks, outcome and milestone labels locally. Quotes, video and face data stay out of the review file."
          : "Saves the title, position, notes and bookmarks locally. Existing meeting goals stay unchanged. No video or audio is saved."
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Save review", action: s.save).keyboardShortcut(.defaultAction)
      }
    }
  }

  private var history: some View {
    Group {
      if s.goalsEnabled { Text(s.learning).foregroundStyle(HUDStyle.mint).fixedSize(horizontal: false, vertical: true) }
      if let saved = s.reviewToEdit {
        ReviewEditor(s: s, review: saved).id(saved.id)
      } else {
        List(s.history) { review in
          HStack {
            VStack(alignment: .leading, spacing: 5) {
              Text(review.title).font(.headline)
              Text(HUDTime.clock(review.lastPlayed)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
              if s.goalsEnabled && !review.goal.isEmpty {
                Text(review.goal + "  ·  " + (review.agreed.map { $0 ? "Agreed" : "No next step" } ?? "Unreviewed"))
                  .font(.callout).foregroundStyle(.secondary)
              }
              if let marks = review.bookmarks, !marks.isEmpty {
                Text(marks.map { HUDTime.clock($0.time) + "  " + $0.label }.joined(separator: "\n"))
                  .font(.caption).foregroundStyle(HUDStyle.aqua).textSelection(.enabled)
              }
              if !review.notes.isEmpty { Text(review.notes).textSelection(.enabled) }
            }
            Spacer()
            Button("Edit") { s.reviewToEdit = review }
            Button(role: .destructive) {
              pending = review
            } label: {
              Image(systemName: "trash")
            }
          }.padding(.vertical, 6)
        }.frame(height: 290).overlay {
          if s.history.isEmpty { Text("No saved reviews").foregroundStyle(.secondary) }
        }
      }

    }
  }
}

private struct ReviewEditor: View {
  @ObservedObject var s: Session
  @State var review: Review

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(review.title).font(.headline)
      if s.goalsEnabled && !review.goal.isEmpty {
        Picker("Outcome", selection: $review.agreed) {
          Text("Unreviewed").tag(Bool?.none)
          Text("Agreed").tag(Bool?.some(true))
          Text("No next step").tag(Bool?.some(false))
        }.pickerStyle(.segmented)
      }
      TextEditor(text: $review.notes).frame(height: 150)
      HStack {
        Button("Cancel") { s.reviewToEdit = nil }
        Spacer()
        Button("Save changes") { s.persist(review) }
      }
    }
  }
}
