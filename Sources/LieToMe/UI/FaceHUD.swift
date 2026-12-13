import SwiftUI

enum HUDMetric: CaseIterable {
    case brow, eye, mouth

    var name: String {
        switch self {
        case .brow: "Brow height"
        case .eye: "Eye opening"
        case .mouth: "Mouth opening"
        }
    }

    func value(_ sample: FaceSample) -> Double? {
        let reading: Double? = switch self {
        case .brow: sample.brow
        case .eye: sample.eye
        case .mouth: sample.mouth
        }
        return reading?.isFinite == true ? reading : nil
    }

    static func ranked(_ sample: FaceSample) -> [(HUDMetric, Double)] {
        allCases.compactMap { metric in
            metric.value(sample).map { (metric, $0) }
        }.sorted { abs($0.1) > abs($1.1) }
    }

    static func percent(_ value: Double) -> String {
        abs(value) < 0.5 ? "0%" : String(format: "%+.0f%%", value)
    }
}

enum HUDStyle {
    static let aqua = Color(red: 0.06, green: 0.94, blue: 0.89)
    static let gold = Color(red: 1, green: 0.84, blue: 0.24)
    static let mint = Color(red: 0.37, green: 0.98, blue: 0.71)
    static let panel = Color(red: 0.062, green: 0.085, blue: 0.094)
    static let secondary = Color.white.opacity(0.69)
}

extension GraphicsContext {
    func hudDot(_ center: CGPoint, _ radius: CGFloat, _ color: Color) {
        fill(Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                    width: radius * 2, height: radius * 2)), with: .color(color))
    }

    func hudLine(_ from: CGPoint, _ to: CGPoint, _ color: Color, width: CGFloat = 1) {
        var line = Path()
        line.move(to: from)
        line.addLine(to: to)
        stroke(line, with: .color(color), lineWidth: width)
    }
}

enum HUDPlacement {
    // A missing chart is preferable to drawing on top of the adjacent participant.
    static func panel(near box: CGRect, size: CGSize, bounds: CGRect, obstacles: [CGRect]) -> CGRect? {
        guard !box.isEmpty, size.width > 0, size.height > 0,
              bounds.width >= size.width, bounds.height >= size.height else { return nil }
        let lead = min(58, max(16, size.width * 0.24))
        let cy = box.midY - size.height / 2
        let cx = box.midX - size.width / 2
        let candidates = [
            CGPoint(x: box.maxX + lead, y: cy),
            CGPoint(x: box.minX - size.width - lead, y: cy),
            CGPoint(x: box.maxX + 10, y: cy),
            CGPoint(x: box.minX - size.width - 10, y: cy),
            CGPoint(x: cx, y: box.maxY + 14),
            CGPoint(x: cx, y: box.minY - size.height - 14)
        ]
        for origin in candidates {
            let rect = CGRect(x: min(max(origin.x, bounds.minX), bounds.maxX - size.width),
                              y: min(max(origin.y, bounds.minY), bounds.maxY - size.height),
                              width: size.width, height: size.height)
            let padded = rect.insetBy(dx: -4, dy: -4)
            if !box.intersects(padded) && !obstacles.contains(where: { $0.intersects(padded) }) {
                return rect
            }
        }
        return nil
    }

    static func badge(near box: CGRect, size: CGSize, bounds: CGRect, obstacles: [CGRect]) -> CGRect? {
        guard bounds.width >= size.width, bounds.height >= size.height else { return nil }
        let x = min(max(box.midX - size.width / 2, bounds.minX), bounds.maxX - size.width)
        let gap = min(30, max(10, box.height * 0.24))
        for y in [box.maxY + gap, box.maxY + 6, box.minY - size.height - 6] {
            let rect = CGRect(x: x, y: y, width: size.width, height: size.height)
            if bounds.contains(rect) && !obstacles.contains(where: { $0.intersects(rect.insetBy(dx: -3, dy: -3)) }) {
                return rect
            }
        }
        return nil
    }
}

