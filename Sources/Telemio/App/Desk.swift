import SwiftUI
import UniformTypeIdentifiers

struct Desk: View {
  @ObservedObject var s: Session
  var preview = false
  @State private var expandSpeakers = true
  private let ink = Color(white: 0.048)
  private let muted = HUDStyle.secondary

  var body: some View {
    // Headless preview uses only drawing primitives. Window-only handlers
    // require a running AppKit application and an interactive user session.
    if preview {
      content.buttonStyle(.plain)
    } else {
      content
        .sheet(item: $s.sheet, onDismiss: s.dismiss) { choice in
          VStack(spacing: 0) {
            if s.mode == .live && !s.liveEnded {
              HStack {
                Label("Capture active", systemImage: "record.circle").foregroundStyle(.red)
                if s.appAudio { Label("App audio", systemImage: "waveform") }
                if s.micAudio { Label("Mic on", systemImage: "mic.fill") }
                Spacer()
                Button("Stop capture") { s.stopLive() }
                  .buttonStyle(.borderedProminent).tint(.red)
              }.padding(10).background(HUDStyle.panel)
            }
            switch choice {
            case .moments:
              MomentExplorer(lines: s.lines, events: s.events, marks: $s.marks, time: s.time,
                             duration: s.duration, live: s.mode == .live, onSeek: s.seek,
                             audio: s.mode == .live ? VoiceTrace() : s.voice)
            case .sequences:
              CorrelationPanel(lines: s.lines, events: s.events, voice: (s.mode == .live && !s.appAudio ? s.microphone : s.voice).points,
                               milestones: s.goalsEnabled ? s.reviewedSnapshot.milestones : [],
                               time: s.mode == .recording ? s.duration : s.time, live: s.mode == .live, onSeek: s.seek)
            case .voices:
              VoiceLab(lines: s.lines, trace: s.mode == .live && !s.appAudio ? s.microphone : s.voice,
                       time: s.mode == .recording ? s.duration : s.time, canSeek: s.mode == .recording,
                       onSeek: s.seek, onApply: s.applySpeakerLabels)
            case .replay:
              if let replay = s.rollingReplay { RollingReplayView(replay: replay) }
            case .assistant:
              AssistantPanel(lines: s.assistantLines, time: s.assistantTime,
                             allowLogin: s.mode != .live || s.liveEnded, canSeek: s.mode != .live,
                             onSeek: s.seek, events: s.assistantEvents, voice: s.assistantVoice,
                             milestones: s.assistantMarkers, live: s.mode == .live)
            default:
              DeskPanel(s: s, choice: choice)
            }
          }.preferredColorScheme(.dark)
        }
        .dropDestination(for: URL.self) { files, _ in
          guard s.mode != .live, s.sheet == nil, let url = files.first, url.isFileURL else { return false }
          let isText: (URL) -> Bool = { ["srt", "vtt", "json"].contains($0.pathExtension.lowercased()) }
          if let movie = files.first(where: { !isText($0) && $0.isFileURL }) {
            s.openSource(movie, captions: files.first { $0.isFileURL && isText($0) })
          } else if s.mode == .recording {
            s.captions(url)
          } else { return false }
          return true
        }

    }
  }

