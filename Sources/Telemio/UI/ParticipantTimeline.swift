import SwiftUI

/// A common source clock for every lane. Keep the viewport still during a drag,
/// even when AVPlayer reports a new playhead before the user releases the pointer.
struct ParticipantViewport: Equatable {
    let start: Double
    let end: Double
    var span: Double { end - start }

    init(time: Double, duration: Double, span: Double, live: Bool) {
        let now = time.isFinite ? max(0, time) : 0
        let limit = live ? now : max(now, duration.isFinite ? duration : 0)
        let length = min(limit, max(0, span.isFinite ? span : 0))
        start = live ? limit - length : min(limit - length, max(0, now - length / 2))
        end = start + length
    }

    func fraction(_ t: Double) -> CGFloat {
        guard t.isFinite, span > 0 else { return 0 }
        return min(1, max(0, (t - start) / span))
    }

    func time(x: CGFloat, width: CGFloat) -> Double? {
        guard x.isFinite, width.isFinite, width > 0, span > 0 else { return nil }
        return start + HUDTime.seconds(x: x, width: width, duration: span)
    }
}

/// Directional observations have their own lane. Their timestamps refer to
/// confirmation, so a rewind can never make a later gesture look current.
struct HUDGesture {
    let title: String
    let time: Double

    static func title(for kind: MotionEvent.Category) -> String? {
        switch kind {
        case .headNod: "Head nod cue"
        case .headShake: "Head shake cue"
        case .wristMovement: "Wrist movement"
        case .handNearFace: "Wrist near face"
        case .shoulderSlope: "Shoulder shift"
        case .lean: "Lean cue"
        case .mouthOpeningCycle: "Mouth opening cycle"
        case .sustainedOpening: "Mouth held open"
        default: nil
        }
    }

    static func recent(_ events: [MotionEvent], track: Int, frame: AnalysisFrame?, at now: Double) -> Self? {
        guard let frame, (0..<0.35).contains(now - frame.time),
              frame.faces.contains(where: { $0.id == track }) else { return nil }
        var latest: Self?
        for event in events where event.track == track && event.sourceEpoch == (frame.sourceEpoch ?? 0)
            && event.isConfirmed(through: now) && now - event.confirmation < 6 {
            guard let label = title(for: event.category), event.confirmation >= (latest?.time ?? 0) else { continue }
            latest = Self(title: label, time: event.confirmation)
        }
        return latest
    }
}

struct ParticipantHeader: View {
    @ObservedObject var s: Session
    let track: Int

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "viewfinder").foregroundStyle(HUDStyle.aqua)
            Text("Track \(track)").font(.system(size: 16, weight: .semibold)).monospacedDigit()
            Spacer()
            Text(HUDTime.precise(s.time))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(HUDStyle.aqua)
            Button { s.inspectTrack(nil) } label: {
                Image(systemName: "xmark").frame(width: 22, height: 22)
            }
            .buttonStyle(.plain).help("Return to all tracks")
            .deskControl("track.clear", "Return to all tracks")
        }.padding(.horizontal, 14).frame(height: 48)
    }
}

struct ParticipantTimeline: View {
    @ObservedObject var s: Session
    let track: Int
    var preview = false
    @State private var span = 30
    @State private var drag: ParticipantViewport?
    @State private var target: Double?
    private struct GraphRequest: Hashable {
        let generation: String
        let track: Int
        let time, end, span: Double
    }
    @State private var archive: (GraphRequest, ParticipantHistory.Window)?

    private var live: Bool { s.mode == .live }
    private var face: FaceSample? { s.currentFrame?.faces.first { $0.id == track } }