/// Box coordinates are measured against the image. These remain available
/// when the CPU fallback has no anatomical landmarks or calibrated baseline.
enum HUDSignal: Equatable {
    case calibrated(HUDMetric)
    case centerX, width

    static func boxOnly(_ face: FaceSample) -> Bool { !face.hasLandmarks && face.quality == 0 }

    static func channels(_ face: FaceSample, history: [AnalysisFrame], now: Double) -> [Self] {
        if boxOnly(face) { return [.centerX, .width] }
        // Weight recent activity to keep nearly equal readouts from exchanging
        // rows on every frame. A currently missing metric must never be shown.
        let current = HUDMetric.ranked(face)
        var scores = Dictionary(uniqueKeysWithValues: current.map { ($0.0, abs($0.1)) })
        var last = now
        for frame in history.reversed() where frame.time < now {
            guard frame.time >= now - 0.5, last - frame.time <= 0.3,
                  let match = frame.faces.first(where: { $0.id == face.id }) else { break }
            for (metric, _) in current {
                if let reading = metric.value(match) {
                    scores[metric, default: 0] += abs(reading) * (1 - (now - frame.time) * 2)
                }
            }
            last = frame.time
        }
        return current.sorted { (scores[$0.0] ?? 0) > (scores[$1.0] ?? 0) }.map { .calibrated($0.0) }
    }

    var title: String {
        switch self {
        case .calibrated(let metric): metric.name
        case .centerX: "Center X"
        case .width: "Box width"
        }
    }

    func value(_ face: FaceSample) -> Double? {
        switch self {
        case .calibrated(let metric): return metric.value(face)
        case .centerX, .width:
            guard !face.box.isEmpty, !face.box.isInfinite else { return nil }
            let fraction = self == .centerX ? face.box.midX : face.box.width
            return (0...1).contains(fraction) ? fraction * 100 : nil
        }
    }

    func format(_ value: Double) -> String {
        switch self {
        case .calibrated: return HUDMetric.percent(value)
        case .centerX, .width: return String(format: "%.1f%%", value)
        }
    }

    /// Split traces at a missed detection or missing reading. Never draw
    /// through an occlusion, even when the track id survives it.
    func segments(_ history: [AnalysisFrame], face: FaceSample, now: Double) -> [[CGPoint]] {
        var paths: [[CGPoint]] = []
        var prior: Double?
        func append(_ t: Double, _ observation: FaceSample?) {
            guard let reading = observation.flatMap(value) else { prior = nil; return }
            if prior.map({ t - $0 > 0.3 }) ?? true { paths.append([]) }
            paths[paths.count - 1].append(CGPoint(x: t, y: reading))
            prior = t
        }
        for frame in history where frame.time >= now - 3 && frame.time < now {
            append(frame.time, frame.faces.first { $0.id == face.id })
        }
        append(now, face)
        return paths
    }
}

struct FaceHUD: View {
    let frame: AnalysisFrame?
    let history: [AnalysisFrame]
    let selected: Int?
    let showDetails: Bool
    var bottomInset: CGFloat = 0