  private var content: some View {
    VStack(spacing: 0) {
      if s.mode != .idle { header; Divider() }
      if s.converting {
        HStack {
          ProgressView().controlSize(.small)
          Text("Converting WebM to a local MP4…")
          Spacer()
          Button("Cancel conversion", action: s.cancelConversion)
        }.padding(10).background(HUDStyle.panel)
      }
      if s.sheet == nil && !s.message.isEmpty {
        HStack {
          Image(systemName: "exclamationmark.circle").foregroundStyle(HUDStyle.gold)
          Text(s.message).lineLimit(3).font(.callout)
          Spacer()
          Button {
            s.message = ""
          } label: {
            Image(systemName: "xmark")
          }.buttonStyle(.plain)
        }.padding(10).background(HUDStyle.gold.opacity(0.09))
      }
      if s.mode == .idle {
        SourceChooser(s: s, preview: preview)
      } else {
        HStack(spacing: 0) {
          VStack(spacing: 0) {
            displayBar
            Stage(s: s)
            if s.mode == .live {
              if !s.liveEnded { liveNotes }
              else if !s.lines.isEmpty {
                Button("Edit or export transcript") { s.choose(.transcript) }.padding(12)
              }
            } else { captionBar }
            if s.goalsEnabled {
              MomentumStrip(snapshot: s.coach, time: s.time, goal: s.goal, onSeek: s.seek,
                            onSetup: { s.showSetup = true })
                .frame(height: 100).padding(.vertical, 5)
            }
            if s.mode == .recording {
              ReviewTimeline(duration: s.duration, time: s.time, events: s.events, lines: s.lines,
                             milestones: s.goalsEnabled ? s.coach.milestones : [], selected: s.selected,
                             onSeek: s.seek, marks: s.marks, voice: s.voice, expandSpeakers: expandSpeakers)
              transport
            }
          }.padding(.horizontal, 14).padding(.bottom, 6)
          if s.showEvents {
            Divider()
            inspector.frame(width: 294)
          }
        }
      }
    }
    .frame(minWidth: 980, minHeight: 690)
    .foregroundStyle(.white).background(ink).tint(HUDStyle.aqua)
    .preferredColorScheme(.dark)
  }

