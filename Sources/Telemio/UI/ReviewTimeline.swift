import SwiftUI

enum HUDTime {
    static func seconds(x: CGFloat, width: CGFloat, duration: Double) -> Double {
        guard width > 0, duration.isFinite, duration > 0 else { return 0 }
        return min(1, max(0, x / width)) * duration
    }

    static func replayTarget(_ time: Double, duration: Double, within range: ClosedRange<Double>? = nil) -> Double? {
        guard time.isFinite, duration.isFinite, duration >= 0, time >= 0, time <= duration,
              range?.contains(time) ?? true else { return nil }
        return max(range?.lowerBound ?? 0, time - 1)
    }

    static func precise(_ time: Double) -> String {
        guard time.isFinite, time >= 0, time < Double(Int.max) / 1_000 else { return "—" }
        let ms = Int((time * 1000).rounded())
        return clock(Double(ms / 1000)) + String(format: ".%03d", ms % 1000)
    }

    static func clock(_ time: Double) -> String {
        guard time.isFinite, time >= 0, time < Double(Int.max) else { return "—" }
        let s = Int(time)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// Collapse each time column to the highest measured RMS level and the range
/// of observed pitches. Time is the *end* of a completed 100 ms audio window.
struct AudioColumn {
    private(set) var start = Double.infinity
    private(set) var end = 0.0
    private(set) var peakDB: Double?
    private(set) var firstPitch: VoicePoint?
    private(set) var lastPitch: VoicePoint?
    private(set) var lowHz = Double.infinity
    private(set) var highHz = 0.0

    static func reduce(_ points: [VoicePoint], duration: Double, width: CGFloat) -> [AudioColumn] {
        guard !points.isEmpty, duration > 0, duration.isFinite, width > 0, width.isFinite else { return [] }
        let count = Int(min(2048, width.rounded(.up)))
        var bins = Array(repeating: AudioColumn(), count: count)
        for point in points where point.time > 0 && point.time <= duration {
            let start = max(0, point.time - 0.1)
            let middle = start + (point.time - start) * 0.5
            let i = min(count - 1, Int(middle / duration * Double(count)))
            if let db = point.levelDB, db.isFinite {
                bins[i].start = min(bins[i].start, start)
                bins[i].end = point.time
                bins[i].peakDB = max(bins[i].peakDB ?? db, db)
            }
            if let hz = point.pitchHz, hz.isFinite, hz > 0 {
                if bins[i].firstPitch == nil { bins[i].firstPitch = point }
                bins[i].lastPitch = point
                bins[i].lowHz = min(bins[i].lowHz, hz)
                bins[i].highHz = max(bins[i].highHz, hz)
            }
        }
        return bins.filter { $0.peakDB != nil || $0.firstPitch != nil }
    }
}

/// A per-view cache. No playhead, hover position or selected face participates
/// in the key. Keeping the array's copy-on-write reference lets equal storage
/// compare quickly, while same-length replacement recordings still invalidate.
final class TimelineAudioCache {
    final class Plot {
        let levels: Path
        let pitch: Path

        init(_ points: [VoicePoint], duration: Double, rect: CGRect) {
            var bars = Path(), trace = Path()
            func x(_ seconds: Double) -> CGFloat { rect.minX + seconds / duration * rect.width }
            func y(_ hz: Double) -> CGFloat {
                rect.maxY - rect.height * min(1, max(0, (hz - 65) / 335))
            }
            var previous: (time: Double, point: CGPoint)?
            for bin in AudioColumn.reduce(points, duration: duration, width: rect.width) {
                if let db = bin.peakDB {
                    let height = min(1, max(0, (db + 65) / 65)) * rect.height
                    let w = x(bin.end) - x(bin.start)
                    let gap: CGFloat = w >= 3 ? 0.8 : 0
                    bars.addRect(CGRect(x: x(bin.start), y: rect.maxY - height,
                                        width: max(0.8, w - gap), height: height))
                }
                guard let first = bin.firstPitch, let last = bin.lastPitch,
                      let startHz = first.pitchHz, let endHz = last.pitchHz else { continue }
                let center = x(max(0, (first.time + last.time) * 0.5 - 0.05))
                let p = CGPoint(x: center, y: y(startHz))
                if let previous, first.time - previous.time < 0.15 {
                    trace.move(to: previous.point)
                    trace.addLine(to: p)
                }
                // A short vertical stroke keeps isolated samples visible.
                trace.move(to: CGPoint(x: center, y: y(bin.highHz) - 0.6))
                trace.addLine(to: CGPoint(x: center, y: y(bin.lowHz) + 0.6))
                previous = (last.time, CGPoint(x: center, y: y(endHz)))
            }
            levels = bars
            pitch = trace
        }
    }

    private var lastPoints: [VoicePoint] = []
    private var lastDuration: Double = 0
    private var lastRect: CGRect = .zero
    private var lastPlot: Plot?

    func plot(_ points: [VoicePoint], duration: Double, rect: CGRect) -> Plot {
        if let lastPlot, lastDuration == duration, lastRect == rect, lastPoints == points {
            return lastPlot
        }
        lastPoints = points
        lastDuration = duration
        lastRect = rect
        let plot = Plot(points, duration: duration, rect: rect)
        lastPlot = plot
        return plot
    }
}

/// Normalized caption intervals can be reused across seeks and window resizes.
/// Only the separate mix lane uses measured audio amplitudes.
final class CaptionLaneCache {
    struct Lane {
        let label: String
        let intervals: [Range<Double>]
        let bars: Path

        func active(at time: Double) -> Bool {
            var low = 0, high = intervals.count
            while low < high {
                let middle = (low + high) / 2
                if intervals[middle].upperBound <= time { low = middle + 1 } else { high = middle }
            }
            return low < intervals.count && intervals[low].contains(time)
        }
    }

    final class Plot {
        let lanes: [Lane]
        let named: Bool
        var extraHeight: CGFloat { CGFloat(lanes.count - 1) * 16 }
        var height: CGFloat { 123 + extraHeight }

        init(lines: [TranscriptLine], duration: Double, expanded: Bool) {
            var speakers: [String] = []
            var labels: [String: String] = [:]
            var spans: [String: [Range<Double>]] = [:]
            var overflow = false
            let valid = duration.isFinite && duration > 0
            for line in lines where valid && line.start.isFinite && line.end.isFinite &&
                line.start >= 0 && line.start < duration && line.end > line.start &&
                !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let label = line.speaker.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                var key = expanded ? label.lowercased() : ""
                if ["speaker", "unknown", "unknown speaker", "unassigned", "unidentified"].contains(key) {
                    key = ""
                }
                if !key.isEmpty && labels[key] == nil {
                    if speakers.count < 5 {
                        speakers.append(key)
                        labels[key] = label
                    } else {
                        overflow = true
                    }
                }
                // Group the remaining labels, including any unassigned text,
                // without attributing them to one of the named participants.
                spans[labels[key] == nil ? "" : key, default: []].append(line.start..<min(duration, line.end))
            }
            named = !speakers.isEmpty
            if !named || spans[""] != nil { speakers.append("") }
            let remainder = overflow ? "Other" : "Unlabelled"
            labels[""] = named ? remainder : "Captions"
            lanes = speakers.map { key in
                var intervals: [Range<Double>] = []
                for span in (spans[key] ?? []).sorted(by: { $0.lowerBound < $1.lowerBound }) {
                    if let last = intervals.last, span.lowerBound <= last.upperBound {
                        intervals[intervals.count - 1] = last.lowerBound..<max(last.upperBound, span.upperBound)
                    } else {
                        intervals.append(span)
                    }
                }
                var bars = Path()
                for interval in intervals {
                    let x = interval.lowerBound / duration
                    let end = interval.upperBound / duration
                    bars.addRect(CGRect(x: x, y: 0, width: end - x, height: 1))
                }
                return Lane(label: labels[key] ?? "", intervals: intervals, bars: bars)
            }
        }
    }

    private var lastLines: [TranscriptLine] = []
    private var lastDuration: Double = 0
    private var lastExpanded = true
    private var lastPlot: Plot?

    func plot(_ lines: [TranscriptLine], duration: Double, expanded: Bool) -> Plot {
        if let lastPlot, lastDuration == duration, lastExpanded == expanded, lastLines == lines { return lastPlot }
        lastLines = lines
        lastDuration = duration
        lastExpanded = expanded
        let plot = Plot(lines: lines, duration: duration, expanded: expanded)
        lastPlot = plot
        return plot
    }
}

struct ReviewTimeline: View {
    let duration: Double
    let time: Double
    let events: [MotionEvent]
    let lines: [TranscriptLine]
    let milestones: [Milestone]
    let selected: Int?
    let onSeek: (Double) -> Void
    var marks: [MomentMark] = []
    var voice = VoiceTrace()
    var expandSpeakers = true
    var audioTrack = 1
    private let captionCache = State(initialValue: CaptionLaneCache())
    private let audioCache = State(initialValue: TimelineAudioCache())
    private let hoverState = State<CGFloat?>(initialValue: nil)
    private var hover: CGFloat? {
        get { hoverState.wrappedValue }
        nonmutating set { hoverState.wrappedValue = newValue }
    }

