import SwiftUI

enum HUDTime {
    static func seconds(x: CGFloat, width: CGFloat, duration: Double) -> Double {
        guard width > 0, duration.isFinite, duration > 0 else { return 0 }
        return min(1, max(0, x / width)) * duration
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
    private let audioCache = State(initialValue: TimelineAudioCache())
    private let hoverState = State<CGFloat?>(initialValue: nil)
    private var hover: CGFloat? {
        get { hoverState.wrappedValue }
        nonmutating set { hoverState.wrappedValue = newValue }
    }

    private let gutter: CGFloat = 108

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - gutter - 24)
            let height = geo.size.height
            let laneHeight = max(1, (height - 22) / 5)
            let audioRect = CGRect(x: gutter, y: 3 * laneHeight + 5,
                                   width: width, height: max(1, 2 * laneHeight - 10))
            let audio = audioCache.wrappedValue.plot(voice.points, duration: duration, rect: audioRect)
            let now = duration > 0 ? min(width, max(0, time / duration * width)) : 0
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    drawLanes(ctx, size: size, width: width, h: laneHeight, audio: audio)
                }
                ZStack(alignment: .topLeading) {
                    Color.clear
                    if duration > 0 {
                        Rectangle().fill(.white).frame(width: 1.4).offset(x: now - 0.7)
                        Circle().fill(.white).frame(width: 7, height: 7).offset(x: now - 3.5, y: 1)
                        if let hover {
                            Rectangle().fill(.white.opacity(0.5)).frame(width: 1).offset(x: hover)
                            Text(HUDTime.clock(HUDTime.seconds(x: hover, width: width, duration: duration)))
                                .font(.system(size: 10, weight: .semibold)).monospacedDigit()
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.black, in: RoundedRectangle(cornerRadius: 4))
                                .offset(x: max(-12, min(hover - 24, width - 48)), y: height - 18)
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
        .foregroundStyle(.white)
        .background(HUDStyle.panel)
        .help("Gold shows peak 100 ms RMS level in each column. Cyan shows pitch from 65 to 400 Hz. Both use the recording mix. Click or drag to seek.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recording timeline")
        .accessibilityValue(HUDTime.clock(time))
        .accessibilityAdjustableAction { direction in
            onSeek(max(0, min(duration, time + (direction == .increment ? 5 : -5))))
        }
    }

    private func drawLanes(_ ctx: GraphicsContext, size: CGSize, width: CGFloat, h: CGFloat,
                           audio: TimelineAudioCache.Plot) {
        let labels = [milestones.isEmpty ? "Bookmarks" : "Milestones", "Captions", selected.map { "Motion #\($0)" } ?? "All motion"]
        let colors: [Color] = [HUDStyle.mint, HUDStyle.aqua, HUDStyle.gold]
        for i in 0..<3 {
            let y = CGFloat(i + 1) * h
            ctx.hudLine(CGPoint(x: 12, y: y), CGPoint(x: size.width - 12, y: y), .white.opacity(0.11))
            ctx.hudDot(CGPoint(x: 15, y: y - h/2), 2.4, colors[i])
            ctx.draw(Text(labels[i]).font(.system(size: 11, weight: .medium)).foregroundColor(.white),
                     at: CGPoint(x: 24, y: y - h/2), anchor: .leading)
        }
        let bottom = h * 5
        for (label, color, y) in [("Mix · dBFS", HUDStyle.gold, 4 * h - 8),
                                  ("Pitch · Hz", HUDStyle.aqua, 4 * h + 8)] {
            ctx.hudDot(CGPoint(x: 15, y: y), 2.4, color)
            ctx.draw(Text(label).font(.system(size: 11, weight: .medium)).foregroundColor(.white),
                     at: CGPoint(x: 24, y: y), anchor: .leading)
        }
        ctx.hudLine(CGPoint(x: 12, y: bottom), CGPoint(x: size.width - 12, y: bottom), .white.opacity(0.11))
        guard duration.isFinite, duration > 0 else { return }
        if audio.levels.isEmpty && audio.pitch.isEmpty {
            ctx.draw(Text("No audio measurements").font(.caption).foregroundColor(HUDStyle.secondary),
                     at: CGPoint(x: gutter + 8, y: h * 4), anchor: .leading)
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
        for line in lines where line.end >= 0 && line.start <= duration {
            let rect = CGRect(x: x(line.start), y: h * 1.31,
                              width: max(1, x(line.end) - x(line.start) - 1), height: h * 0.38)
            ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(HUDStyle.aqua.opacity(0.78)))
        }
        for e in events where (selected == nil || selected == e.track) && e.start <= duration && e.end >= 0 {
            let y = h * 2.5
            ctx.hudLine(CGPoint(x: x(e.start), y: y), CGPoint(x: x(e.end), y: y), HUDStyle.gold.opacity(0.55), width: 2)
            let p = CGPoint(x: x(e.start), y: y)
            var diamond = Path()
            diamond.move(to: CGPoint(x: p.x, y: p.y - 4))
            diamond.addLine(to: CGPoint(x: p.x + 4, y: p.y))
            diamond.addLine(to: CGPoint(x: p.x, y: p.y + 4))
            diamond.addLine(to: CGPoint(x: p.x - 4, y: p.y))
            diamond.closeSubpath()
            ctx.fill(diamond, with: .color(HUDStyle.gold))
        }
        for bookmark in marks where bookmark.time.isFinite && (0...duration).contains(bookmark.time) {
            let anchor = CGPoint(x: x(bookmark.time), y: 0)
            let ink = Color(red: 0.77, green: 0.69, blue: 1)
            ctx.hudLine(anchor, CGPoint(x: anchor.x, y: bottom), ink.opacity(0.65), width: 1.5)
            ctx.fill(Path(roundedRect: CGRect(x: anchor.x - 3, y: 0, width: 6, height: 6), cornerRadius: 1), with: .color(ink))
        }
        var labelEdge = gutter + width
        for mark in milestones.reversed() where mark.time >= 0 && mark.time <= duration {
            let color = mark.level == 0 ? HUDStyle.gold : HUDStyle.mint
            let p = CGPoint(x: x(mark.time), y: h / 2)
            ctx.hudLine(p, CGPoint(x: p.x, y: bottom), color.opacity(0.32))
            ctx.hudDot(p, 3, color)
            let title = ctx.resolve(Text(mark.label).font(.system(size: 10, weight: .medium)).foregroundColor(color))
            let w = title.measure(in: size).width
            let origin = min(p.x + 7, gutter + width - w)
            let left = origin < p.x + 7 ? p.x - w - 7 : origin
            if left >= gutter && left + w < labelEdge {
                ctx.draw(title, at: CGPoint(x: left, y: p.y), anchor: .leading)
                labelEdge = left - 12
            }
            labelEdge = min(labelEdge, p.x - 5)
        }
    }
}
