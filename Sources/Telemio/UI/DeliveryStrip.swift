import SwiftUI

/// Positions are fractions of a fixed 15-second window. Both inputs stay on the
/// source clock even during startup, a dropout or a delayed audio callback.
struct DeliveryHistory {
    struct Bar {
        let center: Double
        let level: Double
    }

    static let duration = 15.0
    static let window = 0.1
    let mic: [Bar]
    let meeting: [Bar]
    let bands: [Range<Double>]

    init(mic: [VoicePoint], meeting: [VoicePoint], overlaps: [Range<Double>], now: Double) {
        let start = now - Self.duration
        func position(_ time: Double) -> Double { (time - start) / Self.duration }
        func bars(_ points: [VoicePoint]) -> [Bar] {
            points.compactMap { point in
                guard now.isFinite, point.time.isFinite, point.time > max(0, start), point.time <= now,
                      !point.flags.contains(.invalid) else { return nil }
                // VoicePoint timestamps mark the end of a completed 100 ms window.
                let visible = min(Self.window, point.time - max(0, start))
                let center = position(point.time - visible / 2)
                if point.flags.contains(.digitalSilence) { return Bar(center: center, level: 0) }
                guard let db = point.displayLevel else { return nil }
                return Bar(center: center, level: min(1, max(0, (db + 46) / 46)))
            }
        }
        self.mic = bars(mic)
        self.meeting = bars(meeting)
        bands = self.mic.isEmpty || self.meeting.isEmpty ? [] : overlaps.compactMap { span in
            guard span.lowerBound.isFinite, span.upperBound.isFinite else { return nil }
            let left = max(0, start, span.lowerBound)
            let right = min(now, span.upperBound)
            return left < right ? position(left)..<position(right) : nil
        }
    }
}

struct DeliveryStrip: View {
    let title: String
    let reason: String
    let mic: [VoicePoint]
    let meeting: [VoicePoint]
    let overlaps: [Range<Double>]
    let now: Double
    let replay: (() -> Void)?
    let dismiss: () -> Void
    let snooze: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let history = DeliveryHistory(mic: mic, meeting: meeting, overlaps: overlaps, now: now)
            if width < 600 {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform").foregroundStyle(HUDStyle.aqua).accessibilityHidden(true)
                        headline(15).frame(maxWidth: .infinity, alignment: .leading)
                        controls(compact: true)
                    }
                    detail(11.5).fixedSize(horizontal: false, vertical: true)
                    DeliveryLevels(history: history, compact: true)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
            } else {
                let inset = min(22, width * 0.017)
                HStack(spacing: inset) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Image(systemName: "waveform").accessibilityHidden(true)
                            Text("LIVE COACH").tracking(1.4)
                        }
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(HUDStyle.aqua)
                        headline(width < 800 ? 18 : 21)
                        detail(width < 800 ? 12 : 13)
                    }
                    .frame(width: min(460, max(242, width * 0.35)), alignment: .leading)
                    .accessibilityElement(children: .combine)
                    Rectangle().fill(.white.opacity(0.23)).frame(width: 1, height: 62)
                    DeliveryLevels(history: history, compact: false).frame(height: 64)
                    controls(compact: false)
                }
                .padding(.horizontal, inset)
                .frame(width: width, height: proxy.size.height)
            }
        }
        .frame(height: 92)
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background {
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            shape.fill(Color(red: 0.095, green: 0.102, blue: 0.115))
            shape.strokeBorder(.white.opacity(0.12), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coach.delivery.strip")
    }

    private func headline(_ size: CGFloat) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(verbatim: title).font(.system(size: size, weight: .bold)).lineLimit(1)
            Text(verbatim: title).font(.system(size: min(13.5, size * 0.77), weight: .bold))
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }.help(title)
    }

    private func detail(_ size: CGFloat) -> some View {
        Text(verbatim: reason).font(.system(size: size))
            .lineLimit(2).foregroundStyle(.white.opacity(0.78)).help(reason)
    }

    private func controls(compact: Bool) -> some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 4))
        return layout {
            if let replay {
                Button(action: replay) {
                    HStack(spacing: 5) {
                        Image(systemName: "gobackward.15").font(.system(size: 15, weight: .medium))
                        if !compact { Text("Replay 15s").font(.system(size: 12, weight: .medium)) }
                    }
                    .frame(width: compact ? 28 : 104, height: compact ? 24 : 32)
                    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.22)))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Replay the last 15 seconds").accessibilityIdentifier("coach.delivery.replay")
                .help("Replay the last 15 seconds")
            }
            HStack(spacing: 4) {
                Button(action: snooze) {
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                        if !compact { Text("60s") }
                    }
                    .frame(width: compact ? 26 : 50, height: 24).contentShape(Rectangle())
                }
                .accessibilityLabel("Snooze coaching for 60 seconds").accessibilityIdentifier("coach.delivery.snooze")
                .help("Snooze coaching for 60 seconds")
                Button(action: dismiss) {
                    Image(systemName: "xmark").frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .accessibilityLabel("Dismiss this suggestion").accessibilityIdentifier("coach.delivery.dismiss")
                .help("Dismiss this suggestion")
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.76))
        }
        .fixedSize()
    }
}

