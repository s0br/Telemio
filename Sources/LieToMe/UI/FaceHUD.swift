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
    static let aqua = Color(red: 0.45, green: 0.87, blue: 0.81)
    static let gold = Color(red: 1, green: 0.82, blue: 0.29)
    static let mint = Color(red: 0.37, green: 0.98, blue: 0.71)
    static let panel = Color(red: 0.079, green: 0.083, blue: 0.09)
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
    // Prefer a full panel beside the track. Never cover another face to fit it.
    static func panel(near box: CGRect, size: CGSize, bounds: CGRect, obstacles: [CGRect]) -> CGRect? {
        guard bounds.width >= size.width, bounds.height >= size.height else { return nil }
        let gap: CGFloat = size.width < 155 ? 12 : 25
        let candidates = [
            CGPoint(x: box.maxX + gap, y: box.midY - size.height / 2),
            CGPoint(x: box.minX - size.width - gap, y: box.midY - size.height / 2),
            CGPoint(x: box.midX - size.width / 2, y: box.maxY + 12),
            CGPoint(x: box.midX - size.width / 2, y: box.minY - size.height - 12)
        ]
        for origin in candidates {
            let rect = CGRect(x: min(max(origin.x, bounds.minX), bounds.maxX - size.width),
                              y: min(max(origin.y, bounds.minY), bounds.maxY - size.height),
                              width: size.width, height: size.height)
            if !obstacles.contains(where: { $0.intersects(rect.insetBy(dx: -4, dy: -4)) }) {
                return rect
            }
        }
        return nil
    }
}

struct FaceHUD: View {
    let frame: AnalysisFrame?
    let history: [AnalysisFrame]
    let selected: Int?
    let showDetails: Bool