    var body: some View {
        let range = drag ?? ParticipantViewport(time: s.time, duration: s.duration,
                                                span: Double(span), live: live)
        let measured = s.participantHistory.window(track: track, at: range.end,
                                                seconds: range.span, columns: 290, anchor: s.time)
        let request = (!live && !s.playing && !s.seekPending && measured.isEmpty && range.span > 0)
            ? s.graphGeneration.map { GraphRequest(generation: $0, track: track, time: s.time, end: range.end, span: range.span) } : nil
        let cached = request != nil && request == archive?.0
        let window = (cached ? archive?.1 : nil) ?? measured
        let boxes = face.map(HUDSignal.boxOnly) ?? s.boxesOnly
        let channels: [HUDSignal] = boxes ? [.centerX, .width] :
            [.calibrated(.brow), .calibrated(.eye), .calibrated(.mouth)]
        let gesture = HUDGesture.recent(window.events, track: track, frame: s.currentFrame, at: s.time)
        VStack(alignment: .leading, spacing: preview ? 6 : 9) {
            ReactionLane(s: s, track: track, span: Double(span), preview: preview)
            Divider()
            HStack {
                Text("Signal history").font(.system(size: 13, weight: .semibold))
                Spacer()
                if preview {
                    Text("\(span) s").font(.caption).foregroundStyle(HUDStyle.secondary)
                } else {
                    spanControls
                }
            }
            gestureRow(gesture)
            Text(cached ? "Saved history · sampled ranges" : status(boxes: boxes, limited: window.limited))
                .font(.system(size: 11)).foregroundStyle(HUDStyle.secondary)
            VStack(spacing: preview ? 5 : 9) {
                ForEach(channels.indices, id: \.self) { i in
                    let channel = channels[i]
                    let current = face.flatMap(channel.value)
                    let segments = window.segments(for: channel)
                    lane(channel.title, value: current.map(channel.format) ?? "—",
                         color: channel.tint) {
                        signal(segments, boxes: boxes, color: channel.tint,
                               range: range)
                    }
                }
                if !live {
                    mix(range)
                }
                axis(range, events: window.events)
            }
            .contentShape(Rectangle())
            .overlay {
                if !live && !preview {
                    dragSurface(range)
                }
            }
            HStack {
                Text(HUDTime.clock(range.start))
                Spacer()
                Text(target.map(HUDTime.precise) ?? (live ? "Live" : preview ? HUDTime.precise(s.time) : "Click or drag to seek"))
                    .foregroundStyle(target == nil ? HUDStyle.secondary : HUDStyle.aqua)
                Spacer()
                Text(HUDTime.clock(range.end))
            }.font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundStyle(HUDStyle.secondary)
            if !window.events.isEmpty {
                changes(window.events)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 13)
        .task(id: request) {
            archive = nil
            if let request, let window = await s.archivedGraph(for: request.track, end: request.end,
                                                               span: request.span, anchor: request.time),
               !window.isEmpty, !Task.isCancelled { archive = (request, window) }
        }
        .onDisappear { drag = nil; target = nil; archive = nil }
    }

    private var spanControls: some View {
        HStack(spacing: 2) {
            ForEach(live ? [10, 30] : [10, 30, 120], id: \.self) { seconds in
                Button { span = seconds } label: {
                    Text(seconds == 120 ? "2m" : "\(seconds)s")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 34, height: 21)
                        .foregroundStyle(span == seconds ? HUDStyle.aqua : HUDStyle.secondary)
                        .background(span == seconds ? HUDStyle.aqua.opacity(0.13) : .clear,
                                    in: RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)
                .accessibilityLabel("Show \(seconds) seconds of signals")
                .accessibilityAddTraits(span == seconds ? .isSelected : [])
            }
        }
    }

    private func dragSurface(_ range: ParticipantViewport) -> some View {
        GeometryReader { geo in
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    if drag == nil { s.pause(); drag = range }
                    target = (drag ?? range).time(x: value.location.x, width: geo.size.width)
                }.onEnded { value in
                    let time = (drag ?? range).time(x: value.location.x, width: geo.size.width)
                    drag = nil
                    target = nil
                    if let time { s.seek(time) }
                })
                .help("Drag to preview a time. Release to seek all signals and video.")
        }
    }

    private func gestureRow(_ gesture: HUDGesture?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "figure.stand").foregroundStyle(HUDStyle.mint)
            Text("Gesture").foregroundStyle(HUDStyle.secondary)
            if let gesture {
                Text(gesture.title).foregroundStyle(HUDStyle.mint)
                Spacer(minLength: 0)
                if live || preview {
                    Text(HUDTime.clock(gesture.time)).monospacedDigit()
                } else {
                    Button(HUDTime.clock(gesture.time)) {
                        s.pause()
                        s.seek(min(s.duration, gesture.time + 0.05))
                    }.buttonStyle(.plain).monospacedDigit()
                        .deskControl("track.gesture", "Seek to " + gesture.title + " at " + HUDTime.precise(gesture.time))
                }
            } else {
                Text("No recent cue").foregroundStyle(HUDStyle.secondary)
            }
        }.font(.system(size: 11, weight: .medium)).lineLimit(1)
            .help("Observed movement in the past six seconds. Select its timestamp to review the measurement.")
    }

    private func status(boxes: Bool, limited: Bool) -> String {
        if limited { return "Partial history · gaps indicate unavailable samples" }
        if s.analyzing && s.through < s.time { return "This part of the recording is still being analyzed." }
        guard let face else { return "Track out of view · gaps are left blank" }
        if boxes { return "Frame percentages · each graph scales to fit" }
        if !face.quality.isFinite || face.quality < 0.5 { return "Low signal · unreliable readings are hidden" }
        if HUDMetric.ranked(face).isEmpty { return "Calibrating this track’s baseline…" }
        return "Change from baseline · gaps are left blank"
    }

    private func lane<Content: View>(_ name: String, value: String, color: Color,
                                    @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Text(name).font(.system(size: 12, weight: .medium))
                Spacer(minLength: 2)
                Text(value).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(value == "—" ? HUDStyle.secondary : color)
            }.lineLimit(1).minimumScaleFactor(0.83)
            content().frame(height: preview ? 22 : 32).background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 4))
        }.accessibilityElement(children: .combine)
    }

    private func grid(_ ctx: GraphicsContext, _ size: CGSize, _ range: ParticipantViewport) {
        for i in 1...3 {
            let x = size.width * CGFloat(i) / 4
            ctx.hudLine(CGPoint(x: x, y: 0), CGPoint(x: x, y: size.height), .white.opacity(0.08))
        }
        let x = range.fraction(target ?? s.time) * size.width
        ctx.hudLine(.init(x: x, y: 0), .init(x: x, y: size.height), .white.opacity(0.8), width: 1)
    }

    private func signal(_ segments: [[CGPoint]], boxes: Bool, color: Color,
                        range: ParticipantViewport) -> some View {
        Canvas { ctx, size in
            grid(ctx, size, range)
            let mid = size.height / 2
            var low = CGFloat.infinity, high = -CGFloat.infinity
            for segment in segments {
                for p in segment {
                    low = min(low, p.y)
                    high = max(high, p.y)
                }
            }
            guard low.isFinite, high.isFinite else { return }
            let center = boxes ? (low + high) / 2 : 0
            let scale = max(boxes ? 0.5 : 10, max(high - center, center - low))
            if !boxes { ctx.hudLine(.init(x: 0, y: mid), .init(x: size.width, y: mid), .white.opacity(0.14)) }
            for segment in segments {
                var path = Path()
                for (i, sample) in segment.enumerated() {
                    let y = 0.5 - 0.5 * (sample.y - center) / scale
                    let point = CGPoint(x: range.fraction(sample.x) * size.width, y: 3 + (size.height - 6) * y)
                    if segment.count == 1 { ctx.hudDot(point, 1.5, color) }
                    else if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.55, lineJoin: .round))
            }
        }.help(boxes ? "Position or size as a percentage of the source frame. Each lane scales independently." : "Signed change from baseline. Each lane scales independently.")
    }

    private func mix(_ range: ParticipantViewport) -> some View {
        let points = s.voice.recent(at: range.end, span: range.span)
        let present = points.last { $0.time <= s.time && s.time - $0.time < 0.15 }
        let pitch = present?.usablePitch.map { String(format: "%.0f Hz", $0) } ?? "— Hz"
        let level = present?.displayLevel.map { String(format: "%.0f dBFS", $0) } ?? "— dBFS"
        return lane("Audio mix · \(s.audioTrackIndex + 1)", value: "\(pitch)   \(level)", color: HUDStyle.aqua) {
            Canvas { ctx, size in
                var prior: (VoicePoint, CGPoint)?
                for p in points {
                    let x = range.fraction(p.time) * size.width
                    if let db = p.displayLevel {
                        let y = size.height * (1 - max(0, min(1, (db + 65) / 65)))
                        ctx.hudLine(.init(x: x, y: size.height), .init(x: x, y: y),
                                    HUDStyle.gold.opacity(0.52), width: max(1, size.width / CGFloat(max(1, range.span * 10))))
                    }
                    guard let hz = p.usablePitch else { prior = nil; continue }
                    let pos = CGPoint(x: x, y: 2 + (size.height - 4) * (1 - (hz - 65) / 335))
                    if let prior, p.follows(prior.0) { ctx.hudLine(prior.1, pos, HUDStyle.aqua, width: 1.4) }
                    else { ctx.hudDot(pos, 1, HUDStyle.aqua) }
                    prior = (p, pos)
                }
                grid(ctx, size, range)
            }.clipped().help("Cyan shows pitch and gold shows level for the whole audio track. Voices are not assigned to a face.")
        }
    }

    private func axis(_ range: ParticipantViewport, events: [MotionEvent]) -> some View {
        Canvas { ctx, size in
            let mid = size.height / 2
            ctx.hudLine(.init(x: 0, y: mid), .init(x: size.width, y: mid), .white.opacity(0.2))
            for event in events where event.start >= range.start && event.start <= range.end {
                let x = range.fraction(event.start) * size.width
                if HUDGesture.title(for: event.category) != nil {
                    ctx.hudLine(.init(x: x, y: 0), .init(x: x, y: size.height), HUDStyle.mint, width: 2)
                } else {
                    ctx.hudDot(.init(x: x, y: mid), 2, HUDStyle.gold)
                }
            }
            let x = range.fraction(target ?? s.time) * size.width
            ctx.hudDot(.init(x: x, y: mid), 4, HUDStyle.aqua)
        }.frame(height: 9)
            .accessibilityLabel("Movement timeline")
            .accessibilityValue("\(events.count) observations. Playhead \(HUDTime.precise(target ?? s.time))")
            .help("Mint ticks show gestures. Gold dots show other movement. The cyan dot follows the playhead.")
    }

    private func changes(_ events: [MotionEvent]) -> some View {
        let next = events.firstIndex { $0.start > s.time } ?? events.count
        let from = min(max(0, next - 2), max(0, events.count - 3))
        return VStack(alignment: .leading, spacing: 5) {
            Text("NEAR THE PLAYHEAD").tracking(1).font(.system(size: 10, weight: .bold))
                .foregroundStyle(HUDStyle.secondary)
            ForEach(from..<min(events.count, from + 3), id: \.self) { i in
                let event = events[i]
                Button {
                    s.pause()
                    s.seek(event.start)
                } label: {
                    HStack(spacing: 7) {
                        Text(HUDTime.precise(event.start)).monospacedDigit().foregroundStyle(HUDStyle.secondary)
                        Text(event.label).lineLimit(1)
                        Spacer(minLength: 0)
                        if !live { Image(systemName: "arrow.up.left").foregroundStyle(HUDStyle.aqua) }
                    }.font(.system(size: 11, weight: .medium)).frame(height: 19).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(live).help(event.label)
            }
        }.padding(.top, 3)
    }
}