    var body: some View {
        Canvas { context, size in
            guard let frame, size.width > 24, size.height > 24 else { return }
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 6)
            var space = bounds
            space.size.height = max(0, bounds.height - max(0, bottomInset))
            let scale = CGAffineTransform(scaleX: size.width, y: size.height)
            let faces = frame.faces.sorted { $0.id == selected && $1.id != selected }
            let boxes = faces.map { $0.box.applying(scale).intersection(bounds) }
            var obstacles = boxes.filter { !$0.isEmpty }
            if showDetails {
                for pose in frame.poses where (0...0.201).contains(frame.time - pose.time) {
                    skeleton(context, pose: pose, scale: scale, bounds: space, obstacles: &obstacles)
                }
            }
            for (face, box) in zip(faces, boxes) where !box.isEmpty {
                let focused = face.id == selected
                reticle(context, box: box, focused: focused)
                if showDetails { landmarks(context, face: face, scale: scale, box: box, prominent: focused || faces.count == 1) }
                guard box.intersects(space) else { continue }
                let limit = showDetails && box.width >= 34 ? (focused ? 3 : 2) : 0
                let width = min(228, max(150, size.width * 0.13, min(size.width * 0.165, box.width * 1.35)))
                let rows = limit == 0 ? [] : Array(HUDSignal.channels(face, history: history, now: frame.time)
                    .filter { $0.value(face) != nil }.prefix(limit))
                let compact = CGSize(width: 138, height: 25)
                let options = rows.isEmpty ? [compact] : [
                    CGSize(width: width, height: width * 0.268 * CGFloat(rows.count) + 7),
                    CGSize(width: 138, height: 36 * CGFloat(rows.count) + 6),
                    compact
                ]
                guard let rect = options.lazy.compactMap({
                    HUDPlacement.panel(near: box, size: $0, bounds: space, obstacles: obstacles)
                }).first else {
                    smallID(context, box: box, face: face)
                    continue
                }
                obstacles.append(rect)
                connector(context, box: box, panel: rect)
                glass(context, rect: rect, focused: focused)
                let cue = cueDetails(face)
                let badgeShown = rect.height > compact.height && badge(context, box: box, face: face, cue: cue,
                    width: width, bounds: space, obstacles: &obstacles)
                if rect.height == compact.height {
                    let text = Text("#\(face.id)  ").bold().foregroundColor(HUDStyle.aqua) + Text(cue.text).foregroundColor(.white)
                    context.draw(text.font(.system(size: 11, weight: .medium)), at: CGPoint(x: rect.midX, y: rect.midY))
                } else {
                    if !badgeShown { smallID(context, box: box, face: face) }
                    let height = (rect.height - 6) / CGFloat(rows.count)
                    let pad = max(8, rect.width * 0.065)
                    for (index, signal) in rows.enumerated() {
                        let row = CGRect(x: rect.minX + pad, y: rect.minY + 3 + height * CGFloat(index),
                                         width: rect.width - pad * 2, height: height)
                        metricRow(context, rect: row, signal: signal, face: face, now: frame.time, first: index == 0)
                    }
                }
            }
        }.allowsHitTesting(false)
        .accessibilityLabel("Face tracking")
        .accessibilityValue(frame?.faces.map { "Track \($0.id), " + cueDetails($0).text }.joined(separator: ". ") ?? "No tracks")
    }

    private func smallID(_ context: GraphicsContext, box: CGRect, face: FaceSample) {
        guard box.width >= 19, box.height >= 15 else { return }
        let tag = CGRect(x: box.minX, y: box.minY, width: min(38, box.width), height: 15)
        context.fill(Path(roundedRect: tag, cornerRadius: 4), with: .color(.black.opacity(0.72)))
        context.draw(Text("#\(face.id)").font(.system(size: 9, weight: .semibold)).foregroundColor(HUDStyle.aqua),
                     at: CGPoint(x: tag.midX, y: tag.midY))
    }

    private struct Cue {
        let text: String
        let tint: Color

        init(_ text: String, _ tint: Color = HUDStyle.aqua) {
            self.text = text
            self.tint = tint
        }
    }

    private func cueDetails(_ face: FaceSample) -> Cue {
        if HUDSignal.boxOnly(face) { return Cue("Box only", Color(red: 0.48, green: 0.82, blue: 1)) }
        if face.quality < 0.5 { return Cue("Low signal", HUDStyle.gold) }
        let ranked = HUDMetric.ranked(face)
        guard let (metric, value) = ranked.first else { return Cue("Calibrating") }
        if !showDetails { return Cue("\(metric.shortName) \(HUDMetric.percent(value))") }
        for (metric, value) in ranked {
            switch metric {
            case .brow where abs(value) >= 10: return Cue(value > 0 ? "Brow higher" : "Brow lower", HUDStyle.gold)
            case .eye where abs(value) >= 18:
                return Cue(value > 0 ? "Eyes wider" : "Eyes narrower", Color(red: 0.79, green: 0.69, blue: 1))
            case .mouth where abs(value) >= 22:
                return Cue(value > 0 ? "Mouth wider" : "Mouth narrower", HUDStyle.mint)
            default: break
            }
        }
        if let degrees = face.dynamics?.roll, degrees.isFinite && abs(degrees) >= 8 {
            return Cue(String(format: "Tilt %+.0f°", degrees))
        }
        if let rate = face.dynamics?.blinkRate, rate.isFinite {
            return Cue(String(format: "%.0f blinks/min", rate))
        }
        return Cue("Near baseline")
    }

    private func badge(_ context: GraphicsContext, box: CGRect, face: FaceSample, cue: Cue, width: CGFloat,
                       bounds: CGRect, obstacles: inout [CGRect]) -> Bool {
        let pointSize = min(15, max(11, width * 0.07))
        let tint = cue.tint
        let track = Text("Track \(face.id)").font(.system(size: pointSize, weight: .semibold)).foregroundColor(.white)
        let info = Text(cue.text).font(.system(size: pointSize, weight: .medium)).foregroundColor(tint)
        let a = context.resolve(track).measure(in: bounds.size)
        let b = context.resolve(info).measure(in: bounds.size)
        let size = CGSize(width: a.width + b.width + 36, height: pointSize * 2)
        guard let rect = HUDPlacement.badge(near: box, size: size, bounds: bounds, obstacles: obstacles) else { return false }
        obstacles.append(rect)
        let shape = Path(roundedRect: rect, cornerRadius: size.height / 2)
        context.fill(shape, with: .color(.black.opacity(0.69)))
        context.stroke(shape, with: .color(tint.opacity(0.82)), lineWidth: 1)
        context.hudDot(CGPoint(x: rect.minX + 11, y: rect.midY), pointSize * 0.19, tint)
        context.draw(track, at: CGPoint(x: rect.minX + 18, y: rect.midY), anchor: .leading)
        context.draw(info, at: CGPoint(x: rect.maxX - 10, y: rect.midY), anchor: .trailing)
        return true
    }

    private func glass(_ context: GraphicsContext, rect: CGRect, focused: Bool) {
        let radius = min(13, rect.width * 0.058)
        let shape = Path(roundedRect: rect, cornerRadius: radius)
        context.fill(Path(roundedRect: rect.offsetBy(dx: 0, dy: 2), cornerRadius: radius),
                     with: .color(.black.opacity(0.12)))
        context.fill(shape, with: .linearGradient(
            Gradient(colors: [Color(white: 0.12).opacity(0.83), HUDStyle.panel.opacity(0.73), .black.opacity(0.8)]),
            startPoint: rect.origin, endPoint: CGPoint(x: rect.maxX, y: rect.maxY)))
        if focused { context.stroke(shape, with: .color(HUDStyle.aqua.opacity(0.24)), lineWidth: 4) }
        context.stroke(shape, with: .color(focused ? HUDStyle.aqua : .white.opacity(0.48)), lineWidth: 1)
    }

    /// The mesh only connects actual landmark observations within one face.
    /// It is a local-neighbour overlay, independent of Vision's point order.
    private func landmarks(_ context: GraphicsContext, face: FaceSample, scale: CGAffineTransform,
                           box: CGRect, prominent: Bool) {
        let points = face.points.map { $0.applying(scale) }.filter { box.insetBy(dx: -4, dy: -4).contains($0) }
        let tint = HUDStyle.aqua
        let radius = min(1.55, max(0.72, box.width * 0.009))
        if box.width >= 60 && !points.isEmpty {
            let cap = box.width * 0.30
            var mesh = Path()
            for (i, p) in points.enumerated() {
                var candidates: [(index: Int, d: CGFloat)] = []
                for j in points.indices where i != j {
                    let dx = points[j].x - p.x, dy = points[j].y - p.y
                    let d = dx * dx + dy * dy
                    guard d > 1 && d < cap * cap else { continue }
                    let k = candidates.firstIndex { $0.d > d } ?? candidates.count
                    if k < 3 {
                        candidates.insert((j, d), at: k)
                        if candidates.count > 3 { candidates.removeLast() }
                    }
                }
                for near in candidates where near.index > i {
                    mesh.move(to: p)
                    mesh.addLine(to: points[near.index])
                }
            }
            context.stroke(mesh, with: .color(tint.opacity(prominent ? 0.45 : 0.27)), lineWidth: 0.58)
        }
        for p in points {
            context.hudDot(p, radius + 0.5, .black.opacity(0.36))
            context.hudDot(p, radius, tint.opacity(0.94))
        }
    }

    private func skeleton(_ context: GraphicsContext, pose: PostureSample, scale: CGAffineTransform,
                          bounds: CGRect, obstacles: inout [CGRect]) {
        let points = pose.joints.mapValues { $0.applying(scale) }
        let prominent = selected == nil || selected == pose.track
        let color = HUDStyle.mint.opacity(prominent ? 0.95 : 0.38)
        for (a, b) in PostureSample.bones {
            guard let start = points[a], let end = points[b] else { continue }
            context.hudLine(start, end, .black.opacity(0.36), width: 3)
            context.hudLine(start, end, color, width: 1.5)
        }
        for p in points.values {
            context.hudDot(p, 3.5, .black.opacity(0.64))
            context.hudDot(p, 2, color)
        }
        guard prominent, let tilt = pose.shoulderTilt, tilt.isFinite,
              let a = points[.leftShoulder], let b = points[.rightShoulder],
              abs(a.x - b.x) > 78 else { return }
        let center = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 + 14)
        let rect = CGRect(x: center.x - 34, y: center.y - 9, width: 68, height: 18)
        guard bounds.contains(rect), !obstacles.contains(where: { $0.intersects(rect) }) else { return }
        obstacles.append(rect)
        let angle = abs(tilt) < 0.5 ? "0°" : String(format: "%+.0f°", tilt)
        context.fill(Path(roundedRect: rect, cornerRadius: 9), with: .color(.black.opacity(0.72)))
        context.draw(Text("Tilt \(angle)").font(.system(size: 10, weight: .semibold)).foregroundColor(color),
                     at: center)
    }

    private func reticle(_ context: GraphicsContext, box: CGRect, focused: Bool) {
        let arm = min(18, min(box.width, box.height) * 0.14)
        var path = Path()
        for x in [box.minX, box.maxX] {
            for y in [box.minY, box.maxY] {
                path.move(to: CGPoint(x: x, y: y + (y == box.minY ? arm : -arm)))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + (x == box.minX ? arm : -arm), y: y))
            }
        }
        context.stroke(path, with: .color(.black.opacity(0.4)), lineWidth: focused ? 4 : 3)
        context.stroke(path, with: .color(HUDStyle.aqua.opacity(0.25)), lineWidth: focused ? 6 : 3)
        context.stroke(path, with: .color(HUDStyle.aqua), lineWidth: focused ? 3 : 2)
    }

    private func connector(_ context: GraphicsContext, box: CGRect, panel: CGRect) {
        let right = panel.minX >= box.maxX
        let side = right || panel.maxX <= box.minX
        let below = panel.minY >= box.maxY
        let from = side ? CGPoint(x: right ? box.maxX : box.minX, y: box.midY)
                        : CGPoint(x: box.midX, y: below ? box.maxY : box.minY)
        let to = side ? CGPoint(x: right ? panel.minX : panel.maxX, y: panel.minY + min(24, panel.height * 0.25))
                      : CGPoint(x: panel.midX, y: below ? panel.minY : panel.maxY)
        let corner = side ? CGPoint(x: to.x + (right ? -1 : 1) * min(15, abs(to.x - from.x) / 3), y: to.y) : to
        context.hudDot(from, 1.8, HUDStyle.aqua)
        context.hudLine(from, corner, HUDStyle.aqua)
        context.hudLine(corner, to, HUDStyle.aqua)
    }

    private func metricRow(_ context: GraphicsContext, rect: CGRect, signal: HUDSignal, face: FaceSample,
                           now: Double, first: Bool) {
        guard let value = signal.value(face) else { return }
        let color = first ? HUDStyle.gold : HUDStyle.aqua
        let font = min(17, max(11, rect.width * 0.088))
        if !first { context.hudLine(rect.origin, CGPoint(x: rect.maxX, y: rect.minY), .white.opacity(0.23)) }
        let center = rect.minY + rect.height * 0.25
        let valueText = Text(signal.format(value)).font(.system(size: font + 0.5, weight: .semibold))
            .monospacedDigit().foregroundColor(color)
        let valueWidth = context.resolve(valueText).measure(in: rect.size).width
        var name = signal.title
        if case .calibrated(let metric) = signal,
           context.resolve(Text(name).font(.system(size: font, weight: .medium))).measure(in: rect.size).width
            + valueWidth + 5 > rect.width { name = metric.shortName }
        context.draw(Text(name).font(.system(size: font, weight: .medium)).foregroundColor(.white),
                     at: CGPoint(x: rect.minX, y: center), anchor: .leading)
        context.draw(valueText, at: CGPoint(x: rect.maxX, y: center), anchor: .trailing)
        let chart = CGRect(x: rect.minX, y: rect.minY + rect.height * 0.50,
                           width: rect.width, height: rect.height * 0.38)
        let segments = signal.segments(history, face: face, now: now)
        var low = 0.0, high = 0.0
        if case .calibrated = signal {
            low = -5
            high = 5
        } else {
            low = value - 0.5
            high = value + 0.5
        }
        for samples in segments {
            for item in samples {
                low = min(low, item.y)
                high = max(high, item.y)
            }
        }
        func y(_ reading: Double) -> CGFloat { chart.maxY - chart.height * (reading - low) / (high - low) }
        let reference: CGFloat
        if case .calibrated = signal { reference = y(0) } else { reference = chart.maxY }
        var guide = Path()
        guide.move(to: CGPoint(x: chart.minX, y: reference))
        guide.addLine(to: CGPoint(x: chart.maxX, y: reference))
        context.stroke(guide, with: .color(color.opacity(0.41)), style: StrokeStyle(lineWidth: 0.7, dash: [2, 3]))
        for samples in segments {
            var trace = Path()
            var start: CGPoint?
            var end = CGPoint.zero
            for sample in samples {
                let p = CGPoint(x: chart.maxX - (now - sample.x) * chart.width / 3, y: y(sample.y))
                if start == nil { trace.move(to: p); start = p }
                else { trace.addLine(to: p) }
                end = p
            }
            guard let start else { continue }
            if samples.count > 1 {
                var fill = trace
                fill.addLine(to: CGPoint(x: end.x, y: chart.maxY))
                fill.addLine(to: CGPoint(x: start.x, y: chart.maxY))
                fill.closeSubpath()
                context.fill(fill, with: .linearGradient(Gradient(colors: [color.opacity(0.36), color.opacity(0.04)]),
                             startPoint: chart.origin, endPoint: CGPoint(x: chart.minX, y: chart.maxY)))
                context.stroke(trace, with: .color(color.opacity(0.12)), lineWidth: 3.4)
                context.stroke(trace, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
            }
            context.hudDot(end, end.x == chart.maxX ? 1.9 : 1, color)
        }
    }
}

private extension HUDMetric {
    var shortName: String {
        switch self {
        case .brow: "Brow"
        case .eye: "Eye"
        case .mouth: "Mouth"
        }
    }
}