    private let gutter: CGFloat = 108

    var body: some View {
        let captions = captionCache.wrappedValue.plot(lines, duration: duration, expanded: expandSpeakers)
        GeometryReader { geo in
            let width = max(1, geo.size.width - gutter - 24)
            let height = geo.size.height
            let laneHeight = max(1, (height - 22 - captions.extraHeight) / 5)
            let audioRect = CGRect(x: gutter, y: 3 * laneHeight + captions.extraHeight + 5,
                                   width: width, height: max(1, 2 * laneHeight - 10))
            let audio = audioCache.wrappedValue.plot(voice.points, duration: duration, rect: audioRect)
            let now = duration > 0 ? min(width, max(0, time / duration * width)) : 0
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    drawLanes(ctx, size: size, width: width, h: laneHeight, captions: captions, audio: audio)
                }
                TimelineMarkerLayer(events: events, selected: selected, milestones: milestones,
                                    marks: marks, duration: duration, gutter: gutter,
                                    laneHeight: laneHeight, extra: captions.extraHeight)
                    .equatable()
                    .allowsHitTesting(false)
                ZStack(alignment: .topLeading) {
                    Color.clear
                    if duration > 0 {
                        Rectangle().fill(.white).frame(width: 1.4).offset(x: now - 0.7)
                        Circle().fill(.white).frame(width: 7, height: 7).offset(x: now - 3.5, y: 1)
                        if let hover {
                            Rectangle().fill(.white.opacity(0.5)).frame(width: 1).offset(x: hover)
                            Text(HUDTime.precise(HUDTime.seconds(x: hover, width: width, duration: duration)))
                                .font(.system(size: 10, weight: .semibold)).monospacedDigit()
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.black, in: RoundedRectangle(cornerRadius: 4))
                                .position(x: min(width - 20, max(32, hover)), y: height - 10)
                        }
                    }
                }
                .frame(width: width, height: height)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p): hover = min(width, max(0, p.x))
                    case .ended: hover = nil
                    }
                }
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    guard duration > 0 else { return }
                    onSeek(HUDTime.seconds(x: drag.location.x, width: width, duration: duration))
                })
                .offset(x: gutter)
            }
        }
        .frame(height: captions.height)
        .foregroundStyle(.white)
        .background(HUDStyle.panel)
        .help("Caption bars show timing and speaker labels from the transcript. Gold shows the peak 100 ms RMS level in each column. Cyan shows pitch from 65 to 400 Hz. Both audio traces use recording track \(audioTrack). Click or drag to seek.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recording timeline")
        .accessibilityValue(HUDTime.clock(time) + "  " + captions.lanes.filter { $0.active(at: time) }.map(\.label).joined(separator: ", "))
        .accessibilityAdjustableAction { direction in
            onSeek(max(0, min(duration, time + (direction == .increment ? 5 : -5))))
        }
    }

    private func drawLanes(_ ctx: GraphicsContext, size: CGSize, width: CGFloat, h: CGFloat,
                           captions: CaptionLaneCache.Plot, audio: TimelineAudioCache.Plot) {
        func divider(_ y: CGFloat) {
            ctx.hudLine(CGPoint(x: 12, y: y), CGPoint(x: size.width - 12, y: y), .white.opacity(0.12))
        }
        func label(_ name: String, at y: CGFloat, color: Color) {
            ctx.hudDot(CGPoint(x: 15, y: y), 2.4, color)
            ctx.draw(Text(name).font(.system(size: 11, weight: .medium)).foregroundColor(.white),
                     at: CGPoint(x: 24, y: y), anchor: .leading)
        }
        let extra = captions.extraHeight
        let motionY = 2.5 * h + extra
        let bottom = h * 5 + extra
        let step = (h + extra) / CGFloat(captions.lanes.count)
        divider(h)
        label(milestones.isEmpty ? "Bookmarks" : "Milestones", at: h / 2, color: HUDStyle.mint)
        for (index, lane) in captions.lanes.enumerated() {
            let y = h + step * (CGFloat(index) + 0.5)
            let active = lane.active(at: time)
            let accent = HUDStyle.aqua
            if captions.named {
                let icon = CGRect(x: 10, y: y - 4, width: 12, height: 8)
                let ink = active ? accent : HUDStyle.secondary
                ctx.stroke(Path(roundedRect: icon, cornerRadius: 2), with: .color(ink), lineWidth: 0.85)
                for v in [y - 1.3, y + 1.3] {
                    ctx.hudLine(CGPoint(x: 12, y: v), CGPoint(x: 20, y: v), ink, width: 0.8)
                }
                var short = String(lane.label.prefix(12))
                let font = Font.system(size: 11, weight: .semibold)
                while !short.isEmpty && ctx.resolve(Text(short).font(font)).measure(in: size).width > gutter - 40 {
                    short.removeLast()
                }
                if short != lane.label { short.append("…") }
                ctx.draw(Text(short).font(font).foregroundColor(active ? accent : .white),
                         at: CGPoint(x: 28, y: y), anchor: .leading)
                ctx.hudLine(CGPoint(x: gutter, y: y), CGPoint(x: gutter + width, y: y), accent.opacity(0.17))
            } else {
                label(lane.label, at: y, color: accent)
            }
            let height = step * 0.38
            let transform = CGAffineTransform(translationX: gutter, y: y - height / 2).scaledBy(x: width, y: height)
            let rects = lane.bars.applying(transform)
            ctx.fill(rects, with: .color(accent.opacity(active ? 0.94 : 0.72)))
            if captions.named {
                ctx.stroke(rects, with: .color(accent.opacity(0.58)), lineWidth: 0.7)
            }
            divider(y + step / 2)
        }
        label(selected.map { "Motion #\($0)" } ?? "All motion", at: motionY, color: HUDStyle.gold)
        divider(motionY + h / 2)
        label("T\(audioTrack) · dBFS", at: 4 * h + extra - 8, color: HUDStyle.gold)
        label("T\(audioTrack) · Pitch Hz", at: 4 * h + extra + 8, color: HUDStyle.aqua)
        divider(bottom)
        guard duration.isFinite, duration > 0 else { return }
        if audio.levels.isEmpty && audio.pitch.isEmpty {
            ctx.draw(Text("No audio measurements").font(.caption).foregroundColor(HUDStyle.secondary),
                     at: CGPoint(x: gutter + 8, y: h * 4 + extra), anchor: .leading)
        } else {
            ctx.fill(audio.levels, with: .color(HUDStyle.gold.opacity(0.52)))
            ctx.stroke(audio.pitch, with: .color(HUDStyle.aqua), lineWidth: 1.4)
        }
        func x(_ t: Double) -> CGFloat { gutter + min(1, max(0, t / duration)) * width }
        let count = min(12, max(2, min(Int(width / 85), Int(min(12, duration.rounded(.down))))))
        for i in 0...count {
            let t = Double(i) * duration / Double(count)
            let point = CGPoint(x: x(t), y: bottom + 3)
            ctx.hudLine(CGPoint(x: point.x, y: 0), point, .white.opacity(0.10))
            let tick = duration < 2 ? String(format: "%.2fs", t) : HUDTime.clock(t.rounded())
            ctx.draw(Text(tick).font(.system(size: 10)).monospacedDigit().foregroundColor(HUDStyle.secondary),
                     at: CGPoint(x: point.x, y: size.height - 10))
        }
    }
}