  private var header: some View {
    HStack(spacing: 9) {
      if s.mode != .live {
        Button { s.closeSource() } label: { Image(systemName: "chevron.left") }
          .help("Return to sources").buttonStyle(.plain)
      }
      PulseGlyph().frame(width: 24, height: 24)
      Text("Telemio").font(.system(size: 21, weight: .semibold)).tracking(-0.6)
      Text("ALPHA").font(.caption2.weight(.semibold)).foregroundStyle(HUDStyle.aqua)
      Divider().frame(height: 20)
      Text(s.title).font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(0.85))
        .lineLimit(1).truncationMode(.middle)
      Spacer()
      Group {
        Button("Sequences", systemImage: "point.3.connected.trianglepath.dotted") { s.choose(.sequences) }
          .help("Find patterns across movement, voice and words. Export an analysis report.")
        Button("Voice", systemImage: "waveform") { s.choose(.voices) }
          .help("Pitch, voice quality, speaker groups and delivery")
        Button("Moments", systemImage: "text.magnifyingglass") { s.choose(.moments) }
          .keyboardShortcut("f")
        Button("Ask AI", systemImage: "sparkles") { s.choose(.assistant) }
          .help("Review captions or measurements with a local model or ChatGPT")
        if s.mode == .live && s.liveEnded {
          Button("Leave session") { s.closeSource() }
        } else if s.mode == .live {
          if s.rollingReplay != nil {
            Button("Replay", systemImage: "gobackward.15") { s.choose(.replay) }
          }
          Toggle("Overlay", isOn: $s.liveOverlayEnabled).toggleStyle(.switch).controlSize(.small)
          Button("Stop capture", systemImage: "stop.fill") { s.stopLive() }
            .buttonStyle(.borderedProminent).tint(.red)
        } else {
          Button("Open video", systemImage: "folder", action: s.openMovie)
            .keyboardShortcut("o")

          Button("Go live", systemImage: "rectangle.inset.filled.and.person.filled") {
            s.choose(.live)
          }
          .buttonStyle(DeskButton(accent: true))
        }
        Button {
          s.choose(.history)
        } label: {
          Image(systemName: "clock.arrow.circlepath")
        }.help("Saved reviews")
        if s.mode != .idle {
          Button {
            s.showEvents.toggle()
            s.showSignals = s.showEvents
          } label: { Image(systemName: "sidebar.right") }.help("Toggle signal inspector")
        }
      }.buttonStyle(DeskButton())
    }.padding(.horizontal, 17).frame(height: 50).background(HUDStyle.panel)
  }

  private var displayBar: some View {
    HStack(spacing: 11) {
      Circle().fill(
        s.mode == .live && !s.liveEnded
          ? Color.red : HUDStyle.aqua
      )
      .frame(width: 7, height: 7)
      Text(s.status).font(.system(size: 12, weight: .medium)).lineLimit(1).foregroundStyle(muted)
        .monospacedDigit()
      Spacer()
      if s.mode == .live && !s.liveEnded {
        if s.appAudio { Label("App audio", systemImage: "waveform").foregroundStyle(HUDStyle.aqua) }
        if s.micAudio { Label("Mic on", systemImage: "mic.fill").foregroundStyle(.red) }
      }
      Button(action: s.bookmark) {
        Label(s.marks.isEmpty ? "Mark" : "\(s.marks.count)", systemImage: "bookmark")
      }.keyboardShortcut("b").help("Bookmark the playhead. Edit in Moments.")
      if !preview {
      Menu {
        Toggle("Meeting goals", isOn: $s.goalsEnabled)
        if s.mode == .recording {
          Toggle("Separate speaker lanes", isOn: $expandSpeakers)
        }
        Button(s.showSignals && s.showEvents ? "Hide signal graphs" : "Show signal graphs") {
          s.showSignals = !(s.showSignals && s.showEvents)
          if s.showSignals { s.showEvents = true }
        }
        if s.mode != .live {
          Toggle(s.mode == .recording ? "Upper body · rescan video" : "Upper body",
                 isOn: Binding(get: { s.postureEnabled }, set: s.togglePosture))
        }
        Toggle("Detailed HUD", isOn: $s.showDetails)
        Toggle("Show HUD", isOn: $s.showHUD)
      } label: {
        Label("Signals", systemImage: "waveform")
      }.fixedSize()
      Menu {
        Button("All tracks") { s.selected = nil }
        ForEach(s.currentFrame?.faces ?? []) { face in
          Button("Track \(face.id)") { s.selected = face.id }
        }
      } label: {
        Text(s.selected.map { "Track \($0)" } ?? "All tracks")
      }
      .fixedSize()
      if s.goalsEnabled {
        Button("Goal", systemImage: "scope") { s.showSetup.toggle() }
          .foregroundStyle(HUDStyle.aqua)
          .popover(isPresented: $s.showSetup) { RolePicker(s: s) }
      }
      } else {
        Label("Goal", systemImage: "scope").foregroundStyle(HUDStyle.aqua)
        Label("Signals", systemImage: "waveform")
        Text("All tracks")
      }
      Button {
        s.showDetails.toggle()
      } label: {
        Image(systemName: s.showDetails ? "chart.xyaxis.line" : "viewfinder")
      }.disabled(!s.showHUD).help("Switch compact or detailed tracking")
      Button {
        s.showHUD.toggle()
      } label: {
        Image(systemName: s.showHUD ? "eye" : "eye.slash")
      }
      .help("Show or hide facial overlays")
    }.buttonStyle(.plain).font(.system(size: 13, weight: .medium)).frame(height: 39)
  }

  private var captionBar: some View {
    HStack(spacing: 10) {
      Image(systemName: "captions.bubble").foregroundStyle(muted)
      if let line = s.caption {
        if !line.speaker.isEmpty {
          Text(line.speaker).fontWeight(.semibold).foregroundStyle(HUDStyle.aqua)
        }
        Text(line.text).lineLimit(1).truncationMode(.tail).help(line.text)
      } else {
        Text(
          s.lines.isEmpty
            ? "No captions attached." : "No caption at this time."
        )
        .foregroundStyle(muted)
      }
      Spacer()
      if s.mode == .recording {
        if s.lines.isEmpty {
          if s.transcribing {
            ProgressView().controlSize(.small)
            Button("Cancel transcript") { s.cancelTranscription() }
          } else {
            Button("Transcribe on Mac", action: s.transcribe).disabled(s.duration <= 0)
              .help("Draft captions from the first audio track using the current language. Requires Speech Recognition access.")
          }
        }
        Button(s.lines.isEmpty ? "Add captions" : "Replace") { s.captions() }
      }
      if !s.lines.isEmpty {
        Button("Transcript") { s.choose(.transcript) }.buttonStyle(DeskButton())
      }
    }.font(.system(size: 13)).padding(.horizontal, 5).frame(height: 33)
  }

  private var transport: some View {
    HStack(spacing: 15) {
      Button {
        s.step(-1)
      } label: {
        Image(systemName: "backward.frame.fill")
      }
      .keyboardShortcut(.leftArrow, modifiers: []).help("Previous frame")
      Button(action: s.togglePlayback) {
        Image(systemName: s.playing ? "pause.fill" : "play.fill")
          .font(.system(size: 17)).foregroundStyle(ink)
          .frame(width: 36, height: 36).background(HUDStyle.aqua, in: Circle())
      }.keyboardShortcut(.space, modifiers: [])
      Button {
        s.step(1)
      } label: {
        Image(systemName: "forward.frame.fill")
      }
      .keyboardShortcut(.rightArrow, modifiers: []).help("Next frame")
      if preview { Text("1×") } else {
      Menu {
        ForEach([Float(0.25), 0.5, 0.75, 1, 1.5, 2], id: \.self) { value in
          Button("\(value.formatted())×") { s.setSpeed(value) }
        }
      } label: {
        Text("\(s.speed.formatted())×")
      }.fixedSize()
      }
      Text(HUDTime.precise(s.time)).fontWeight(.semibold)
      Text("/  " + HUDTime.precise(s.duration)).foregroundStyle(muted)
      Spacer()
      Button("Compare", systemImage: "rectangle.split.2x1", action: s.compare).disabled(
        s.duration <= 0
      )
      .help("Compare the current frame with one second earlier")
      Button(s.goalsEnabled ? "Review & outcome" : "Notes", systemImage: "square.and.pencil") { s.choose(.notebook) }
    }.monospacedDigit().font(.system(size: 13, weight: .medium))
      .buttonStyle(.plain).frame(height: 48)
  }

  private var inspector: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text("Signals").font(.system(size: 17, weight: .semibold))
        Spacer()
        Image(systemName: "waveform").foregroundStyle(HUDStyle.aqua)
      }.padding(16)
      Divider()
      if s.showSignals {
        SignalInspector(s: s)
        Divider()
        FacialSignals(s: s, preview: preview)
        Divider()
      }
      if preview {
        VStack(alignment: .leading, spacing: 0) { evidence }
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .clipped()
      } else {
        ScrollView { LazyVStack(alignment: .leading, spacing: 0) { evidence } }
      }
      Divider()
      Label("Local signal processing", systemImage: "lock").font(.caption).foregroundStyle(muted).padding(14)
    }.background(HUDStyle.panel)
  }

  @ViewBuilder private var evidence: some View {
    if s.goalsEnabled {
    section("CONVERSATION", count: s.coach.milestones.count)
    if s.coach.milestones.isEmpty {
      Text(
        s.mode == .live
          ? "Confirm a buyer quote to update your goal."
          : s.lines.isEmpty
            ? "Add speaker-labelled captions below the video."
            : s.me.isEmpty
              ? "Choose seller and buyer roles under Goal."
              : "Buyer evidence will appear as you play."
      )
      .font(.callout).foregroundStyle(muted).padding(.horizontal, 15).padding(.bottom, 12)
    }
    ForEach(Array(s.coach.milestones.enumerated().reversed()), id: \.offset) { _, mark in
      Button {
        s.seek(mark.time)
      } label: {
        VStack(alignment: .leading, spacing: 6) {
          Text(HUDTime.clock(mark.time)).font(.caption.monospacedDigit())
            .foregroundStyle(mark.level == 0 ? HUDStyle.gold : HUDStyle.mint)
          Text(mark.label).font(.system(size: 13, weight: .semibold))
          Text(mark.evidence).font(.system(size: 12)).lineLimit(4).foregroundStyle(muted)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(14).contentShape(Rectangle())
      }.buttonStyle(.plain).help(mark.evidence)
      Divider()
    }
    }
    if let face = s.currentFrame?.faces.first(where: { s.selected == $0.id || (s.selected == nil && s.currentFrame?.faces.count == 1) }),
       let readings = face.dynamics?.readings, !readings.isEmpty {
      section("TRACK #\(face.id)  ·  GEOMETRY", count: readings.count)
      ForEach(readings, id: \.label) { measurement in
        HStack {
          Text(measurement.label).foregroundStyle(muted)
          Spacer()
          Text(measurement.value).monospacedDigit().foregroundStyle(HUDStyle.aqua)
        }.font(.caption).padding(.horizontal, 15).frame(height: 23)
      }
    }
    let moments = s.filtered
    section("MOVEMENT", count: moments.count)
    if moments.isEmpty {
      Text(s.boxesOnly ? "This device can locate faces, but landmark movement is unavailable." : "Movement markers appear after calibration.").font(.callout)
        .foregroundStyle(muted).padding(.horizontal, 15)
    }
    ForEach(moments.indices.reversed().prefix(preview ? 4 : moments.count), id: \.self) { index in
      let event = moments[index]
      if event.end <= s.time || s.mode == .recording {
        Button {
          s.selected = event.track
          s.pause()
          s.seek(max(0, event.start - 1))
          if s.mode != .live { s.togglePlayback() }
        } label: {
          HStack {
            Text(HUDTime.precise(event.end)).font(.caption.monospacedDigit()).foregroundStyle(muted)
            Text("#\(event.track)  " + event.label).lineLimit(1).font(.caption)
            Spacer()
            Text(HUDMetric.percent(event.change)).foregroundStyle(HUDStyle.gold).font(.caption)
          }.padding(.horizontal, 13).frame(height: 32).contentShape(Rectangle())
        }.buttonStyle(.plain)
      }
    }
  }

  private func section(_ text: String, count: Int) -> some View {
    HStack {
      Text(text).tracking(1)
      Spacer()
      Text("\(count)").monospacedDigit()
    }.font(.system(size: 10, weight: .bold)).foregroundStyle(muted)
      .padding(.horizontal, 15).frame(height: 35).background(.white.opacity(0.04))
  }

  private var liveNotes: some View {
    VStack(alignment: .leading) {
      if s.transcribeApp {
        HStack {
          Text(s.speechDraft.isEmpty ? s.lines.last?.text ?? "Listening for speech…" : s.speechDraft)
            .font(.callout).foregroundStyle(muted).lineLimit(2)
          Spacer()
          if s.goalsEnabled, let line = s.lines.last(where: { $0.speaker.isEmpty }) {
            Button("Review line") { s.reviewLine(line) }
              .help("Review the last completed utterance and assign its role")
          }
        }
      }
      if !s.proposedCaption.isEmpty {
        HStack {
          Text("Caption draft").foregroundStyle(HUDStyle.gold)
          Text(s.proposedCaption).lineLimit(1)
          Spacer()
          Button("Use draft", action: s.useCaption)
        }
      }
      if s.goalsEnabled || s.recognizeCaptions {
      HStack {
        if s.goalsEnabled {
          Picker("", selection: $s.isBuyer) {
            Text("Buyer").tag(true)
            Text("Me").tag(false)
          }.pickerStyle(.segmented).labelsHidden().frame(width: 125)
        }
        TextField("Confirm a quote from this meeting", text: $s.quote).onSubmit(s.logQuote)
        Button("Log quote", action: s.logQuote).disabled(s.quote.isEmpty)
        Button("Review") { s.choose(.notebook) }
      }
      } else { Button("Notes") { s.choose(.notebook) } }
    }.padding(.vertical, 8)
  }
}