private struct DeliveryLevels: View {
    let history: DeliveryHistory
    let compact: Bool

    var body: some View {
        HStack(spacing: compact ? 7 : 11) {
            VStack(alignment: .leading, spacing: 0) {
                Text("You").foregroundStyle(HUDStyle.reviewed).frame(maxHeight: .infinity)
                Text("Meeting").foregroundStyle(HUDStyle.aqua).frame(maxHeight: .infinity)
            }
            .font(.system(size: compact ? 10 : 12, weight: .semibold)).fixedSize(horizontal: true, vertical: false)
            Canvas { context, size in
                let width = size.width - 3
                guard width > 0, size.height > 0 else { return }
                let amber = Color(red: 1, green: 0.74, blue: 0.24)
                for band in history.bands {
                    let rect = CGRect(x: width * band.lowerBound, y: 0,
                                      width: width * (band.upperBound - band.lowerBound), height: size.height)
                    context.fill(Path(rect), with: .color(amber.opacity(0.28)))
                    context.stroke(Path(rect), with: .color(amber.opacity(0.52)), lineWidth: 0.5)
                }
                func lane(_ bars: [DeliveryHistory.Bar], at y: CGFloat, color: Color) {
                    guard !bars.isEmpty else {
                        let label = Text("No data").font(.system(size: compact ? 10 : 11)).foregroundColor(HUDStyle.secondary)
                        context.draw(label, at: CGPoint(x: 0, y: y), anchor: .leading)
                        return
                    }
                    let thickness = min(3, width * DeliveryHistory.window / DeliveryHistory.duration * 0.58)
                    var path = Path()
                    for bar in bars {
                        let height = max(1, size.height * 0.43 * bar.level)
                        let rect = CGRect(x: bar.center * width - thickness / 2, y: y - height / 2,
                                          width: thickness, height: height)
                        path.addRoundedRect(in: rect, cornerSize: CGSize(width: thickness / 2, height: thickness / 2))
                    }
                    context.fill(path, with: .color(color))
                }
                lane(history.mic, at: size.height * 0.25, color: HUDStyle.reviewed)
                lane(history.meeting, at: size.height * 0.75, color: HUDStyle.aqua)
                if !history.mic.isEmpty || !history.meeting.isEmpty {
                    let top = CGPoint(x: width, y: 3)
                    context.hudLine(top, CGPoint(x: width, y: size.height), .white.opacity(0.76), width: 0.8)
                    context.hudDot(top, 2.5, HUDStyle.aqua)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Audio levels over the last 15 seconds")
        .accessibilityValue(summary)
        .help("Microphone and meeting audio over the last 15 seconds. Amber marks overlap. Gaps indicate missing measurements.")
    }

    private var summary: String {
        func coverage(_ bars: [DeliveryHistory.Bar]) -> String {
            bars.isEmpty ? "no data" : String(format: "%.1f seconds of data", Double(bars.count) * DeliveryHistory.window)
        }
        let count = history.bands.count
        return "You, \(coverage(history.mic)). Meeting, \(coverage(history.meeting)). \(count) \(count == 1 ? "overlap" : "overlaps")."
    }
}
