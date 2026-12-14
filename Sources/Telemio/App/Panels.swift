import SwiftUI
import UniformTypeIdentifiers

struct DeskPanel: View {
  @ObservedObject var s: Session
  let choice: DeskSheet
  @Environment(\.dismiss) private var dismissPanel
  @State private var pending: Review?
  @State private var linking: Review?
  @State private var consent = false
  @State private var capturePose = false
  @State private var wantsReplay = false
  @State private var windowFilter = ""

  private var title: String {
    switch choice {
    case .settings: "Settings"
    case .sources: "Open from Meetings"
    case .live: "Choose a window"
    case .transcript: "Transcript"
    case .compare: "Compare frames"
    case .notebook: "Review this meeting"
    case .history: "Saved reviews"
    case .assistant, .moments, .replay, .voices, .sequences: ""
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text(title).font(.title2.weight(.semibold))
        Spacer()
        if s.busy { ProgressView().controlSize(.small) }
        Button("Close") { dismissPanel() }.accessibilityIdentifier("panel.close").keyboardShortcut(.cancelAction)
      }
      Divider()
      if !s.message.isEmpty {
        Text(s.message).font(.callout).foregroundStyle(HUDStyle.gold).fixedSize(
          horizontal: false, vertical: true)
      }
      switch choice {
      case .settings: ReviewSettings(s:s)
      case .sources: sources
      case .live: windowPicker
      case .compare: comparison
      case .notebook: GoalNotebook(s: s)
      case .transcript: TranscriptEditor(s: s)
      case .history: history
      case .assistant, .moments, .replay, .voices, .sequences: EmptyView()
      }
    }.padding(22).frame(width: choice == .compare ? 790 : (choice == .live ? 720 : 590),
                          height: choice == .transcript ? 548 : nil, alignment: .topLeading)
      .background(HUDStyle.panel).tint(HUDStyle.aqua)
      .confirmationDialog(
        "Remove the saved review for \(pending?.title ?? "")?",
        isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })
      ) {
        Button("Delete review", role: .destructive) {
          if let pending { s.deleteReview(pending.id) }
        }
      }
      .confirmationDialog(
        "Link the older review for \(linking?.title ?? "") to \(s.title)?",
        isPresented: Binding(get: { linking != nil }, set: { if !$0 { linking = nil } })
      ) {
        Button("I verified this is the same recording") {
          if let linking { s.linkConfirmed(linking) }
        }
      } message: {
        Text("Older reviews cannot verify the original media. Check the recording before linking. This replaces its old reference.")
      }
  }

  private func chooseRecording(_ review: Review) {
    let panel = NSOpenPanel()
    panel.title = "Locate the original recording"
    panel.message = "Choose the movie and optionally its original timed transcript. Telemio will check the file contents."
    panel.allowsMultipleSelection = true
    let captions = ["vtt", "srt", "json"]
    panel.allowedContentTypes = [.movie] + captions.compactMap { UTType(filenameExtension: $0) }
    guard panel.runModal() == .OK else { return }
    let media = panel.urls.filter { !captions.contains($0.pathExtension.lowercased()) }
    guard media.count == 1, panel.urls.count <= 2, let file = media.first else {
      s.message = "Choose one movie and at most one timed transcript."
      return
    }
    s.reopen(review, file: file, captions: panel.urls.first { $0 != file })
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
        "Telemio processes the chosen window on this Mac. No audio or video file is saved. Sharing your entire display can expose the overlay."
      )
      .fixedSize(horizontal: false, vertical: true)
      HStack {
        Toggle("App audio", isOn: $s.appAudio)
        if #available(macOS 15, *) { Toggle("Microphone", isOn: $s.micAudio) }
        Toggle("Upper body", isOn: $capturePose)
        Toggle("Caption drafts", isOn: $s.recognizeCaptions)
      }
      if s.micAudio && s.options.coachNow && s.options.audioContext && s.options.deliveryCoaching {
        Text(s.appAudio ? "Live coaching uses mic rhythm, pitch and turn timing with the app mix."
                        : "Live coaching uses mic rhythm and pitch. Add App audio for turn timing.")
          .font(.callout).foregroundStyle(HUDStyle.secondary)
      }
      if s.appAudio {
        Toggle("Transcribe app audio on this Mac", isOn: $s.transcribeApp)
      }
      if s.options.showReactions {
        Text(s.appAudio && s.transcribeApp && s.options.suggestSpeakers
             ? "Reaction labels can appear on all faces. Lip movement and app audio suggest a possible speaker for each completed caption."
             : "Visible cues and reviewed reactions can appear beside faces. Change them in Settings → Coaching.")
          .font(.callout).fixedSize(horizontal: false, vertical: true)
      }
      Text("App audio includes other windows and tabs in that app. Meeting mute does not mute this microphone. Stop capture to end analysis.")
        .font(.callout).foregroundStyle(s.micAudio || s.appAudio ? HUDStyle.gold : HUDStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if s.recognizeCaptions {
      Text(
        "Turn on captions in Meet first. Confirm each draft and speaker in Telemio before it counts. The overlay appears when the meeting app is in front."
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Toggle("Instant replay · keep up to 15 seconds of video and selected audio in memory", isOn: $wantsReplay)
      if wantsReplay {
        Text("Cleared on stop. Replay starts muted. Use headphones to avoid sending it into the meeting.")
          .font(.caption).foregroundStyle(HUDStyle.gold)
      }
      Toggle("Everyone has agreed to the selected analysis.", isOn: $consent)
        .onChange(of: [s.appAudio, s.micAudio, capturePose, s.recognizeCaptions, s.transcribeApp, wantsReplay, s.options.showReactions, s.options.suggestSpeakers]) { _, _ in consent = false }
      .onChange(of: s.appAudio) { _, value in if !value { s.transcribeApp = false } }
      HStack(spacing: 10) {
        Button {
          s.pickWindowWithCursor()
        } label: {
          Label("Pick with cursor", systemImage: "scope")
        }
        .buttonStyle(.bordered)
        .disabled(s.windows.isEmpty || s.busy || s.pickingWindow)

        Button("Refresh windows") { s.refresh(.live) }
          .disabled(s.busy)

        if s.windows.isEmpty && !s.busy {
          Button {
            s.openScreenRecordingSettings()
          } label: {
            Label("Open Screen Recording Settings", systemImage: "gearshape")
          }
          .buttonStyle(.borderedProminent)
        }

        Spacer()
        if !s.windows.isEmpty {
          TextField("Filter windows (Meet, Zoom…)", text: $windowFilter)
            .textFieldStyle(.roundedBorder)
            .frame(width: 210)
          Text("\(s.windows.count) open")
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
      }

      let query = windowFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let visibleWindows = query.isEmpty ? s.windows : s.windows.filter {
        $0.title.lowercased().contains(query) || $0.appName.lowercased().contains(query)
      }

      ScrollViewReader { proxy in
        ScrollView {
          if visibleWindows.isEmpty {
            VStack(spacing: 8) {
              Image(systemName: s.busy ? "macwindow" : "rectangle.dashed")
                .font(.system(size: 28)).foregroundStyle(.secondary)
              Text(s.busy ? "Loading open windows…" : (s.windows.isEmpty ? "No selectable windows yet." : "No windows match “\(windowFilter)”."))
                .font(.callout).foregroundStyle(.secondary)
              if !s.busy && s.windows.isEmpty {
                Text("Grant Screen & System Audio Recording access, then click Refresh windows.")
                  .font(.caption).foregroundStyle(.secondary)
              }
            }
            .frame(maxWidth: .infinity, minHeight: 230)
          } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
              ForEach(visibleWindows) { window in
                let isSelected = s.selectedWindowID == window.id
                Button {
                  s.selectedWindowID = window.id
                } label: {
                  VStack(alignment: .leading, spacing: 7) {
                    ZStack {
                      RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.black.opacity(0.45))
                      if let thumb = s.windowThumbnails[window.id] {
                        Image(decorative: thumb, scale: 1)
                          .resizable()
                          .aspectRatio(contentMode: .fit)
                          .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                      } else if let icon = window.appIcon {
                        Image(nsImage: icon)
                          .resizable()
                          .aspectRatio(contentMode: .fit)
                          .frame(width: 40, height: 40)
                          .opacity(0.85)
                      } else {
                        Image(systemName: "macwindow")
                          .font(.system(size: 26))
                          .foregroundStyle(HUDStyle.aqua.opacity(0.65))
                      }
                      VStack {
                        HStack {
                          if window.isLikelyMeeting {
                            Text("Meeting")
                              .font(.caption2.weight(.semibold))
                              .padding(.horizontal, 7).padding(.vertical, 2)
                              .background(Capsule().fill(Color.black.opacity(0.72)))
                              .foregroundStyle(HUDStyle.aqua)
                              .padding(6)
                          }
                          Spacer()
                          if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                              .font(.system(size: 16))
                              .foregroundStyle(HUDStyle.aqua)
                              .padding(6)
                          }
                        }
                        Spacer()
                      }
                    }
                    .frame(height: 126)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                    HStack(spacing: 7) {
                      if let icon = window.appIcon {
                        Image(nsImage: icon)
                          .resizable()
                          .frame(width: 18, height: 18)
                      } else {
                        Image(systemName: "macwindow")
                          .foregroundStyle(HUDStyle.aqua)
                      }
                      VStack(alignment: .leading, spacing: 1) {
                        Text(window.appName)
                          .font(.caption.weight(.semibold))
                          .lineLimit(1)
                        Text(window.windowTitle.isEmpty ? window.sizeLabel : window.windowTitle)
                          .font(.caption2)
                          .foregroundStyle(.secondary)
                          .lineLimit(1)
                          .truncationMode(.middle)
                      }
                      Spacer(minLength: 4)
                      Text(window.sizeLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                  }
                  .padding(8)
                  .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                      .fill(isSelected ? HUDStyle.aqua.opacity(0.14) : Color.white.opacity(0.04))
                  )
                  .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                      .stroke(isSelected ? HUDStyle.aqua : Color.white.opacity(0.10), lineWidth: isSelected ? 2 : 1)
                  )
                }
                .buttonStyle(.plain)
                .id(window.id)
              }
            }
            .padding(2)
          }
        }
        .frame(height: 290)
        .onChange(of: s.selectedWindowID) { _, id in
          if let id { withAnimation(.easeInOut(duration: 0.18)) { proxy.scrollTo(id, anchor: .center) } }
        }
      }

      HStack {
        if let chosen = s.windows.first(where: { $0.id == s.selectedWindowID }) {
          HStack(spacing: 6) {
            if let icon = chosen.appIcon {
              Image(nsImage: icon).resizable().frame(width: 16, height: 16)
            }
            Text("Selected: \(chosen.title)")
              .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
          }
          Spacer()
          Button("Start") {
            s.start(chosen, includePosture: capturePose, wantsReplay: wantsReplay)
          }
          .buttonStyle(.borderedProminent)
          .disabled(!consent)
        } else {
          Text("Click a window card above or use Pick with cursor.")
            .font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button("Start") {}
            .buttonStyle(.borderedProminent)
            .disabled(true)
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

  private var history: some View {
    Group {
      if s.reviewToEdit == nil {
        ArchivePrivacyControls(store: s.reviewArchive, updated: { s.reloadHistory() })
      }
      if !s.goalsEnabled && s.reviewToEdit == nil && s.history.contains(where: { $0.coachingFeedback?.isEmpty == false }) {
        MeetingLearningView(s: s)
      }
      if s.goalsEnabled && s.reviewToEdit == nil {
        HStack {
          Text("OUTCOMES  /  DISTINCT MEETINGS").font(.caption.bold()).tracking(1).foregroundStyle(HUDStyle.aqua)
          Spacer()
          MeetingLearningView(s: s)
        }
        ScrollView {
          Text(s.goalReport + "\n\nNEXT-STEP AGREEMENT\n" + s.learning).font(.callout).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: 148)
      }
      if let saved = s.reviewToEdit {
        ReviewEditor(s: s, review: saved).id(saved.id)
      } else {
        List(s.history) { review in
          HStack {
            VStack(alignment: .leading, spacing: 5) {
              Text(review.title).font(.headline)
              Text(HUDTime.clock(review.lastPlayed)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
              if s.goalsEnabled && (!review.goal.isEmpty || !review.steps.isEmpty || review.salesOutcome != .unknown) {
                Text(review.goal + "  ·  " + review.salesOutcome.rawValue)
                if let deal = review.commitment {
                  Text([deal.stage.rawValue, deal.action, deal.owner, deal.deadline].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                    .foregroundStyle(HUDStyle.aqua).lineLimit(2)
                }
                Text("\(review.steps.count) actions  ·  Follow-up \(review.followUpStatus.rawValue.lowercased())")
                  .font(.callout)
                if review.hasConflicts { Text("Conflicting evidence").foregroundStyle(HUDStyle.gold) }
                Text(review.agreed.map { $0 ? "Agreed" : "No next step" } ?? "Unreviewed")
                  .font(.callout).foregroundStyle(.secondary)
              }
              if let marks = review.bookmarks, !marks.isEmpty {
                Text(marks.map { HUDTime.clock($0.time) + "  " + $0.label }.joined(separator: "\n"))
                  .font(.caption).foregroundStyle(HUDStyle.aqua).textSelection(.enabled)
              }
              if !review.notes.isEmpty { Text(review.notes).textSelection(.enabled) }
            }
            Spacer()
            if s.mode != .live {
              if review.id.hasPrefix("file:v2:") {
                Button("Locate…") { chooseRecording(review) }
              } else if SourceIdentity.remoteID(review.id) != nil {
                Button("Reopen") { s.reopen(review) }
              } else if s.canRelink(review) {
                Button("Link…") { linking = review }
              } else if !review.id.hasPrefix("live:") {
                Text("Open original to link").font(.caption).foregroundStyle(.secondary)
              }
            }
            Button("Edit") { s.reviewToEdit = review }
            Button(role: .destructive) {
              pending = review
            } label: {
              Image(systemName: "trash")
            }
          }.padding(.vertical, 6).buttonStyle(.borderless).disabled(s.busy)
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

  private var attached: Bool { s.mode == .recording && s.activeReview?.id == review.id }

  private func fields(_ item: Binding<SalesCommitment>) -> some View {
    VStack(alignment: .leading) {
      CommitmentFields(item: item, lines: attached ? s.lines : [],
                       changedTranscript: attached && s.transcriptChanged,
                       onSeek: attached ? { anchor in s.seekArchivedEvidence(anchor, in: review) } : nil)
      if attached, !s.transcriptChanged, let line = s.caption,
         !item.wrappedValue.evidence.contains(SalesAnchor(line)) {
        Button("Attach caption at \(HUDTime.precise(line.start))") {
          item.wrappedValue.evidence.append(SalesAnchor(line))
          item.wrappedValue.verified = false
        }
      }
    }
  }

  private func action(at i: Int) -> Binding<SalesCommitment> {
    Binding(get: { review.otherSteps.indices.contains(i) ? review.otherSteps[i] : SalesCommitment() },
            set: { value in
              guard review.otherSteps.indices.contains(i) else { return }
              review.otherSteps[i] = value
            })
  }

  @ViewBuilder private var actions: some View {
    if attached && !s.transcriptChanged {
      Text("Select a timestamp to replay. Return to History to resume these edits.")
        .font(.caption).foregroundStyle(.secondary)
    }
    if review.commitment != nil {
      fields(Binding(get: { review.commitment ?? SalesCommitment() }, set: { review.commitment = $0 }))
      Button("Remove next step") { review.commitment = nil }
    } else {
      Button("Add next step") { review.commitment = SalesCommitment() }
    }
    ForEach(review.otherSteps.indices, id: \.self) { i in
      Divider()
      Text("Action \(i + 1)").font(.headline)
      fields(action(at: i))
      Button("Remove action \(i + 1)") { review.otherSteps.remove(at: i) }
    }
    Button("Add another action") { review.otherSteps.append(SalesCommitment()) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(review.title).font(.headline)
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          if s.goalsEnabled && (!review.goal.isEmpty || !review.steps.isEmpty || review.salesOutcome != .unknown) {
            Text(review.goal).foregroundStyle(HUDStyle.aqua)
            DealResult(outcome: $review.salesOutcome, agreed: $review.agreed, followUp: $review.followUpStatus)
            actions
            if let feedback = review.feedback, !feedback.isEmpty {
              DisclosureGroup("Review history (\(feedback.count))") {
                ForEach(feedback.indices.reversed(), id: \.self) { i in
                  HStack {
                    Text(feedback[i].label)
                    Spacer()
                    Text(feedback[i].at.formatted()).foregroundStyle(.secondary)
                  }.font(.callout)
                }
              }
            }
          }
          Text("Notes")
          TextEditor(text: $review.notes).frame(height: 130)
        }.padding(.trailing, 10)
      }.frame(height: 390)
      HStack {
        Button("Cancel") { s.reviewToEdit = nil }
        Spacer()
        if s.goalsEnabled && !review.readyToSave { Text("Name and confirm every action.").font(.caption) }
        Button("Save changes") { s.persist(review) }.disabled(s.goalsEnabled && !review.readyToSave)
      }
    }
  }
}