private struct DeskButton: ButtonStyle {
  var accent = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 12, weight: .semibold))
      .lineLimit(1).fixedSize()
      .padding(.horizontal, 11).frame(height: 31)
      .foregroundStyle(accent ? Color.black : .white)
      .background(
        accent ? HUDStyle.aqua : .white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8)
      )
      .opacity(configuration.isPressed ? 0.6 : 1)
  }
}

struct PulseGlyph: View {
  var body: some View {
    Canvas { ctx, size in
      let scale = size.width / 32
      ctx.scaleBy(x: scale, y: scale)
      var path = Path()
      for x in [CGFloat(2), 30] {
        for y in [CGFloat(2), 30] {
          path.move(to: CGPoint(x: x, y: y == 2 ? 9 : 23))
          path.addLine(to: CGPoint(x: x, y: y))
          path.addLine(to: CGPoint(x: x == 2 ? 9 : 23, y: y))
        }
      }
      path.move(to: CGPoint(x: 5, y: 17))
      for (x, y) in [(10, 17), (13, 10), (17, 23), (21, 14), (23, 17), (27, 17)] {
        path.addLine(to: CGPoint(x: x, y: y))
      }
      ctx.stroke(
        path, with: .color(HUDStyle.aqua),
        style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
    }
  }
}