    var body: some View {
        Canvas { context, size in
            guard let frame, size.width > 24, size.height > 24 else { return }
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 6)
            let scale = CGAffineTransform(scaleX: size.width, y: size.height)
            let faces = frame.faces.sorted { $0.id == selected && $1.id != selected }
            let boxes = faces.map { $0.box.applying(scale).intersection(bounds) }
            var obstacles = boxes
            if showDetails {
                for pose in frame.poses where (0...0.201).contains(frame.time - pose.time) {
                    skeleton(context, pose: pose, scale: scale, bounds: bounds, obstacles: &obstacles)
                }
            }
            for (face, box) in zip(faces, boxes) where !box.isEmpty {
                let focused = face.id == selected
                let tint = HUDStyle.aqua
                reticle(context, box: box, focused: focused)
                if showDetails {
                    let radius = min(1.5, max(0.7, box.width / 100))
                    for point in face.points {
                        context.hudDot(point.applying(scale), radius, tint.opacity(0.85))
                    }
                }
                let readings = HUDMetric.ranked(face)
                let rows = showDetails ? min(readings.count, focused ? 3 : 2) : 0
                let full = CGSize(width: size.width > 1080 ? 172 : 149, height: 25 + 37 * CGFloat(rows))
                let compact = CGSize(width: 134, height: 24)
                let candidates = rows > 0 ? [full, compact] : [compact]
                let panel = candidates.lazy.compactMap {
                    HUDPlacement.panel(near: box, size: $0, bounds: bounds, obstacles: obstacles)
                }.first
                guard let panel else {
                    let tag = CGRect(x: box.minX, y: box.minY, width: min(48, box.width), height: 18)
                    context.fill(Path(roundedRect: tag, cornerRadius: 4), with: .color(.black.opacity(0.8)))
                    context.draw(Text("#\(face.id)").font(.system(size: 10, weight: .bold)).foregroundColor(tint),
                                 at: CGPoint(x: tag.midX, y: tag.midY))
                    continue
                }
                obstacles.append(panel)
                connector(context, box: box, panel: panel)
                let shape = Path(roundedRect: panel, cornerRadius: panel.height > 25 ? 10 : 12)
                context.fill(shape, with: .linearGradient(
                    Gradient(colors: [HUDStyle.panel.opacity(0.86), .black.opacity(0.77)]),
                    startPoint: panel.origin, endPoint: CGPoint(x: panel.maxX, y: panel.maxY)))
                context.stroke(shape, with: .color(focused ? tint : .white.opacity(0.42)), lineWidth: 0.9)
                let expanded = panel.height > 25
                let title = expanded ? "TRACK \(face.id)" : "#\(face.id)"
                context.draw(Text(title).font(.system(size: 10, weight: .bold)).foregroundColor(tint),
                             at: CGPoint(x: panel.minX + 9, y: panel.minY + 12), anchor: .leading)
                var status = face.points.isEmpty && face.quality == 0 ? "Box only" : face.quality < 0.5 ? "Poor signal" : "Calibrating"
                if let (metric, value) = readings.first {
                    status = expanded ? "Δ vs baseline" : "\(metric.shortName) \(HUDMetric.percent(value))"
                }
                context.draw(Text(status).font(.system(size: expanded ? 10 : 11, weight: .medium))
                    .foregroundColor(expanded ? HUDStyle.secondary : .white),
                    at: CGPoint(x: panel.maxX - 9, y: panel.minY + 12), anchor: .trailing)
                if expanded {
                    for (index, item) in readings.prefix(rows).enumerated() {
                        let rect = CGRect(x: panel.minX + 9, y: panel.minY + 24 + CGFloat(index) * 37,
                                          width: panel.width - 18, height: 37)
                        metricRow(context, rect: rect, metric: item.0, value: item.1,
                                  color: index == 0 ? HUDStyle.gold : tint, id: face.id, now: frame.time)
                    }
                }
            }
        }
        .allowsHitTesting(false)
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
        let arm = min(15, min(box.width, box.height) * 0.14)
        var path = Path()
        for x in [box.minX, box.maxX] {
            for y in [box.minY, box.maxY] {
                path.move(to: CGPoint(x: x, y: y + (y == box.minY ? arm : -arm)))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + (x == box.minX ? arm : -arm), y: y))
            }
        }
        context.stroke(path, with: .color(.black.opacity(0.4)), lineWidth: focused ? 4 : 3)
        context.stroke(path, with: .color(HUDStyle.aqua), lineWidth: focused ? 2.5 : 1.6)
    }

    private func connector(_ context: GraphicsContext, box: CGRect, panel: CGRect) {
        let right = panel.minX >= box.maxX
        let side = right || panel.maxX <= box.minX
        let below = panel.minY >= box.maxY
        let from = side ? CGPoint(x: right ? box.maxX : box.minX, y: box.midY)
                        : CGPoint(x: box.midX, y: below ? box.maxY : box.minY)
        let to = side ? CGPoint(x: right ? panel.minX : panel.maxX, y: panel.minY + 12)
                      : CGPoint(x: panel.midX, y: below ? panel.minY : panel.maxY)
        let corner = side ? CGPoint(x: to.x + (right ? -7 : 7), y: to.y) : to
        context.hudDot(from, 1.8, HUDStyle.aqua)
        context.hudLine(from, corner, HUDStyle.aqua)
        context.hudLine(corner, to, HUDStyle.aqua)
    }

    private func metricRow(_ context: GraphicsContext, rect: CGRect, metric: HUDMetric, value: Double,
                           color: Color, id: Int, now: Double) {
        context.hudLine(rect.origin, CGPoint(x: rect.maxX, y: rect.minY), .white.opacity(0.19))
        context.draw(Text(metric.name).font(.system(size: 11, weight: .medium)).foregroundColor(.white),
                     at: CGPoint(x: rect.minX, y: rect.minY + 10), anchor: .leading)
        context.draw(Text(HUDMetric.percent(value)).font(.system(size: 12, weight: .bold)).foregroundColor(color),
                     at: CGPoint(x: rect.maxX, y: rect.minY + 10), anchor: .trailing)
        let mid = rect.maxY - 11
        context.hudLine(CGPoint(x: rect.minX, y: mid), CGPoint(x: rect.maxX, y: mid), color.opacity(0.22))
        let samples = history.compactMap { frame -> CGPoint? in
            guard frame.time < now, frame.time >= now - 3,
                  let face = frame.faces.first(where: { $0.id == id }),
                  let reading = metric.value(face) else { return nil }
            return CGPoint(x: frame.time, y: reading)
        } + [CGPoint(x: now, y: value)]
        let peak = max(10, samples.map { abs($0.y) }.max() ?? 0)
        var path = Path()
        var last = -Double.infinity
        for point in samples {
            let p = CGPoint(x: rect.maxX - (now - point.x) * rect.width / 3, y: mid - 7 * point.y / peak)
            if point.x - last > 0.3 { path.move(to: p) } else { path.addLine(to: p) }
            last = point.x
        }
        context.stroke(path, with: .color(color.opacity(0.14)), lineWidth: 3)
        context.stroke(path, with: .color(color), lineWidth: 1.25)
        context.hudDot(CGPoint(x: rect.maxX, y: mid - 7 * value / peak), 1.8, color)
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
