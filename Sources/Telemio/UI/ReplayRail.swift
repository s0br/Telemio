import SwiftUI

extension ReplayMoment.Kind {
    var color: Color {
        switch self {
        case .coaching: HUDStyle.aqua
        case .movement, .tilt: HUDStyle.aqua
        case .posture: HUDStyle.mint
        case .pause: Color(red: 1, green: 0.76, blue: 0.39)
        case .note, .wording: HUDStyle.reviewed
        }
    }
    var label: String {
        switch self {
        case .coaching: "Coaching"
        case .movement, .tilt: "Facial movement"
        case .posture: "Posture"
        case .pause: "Meeting audio"
        case .note: "Reviewer note"
        case .wording: "Transcript"
        }
    }
    var icon: String {
        switch self {
        case .coaching: "bubble.left.and.text.bubble.right"
        case .movement, .tilt: "face.smiling"
        case .posture: "figure.seated.side"
        case .pause: "waveform"
        case .note: "bookmark.fill"
        case .wording: "quote.opening"
        }
    }
}

struct ReplayRail: View {
    @ObservedObject var s: Session
    let preview: Bool
    @State private var showWords = false
    private var coaching: Bool { s.options.timeline == .coach }
    private var moments: [ReplayMoment] {
        let rows = s.mode == .live ? Array(s.timelineMoments.suffix(6).reversed()) : s.timelineMoments
        guard coaching, !showWords, let prompt = s.guidance.prompt(s) else { return rows }
        switch prompt {
        case .sales(let item): return rows.filter { !$0.duplicatesPrompt(item.line) }
        case .nudge(let item): return rows.filter { !$0.duplicatesPrompt(item.line) }
        case .delivery: return rows
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if coaching && !showWords && !s.seekPending && s.options.coachNow {
                let prompt = s.guidance.prompt(s)
                if case .nudge(let item) = prompt {
                    NudgeCard(s: s, item: item)
                        .padding(.horizontal, 10).padding(.top, 10).layoutPriority(1)
                } else if case .sales(let cue) = prompt {
                    CoachPromptCard(s: s, cue: cue, live: s.mode == .live, canReplay: s.canReplayTurn(cue.line),
                                    replay: { s.replayTurn(cue.line) },
                                    ask: { s.choose(.assistant, coachLine: cue.line) },
                                    dismiss: { s.guidance.dismiss(cue, in: s) },
                                    snooze: { s.guidance.dismiss(cue, in: s, snooze: true) },
                                    rate: { s.guidance.rate(cue, helpful: $0) })
                        .padding(.horizontal, 10).padding(.top, 10).layoutPriority(1)
                } else if s.guidance.isSnoozed(s.time) {
                    HStack {
                        Text("Coaching paused").foregroundStyle(.secondary)
                        Spacer()
                        Button("Resume") { s.guidance.resume(s) }.foregroundStyle(HUDStyle.aqua)
                    }.padding(14)
                }
            }
            if s.selected != nil || s.pendingPick != nil {
                if preview {
                    // ImageRenderer cannot snapshot the AppKit scroll container.
                    VStack(alignment: .leading, spacing: 0) { pinned }
                        .fixedSize(horizontal: false, vertical: true).layoutPriority(0.5)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) { pinned }
                    }.frame(maxHeight: 382).layoutPriority(0.5)
                }
            }
            header
            if !preview && coaching && !showWords && !s.lines.isEmpty {
                HStack {
                    TurnReview(s: s)
                    Spacer()
                    if s.options.coachNow {
                        Text(s.mode == .live ? "Completed turns" : "Full recording")
                            .font(.caption).foregroundStyle(HUDStyle.secondary)
                    }
                }.padding(.horizontal,18).padding(.bottom,10)
            }
            timeline
            Spacer(minLength:0)
            Divider()
            if s.mode == .recording {
                Label(s.loop.isActive && !s.loop.repeating ? "Playing selected range" : "Replay includes surrounding context",
                      systemImage: "play.rectangle")
                    .font(.system(size:12,weight:.medium)).foregroundStyle(HUDStyle.secondary).padding(16)
            }
        }.buttonStyle(.plain).frame(maxHeight:.infinity,alignment:.topLeading)
            .background(HUDStyle.panel)
    }

    @ViewBuilder private var pinned: some View {
            if let pick = s.pendingPick {
                VStack(alignment:.leading,spacing:8) {
                    HStack {
                        Text("Selected frame").font(.headline)
                        Spacer()
                        Button { s.discardPick() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close frame")
                    }
                    Image(decorative:pick.image,scale:1).resizable().scaledToFit().frame(maxWidth:.infinity,maxHeight:145)
                    Text(HUDTime.precise(pick.time) + " · Awaiting track match").font(.caption.monospacedDigit())
                        .foregroundStyle(HUDStyle.gold)
                }.padding(16)
            } else if let id = s.selected {
                HStack {
                    Label("Pinned  ·  Person \(id)", systemImage: "pin.fill")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    if !preview { ParticipantInsightsView(s: s, track: id) }
                    Button { s.inspectTrack(nil) } label: {
                        Image(systemName: "xmark").frame(width: 26,height: 26)
                    }.deskControl("track.clear","Unpin participant")
                }.padding(.horizontal,18).frame(height:48)
                if s.mode == .recording {
                    ParticipantDetail(session: s, face: s.pinnedFace).padding(.horizontal,16)
                } else if s.mode == .live {
                    LiveParticipantCrop(session: s, track: id).padding(.horizontal,16)
                }
                if s.options.showReactions {
                    participantReaction(id).padding(.horizontal,16).padding(.top,9)
                }
                Divider().padding(.top,12)
            }
    }

    private var header: some View {
            HStack {
                Text(showWords ? "Reactions" : coaching ? "Sales coach" : "Observations")
                    .font(.system(size: 20,weight: .semibold))
                if !showWords {
                    Button {
                        s.options.timeline = coaching ? .observations : .coach
                    } label: { Image(systemName:"arrow.left.arrow.right.circle").foregroundStyle(HUDStyle.secondary) }
                    .deskControl("timeline.switch",coaching ? "Show observations" : "Show sales coach")
                    .help(coaching ? "Switch to observations" : "Switch to sales coach")
                }
                Spacer()
                if !preview {
                    if coaching && !showWords && !s.lines.isEmpty && !s.liveEnded {
                        Button("Jev") { s.choose(.assistant, jevAt: s.time) }
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(HUDStyle.aqua)
                            .deskControl("coach.jev", "Review this turn with Jev")
                            .help("Review the words near the playhead with Jev")
                    }
                    Button { showWords.toggle() } label: {
                        Label(showWords ? "Timeline" : "Reactions", systemImage: showWords ? "list.bullet" : "quote.bubble")
                            .font(.system(size:12,weight:.semibold)).foregroundStyle(HUDStyle.aqua)
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }.deskControl("review.wording",showWords ? "Return to timeline" : "Review reactions")
                }
            }.padding(.horizontal,18).frame(height:54)
    }

    @ViewBuilder private var timeline: some View {
            if (s.mode == .recording || coaching) && !showWords {
                if coaching && s.lines.isEmpty {
                    VStack(alignment:.leading,spacing:8) {
                        Text(s.mode == .recording ? "Add the conversation" : "Waiting for words").font(.headline)
                        Text(s.mode == .recording ? "Use captions to review pricing, objections and next steps." :
                             "Coaching uses finalized captions or notes you enter.")
                            .font(.callout).foregroundStyle(HUDStyle.secondary)
                        if s.mode == .recording && !preview {
                            Button(s.transcribing ? "Transcribing…" : "Transcribe on Mac",action:s.transcribe)
                                .disabled(s.transcribing || s.audioTrackCount == 0 || s.duration <= 0)
                            Button("Import captions…") { s.captions() }
                        }
                    }.padding(17).foregroundStyle(HUDStyle.aqua)
                } else if moments.isEmpty && s.guidance.prompt(s) == nil {
                    Text(coaching ? "No coaching moments found yet. Mark a point to revisit it." :
                        "No observations yet. Click a face to follow it or press B to bookmark this point.")
                        .font(.callout).foregroundStyle(HUDStyle.secondary).padding(18)
                }
                if preview {
                    VStack(alignment:.leading,spacing:0) {
                        ForEach(moments.prefix(4)) { card($0) }
                    }.clipped()
                } else {
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:0) {
                            ForEach(moments) { card($0) }
                        }
                    }
                }

            } else {
                ScrollView {
                    ReactionLane(s: s, track: s.selected, preview: preview).padding(16)
                    if s.options.showReactions && s.options.visualContext {
                        visualChanges
                    }
                    if let track = s.selected { BodyReviewPanel(s: s, track: track).padding(16) }
                }
            }
    }

    private var visualChanges: some View {
        let changes = s.reactionFeed.visibleChanges(in: s)
        return LazyVStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Visible reactions").font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(String(changes.count)).foregroundStyle(HUDStyle.secondary).monospacedDigit()
            }.padding(.horizontal,16).padding(.vertical,10)
            if changes.isEmpty {
                Text(s.boxesOnly ? "Face locations only. This analysis needs landmarks." :
                     "No qualifying smile, head movement or lean in the available frames.")
                    .font(.callout).foregroundStyle(HUDStyle.secondary).padding(.horizontal,16)
            }
            ForEach(changes, id: \.id) { item in
                Button {
                    if let moment = s.replayMoments.first(where: { $0.id == item.id }) { s.replay(moment) }
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            if s.mode == .recording { Image(systemName:"play.fill") }
                            Text("Person " + String(item.track))
                            Spacer()
                            Text(HUDTime.precise(item.end)).monospacedDigit()
                        }.font(.caption).foregroundStyle(HUDStyle.aqua)
                        Text(item.title).font(.system(size:15, weight:.semibold))
                        Text(item.details.joined(separator:" · ")).font(.caption)
                            .foregroundStyle(HUDStyle.secondary).fixedSize(horizontal:false,vertical:true)
                    }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                        .padding(.horizontal,16).padding(.vertical,11)
                }.buttonStyle(.plain).allowsHitTesting(s.mode == .recording)
                 .accessibilityIdentifier("reaction.motion." + item.id)
                Divider()
            }
        }
    }

    @ViewBuilder private func participantReaction(_ id: Int) -> some View {
        let cue = s.reactionFeed.visible(s, frame: s.stageFrame)[id]
        if s.options.showReactions, s.pinnedFace != nil, let turn = s.linkedTurns(s.stageFrame)[id],
           let question = turn.question, turn.line.end <= (s.stageFrame?.time ?? -1),
           turn.line.end > (cue?.end ?? -.infinity) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(question.title).font(.headline)
                    Spacer()
                    Button { s.replayTurn(turn.line) } label: {
                        Label(HUDTime.clock(turn.line.start), systemImage: "play.fill").monospacedDigit()
                    }.disabled(!s.canReplayTurn(turn.line)).deskControl("participant.replayQuestion", "Replay linked question")
                }.foregroundStyle(HUDStyle.aqua)
                Text("Linked turn").foregroundStyle(HUDStyle.secondary)
                Text(verbatim: turn.line.text).lineLimit(3).help(turn.line.text)
            }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
        } else if let cue, s.focus.pin?.epoch == cue.epoch, s.pinnedFace != nil {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(cue.title).font(.system(size: 15, weight: .semibold))
                    Spacer()
                    if s.mode == .recording, let moment = s.replayMoments.first(where: { $0.id == cue.id }) {
                        Button { s.replay(moment) } label: {
                            Label(HUDTime.clock(cue.end), systemImage: "play.fill").monospacedDigit()
                        }.deskControl("participant.replayCue", "Replay this reaction")
                    } else if let question = cue.matchedQuestion, s.canReplayTurn(question) {
                        Button { s.replayTurn(question) } label: {
                            Label(HUDTime.clock(cue.end), systemImage: "play.fill").monospacedDigit()
                        }.deskControl("participant.replayMatch", "Replay possible speaker's question")
                    } else { Text(HUDTime.clock(cue.end)).monospacedDigit() }
                }.foregroundStyle(HUDStyle.aqua)
                Text(cue.origin == .sync ? "Possible speaker · mouth and audio timing" : cue.origin.rawValue)
                    .foregroundStyle(cue.origin == .sync ? HUDStyle.gold : HUDStyle.secondary)
                if let quote = cue.quote {
                    Text("“" + quote + "”").lineLimit(2).help(quote)
                }
                if !cue.details.isEmpty {
                    Text(cue.details.joined(separator: " · ")).foregroundStyle(HUDStyle.secondary).lineLimit(3)
                }
            }.font(.system(size:12)).frame(maxWidth:.infinity, alignment:.leading)
        } else if s.pinnedFace != nil {
            Text(reactionStatus).font(.caption).foregroundStyle(HUDStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var reactionStatus: String {
        if s.lines.isEmpty {
            return s.mode == .live ? "Waiting for finalized words or a visible cue." :
                "Add captions or transcribe to include spoken reactions."
        }
        if s.reviewedReactions.last(where: { $0.end <= s.time }).map({ s.time - $0.end < 8 && $0.track == nil && !$0.resolved }) == true {
            return "Recent wording has no confirmed speaker. Review it in Reactions."
        }
        return "No recent reaction linked to this person."
    }

    private func card(_ cue: ReplayMoment) -> some View {
        let active = s.replayFocus == cue.id && s.loop.isActive &&
            s.loop.start == cue.replayRange(in:s.duration)?.lowerBound && s.loop.end == cue.replayRange(in:s.duration)?.upperBound
        let accent = cue.kind.color
        let range = cue.replayRange(in:s.duration)
        let pressed = preview && s.previewPress == cue.id
        let matched = s.reactionFeed.visible(s, frame: s.stageFrame).values.first { $0.id == cue.id }
        return Button { s.replay(cue) } label: {
            VStack(alignment:.leading,spacing:9) {
                HStack {
                    Label(cue.source ?? cue.kind.label,systemImage:cue.kind.icon)
                    Spacer()
                    Text(HUDTime.precise(cue.start)).monospacedDigit()
                }.font(.system(size:13,weight:.semibold)).foregroundStyle(accent)
                Text(cue.title).font(.system(size:19,weight:.semibold)).lineLimit(2).fixedSize(horizontal:false,vertical:true)
                Text(cue.detail).font(.system(size:14)).foregroundStyle(Color.white.opacity(0.78))
                    .lineSpacing(2).lineLimit(4).fixedSize(horizontal:false,vertical:true)
                if let matched, matched.origin != .visual {
                    Text(matched.origin.rawValue + " · Person " + String(matched.track))
                        .font(.system(size:12, weight:.semibold)).foregroundStyle(HUDStyle.gold)
                    ForEach(matched.details.filter { !cue.context.contains($0) }, id: \.self) { detail in
                        Text(detail).font(.caption).foregroundStyle(HUDStyle.secondary)
                    }
                }
                if coaching, let suggestion = cue.suggestion {
                    Text(suggestion).font(.system(size:14,weight:.medium)).foregroundStyle(HUDStyle.aqua)
                        .lineLimit(4).fixedSize(horizontal:false,vertical:true)
                }
                if !cue.context.isEmpty {
                    Text(cue.context.joined(separator:"  ·  ")).foregroundStyle(HUDStyle.secondary)
                        .font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
                }
                if s.mode == .recording {
                HStack(spacing:10) {
                    Label(active ? "Replaying" : "Replay", systemImage:active ? "speaker.wave.2.fill" : "play.fill")
                        .font(.system(size:13,weight:.bold)).foregroundStyle(.black)
                        .padding(.horizontal,13).frame(height:32).background(accent,in:Capsule())
                        .overlay(alignment:.bottomTrailing) {
                            if pressed {
                                Image(systemName:"hand.point.up.left.fill").font(.system(size:26))
                                    .foregroundStyle(.white).shadow(color:.black,radius:2).offset(x:13,y:12)
                            }
                        }
                    if let range {
                        Text(HUDTime.clock(range.lowerBound) + " – " + HUDTime.clock(range.upperBound))
                            .font(.system(size:12,weight:.medium)).monospacedDigit().foregroundStyle(HUDStyle.secondary)
                    }
                }.padding(.top,4)
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,18).padding(.vertical,16)
                .background(accent.opacity(active || pressed ? 0.12 : 0.025))
                .overlay(alignment:.leading) { Rectangle().fill(accent.opacity(active || pressed ? 1 : 0.36)).frame(width:3) }
                .overlay(alignment:.top) { Rectangle().fill(.white.opacity(0.08)).frame(height:1) }.contentShape(Rectangle())
        }.buttonStyle(.plain).allowsHitTesting(s.mode == .recording).accessibilityIdentifier("moment.replay." + cue.id)
            .accessibilityLabel((s.mode == .recording ? "Replay " : "") + cue.title + " at " + HUDTime.precise(cue.start) + ". " + cue.detail + " " + (cue.suggestion ?? ""))
            .contextMenu {
                if !preview && coaching && !s.lines.isEmpty && s.mode == .recording {
                    Button("Review words near this moment with Jev") { s.choose(.assistant, jevAt: cue.start) }
                }
            }
            .help(cue.traceDetail ?? (s.mode == .recording ? "Play once with up to 2.5 seconds on either side" : "From live captions"))
    }
}

struct MomentRuler: View {
    @ObservedObject var s: Session
    @State private var plot = TimelineAudioCache()

    var body: some View {
        let duration = max(s.duration,0.001)
        let time = s.time, moments = s.timelineMoments
        let loop = s.loop, points = s.voice.points
        return VStack(spacing:0) {
            HStack {
                Text("Timeline").font(.system(size:14,weight:.semibold))
                if !moments.isEmpty { Text("\(moments.count) " + (moments.count == 1 ? "moment" : "moments")).foregroundStyle(HUDStyle.secondary) }
                Spacer()
                if loop.isActive {
                    Text(loop.rangeDescription).monospacedDigit().foregroundStyle(HUDStyle.aqua)
                }
            }.font(.system(size:12)).frame(height:30)
            GeometryReader { geo in
                let width = max(1,geo.size.width)
                Canvas { ctx, size in
                    func x(_ t:Double) -> CGFloat { min(1,max(0,t/duration))*width }
                    let rect = CGRect(x:0,y:19,width:width,height:31)
                    if let start = loop.start, let end = loop.end, loop.isActive {
                        ctx.fill(Path(CGRect(x:x(start),y:0,width:x(end)-x(start),height:51)),with:.color(HUDStyle.aqua.opacity(0.10)))
                    }
                    let levels = plot.plot(points,duration:duration,rect:rect).levels
                    ctx.fill(levels,with:.color(.white.opacity(0.33)))
                    ctx.drawLayer { layer in
                        layer.clip(to: Path(CGRect(x:0,y:0,width:x(time),height:51)))
                        layer.fill(levels,with:.color(HUDStyle.aqua.opacity(0.78)))
                    }
                    for moment in moments {
                        let a = x(moment.start), b = x(moment.end)
                        let c = moment.kind.color
                        ctx.fill(Path(roundedRect:CGRect(x:a,y:6,width:max(3,b-a),height:6),cornerRadius:3),with:.color(c))
                        ctx.fill(Path(ellipseIn:CGRect(x:a-4,y:5,width:8,height:8)),with:.color(c))
                    }
                    for n in 0...6 {
                        let t = duration * Double(n)/6
                        ctx.draw(Text(HUDTime.clock(t)).font(.system(size:11,design:.monospaced)).foregroundColor(HUDStyle.secondary),
                                 at:CGPoint(x:x(t),y:62),anchor:n == 0 ? .leading : n == 6 ? .trailing : .center)
                    }
                    ctx.fill(Path(CGRect(x:x(time)-1,y:0,width:2,height:52)),with:.color(.white))
                    ctx.fill(Path(ellipseIn:CGRect(x:x(time)-4,y:0,width:8,height:8)),with:.color(.white))
                }.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance:0).onChanged { event in
                        let t = HUDTime.seconds(x:event.location.x,width:width,duration:s.duration)
                        if s.playing { s.pause() }
                        s.seek(t)
                    })
                    .accessibilityLabel("Recording timeline")
                    .accessibilityValue(HUDTime.precise(time))
                    .accessibilityAdjustableAction { direction in s.seek(time + (direction == .increment ? 1 : -1)) }
            }.frame(height:71)
        }.padding(.horizontal,12).padding(.vertical,5).background(Color.white.opacity(0.035),in:RoundedRectangle(cornerRadius:10))
    }
}