/// Playback and hover update the playhead and active captions independently.
/// Keeping these inputs equatable lets SwiftUI reuse the static Canvas display
/// list, including text layout. SwiftUI also redraws on a layout size change.
struct TimelineMarkerLayer: View, Equatable {
    let events: [MotionEvent]
    let selected: Int?
    let milestones: [Milestone]
    let marks: [MomentMark]
    let duration: Double
    let gutter: CGFloat
    let laneHeight: CGFloat
    let extra: CGFloat

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.duration == rhs.duration, lhs.selected == rhs.selected,
              lhs.gutter == rhs.gutter, lhs.laneHeight == rhs.laneHeight, lhs.extra == rhs.extra,
              lhs.marks == rhs.marks, lhs.milestones == rhs.milestones,
              lhs.events.count == rhs.events.count else { return false }
        // The same recording almost always shares array storage. Compare the
        // rendered fields for replacement arrays, including same-size edits.
        return lhs.events.withUnsafeBufferPointer { a in
            rhs.events.withUnsafeBufferPointer { b in
                a.baseAddress == b.baseAddress || a.elementsEqual(b) {
                    $0.track == $1.track && $0.start == $1.start && $0.end == $1.end
                }
            }
        }
    }

    var body: some View {
        Canvas { ctx, size in
            guard duration.isFinite, duration > 0 else { return }
            draw(ctx, size: size)
        }
    }

    private func draw(_ ctx: GraphicsContext, size: CGSize) {
        let width = max(1, size.width - gutter - 24)
        let h = laneHeight
        let bottom = h * 5 + extra
        let y = 2.5 * h + extra
        func x(_ t: Double) -> CGFloat { gutter + min(1, max(0, t / duration)) * width }

        // Batch the exact source spans and diamonds in two draw calls.
        var spans = Path(), diamonds = Path()
        for event in events where (selected == nil || selected == event.track) &&
            event.isConfirmed(through: duration) && event.end <= duration {
            let start = x(event.start)
            spans.move(to: CGPoint(x: start, y: y))
            spans.addLine(to: CGPoint(x: x(event.end), y: y))
            diamonds.move(to: CGPoint(x: start, y: y - 4))
            diamonds.addLine(to: CGPoint(x: start + 4, y: y))
            diamonds.addLine(to: CGPoint(x: start, y: y + 4))
            diamonds.addLine(to: CGPoint(x: start - 4, y: y))
            diamonds.closeSubpath()
        }
        ctx.stroke(spans, with: .color(HUDStyle.gold.opacity(0.55)), lineWidth: 2)
        ctx.fill(diamonds, with: .color(HUDStyle.gold))
        for bookmark in marks where bookmark.time.isFinite && (0...duration).contains(bookmark.time) {
            let anchor = CGPoint(x: x(bookmark.time), y: 0)
            let ink = Color(red: 0.77, green: 0.69, blue: 1)
            ctx.hudLine(anchor, CGPoint(x: anchor.x, y: bottom), ink.opacity(0.65), width: 1.5)
            ctx.fill(Path(roundedRect: CGRect(x: anchor.x - 3, y: 0, width: 6, height: 6), cornerRadius: 1), with: .color(ink))
        }
        // Draw the two milestone colors in batches. Overlapping markers keep
        // their original coordinates even when no title can fit beside them.
        for warning in [true, false] {
            let ink = warning ? HUDStyle.gold : HUDStyle.mint
            var guides = Path(), dots = Path()
            for mark in milestones where (mark.level == 0) == warning && mark.time >= 0 && mark.time <= duration {
                let px = x(mark.time)
                guides.move(to: CGPoint(x: px, y: h / 2))
                guides.addLine(to: CGPoint(x: px, y: bottom))
                dots.addEllipse(in: CGRect(x: px - 3, y: h / 2 - 3, width: 6, height: 6))
            }
            ctx.stroke(guides, with: .color(ink.opacity(0.32)), lineWidth: 1)
            ctx.fill(dots, with: .color(ink))
        }
        var labelEdge = gutter + width
        var isLast = true
        for mark in milestones.reversed() where mark.time >= 0 && mark.time <= duration {
            let color = mark.level == 0 ? HUDStyle.gold : HUDStyle.mint
            let p = CGPoint(x: x(mark.time), y: h / 2)
            // Dense clusters still get every point. Only measure a title
            // when there is space between this point and the next.
            defer {
                labelEdge = min(labelEdge, p.x - 5)
                isLast = false
            }
            guard isLast || labelEdge - p.x > 18 else { continue }
            let title = ctx.resolve(Text(mark.label).font(.system(size: 10, weight: .medium)).foregroundColor(color))
            let w = title.measure(in: size).width
            let origin = min(p.x + 7, gutter + width - w)
            let left = origin < p.x + 7 ? p.x - w - 7 : origin
            if left >= gutter && left + w < labelEdge {
                ctx.draw(title, at: CGPoint(x: left, y: p.y), anchor: .leading)
                labelEdge = left - 12
            }
        }
    }
}
