import SwiftUI
import UniformTypeIdentifiers

extension VoicePoint {
    var displayLevel: Double? {
        guard !flags.contains(.invalid), let levelDB, levelDB.isFinite else { return nil }
        return levelDB
    }
}

/// All readings come from one source mix, independent of face and speaker selections.
struct SignalStrip: View {
    let title: String
    let trace: VoiceTrace
    let time: Double
    var compact = false
    var seek: ((Double) -> Void)? = nil
    private let span = 12.0

    var body: some View {
        let window = trace.recent(at: time, span: span)
        let last = window.last.flatMap { (0..<0.25).contains(time - $0.time) ? $0 : nil }
        let hz = last?.usablePitch.map { String(format: "%.0f Hz", $0) } ?? "— Hz"
        let db = last?.displayLevel.map { String(format: "%.0f dBFS", $0) } ?? "— dBFS"
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "waveform").foregroundStyle(HUDStyle.aqua)
                Text(title).lineLimit(1).help(title)
                Spacer(minLength: 2)
                if !compact { Text("12s").foregroundStyle(HUDStyle.secondary) }
            }.font(.system(size: 11, weight: .semibold))
            HStack(spacing: 9) {
                Text(hz).foregroundStyle(HUDStyle.aqua)
                Text(db).foregroundStyle(HUDStyle.gold)
                Spacer(minLength: 0)
            }.font(.system(size: compact ? 12 : 14, weight: .medium, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.85)
            if !compact {
                GeometryReader { proxy in
                    Canvas { ctx, size in
                        let w = size.width, h = size.height
                        for i in 0...4 {
                            let x = w * CGFloat(i) / 4
                            ctx.hudLine(CGPoint(x: x, y: 0), CGPoint(x: x, y: h), .white.opacity(0.09))
                        }
                        var previous: (point: CGPoint, sample: VoicePoint)?
                        for sample in window {
                            let x = w * (1 - (time - sample.time) / span)
                            if let db = sample.displayLevel {
                                let y = h * (1 - max(0, min(1, (db + 65) / 65)) * 0.85)
                                ctx.hudLine(.init(x: x, y: h), .init(x: x, y: y), HUDStyle.gold.opacity(0.54),
                                            width: max(1, w / 175))
                            }
                            guard let hz = sample.usablePitch else { previous = nil; continue }
                            let y = 2 + (h - 4) * (1 - min(1, max(0, (hz - 65) / 335)))
                            let p = CGPoint(x: x, y: y)
                            if let previous, sample.follows(previous.sample) {
                                ctx.hudLine(previous.point, p, HUDStyle.aqua, width: 1.6)
                            } else { ctx.hudDot(p, 1, HUDStyle.aqua) }
                            previous = (p, sample)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { point in
                        guard proxy.size.width > 0 else { return }
                        seek?(max(0, time - span * (1 - point.x / proxy.size.width)))
                    }
                }.frame(height: 48)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("Mix pitch " + (last?.usablePitch == nil ? "unavailable" : hz)
            + ", level " + (last?.displayLevel == nil ? "unavailable" : db))
        .help("Pitch estimate in cyan, RMS level in gold. Gaps indicate unavailable measurements. The signal can contain several voices or music.")
    }
}

struct SignalInspector: View {
    @ObservedObject var s: Session
    var showRecordingAudio = true
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if s.mode != .live && showRecordingAudio {
                SignalStrip(title: s.voiceStatus, trace: s.voice, time: s.time) { t in
                    s.pause()
                    s.seek(t)
                }
            } else if s.mode == .live {
                if s.appAudio { SignalStrip(title: "App mix", trace: s.voice, time: s.time) }
                if s.micAudio { SignalStrip(title: "Microphone", trace: s.microphone, time: s.time) }
                Text(s.performance.summary + (s.deliveryTiming.isEmpty ? "" : "\n" + s.deliveryTiming))
                    .font(.system(size: 10).monospacedDigit()).foregroundStyle(HUDStyle.secondary)
                    .help("Video analysis cost for the last 300 displayed packets. Busy drops exclude OS drops and UI coalescing. Stop capture to export these metrics.")
                if s.liveEnded, let metrics = s.finalLiveMetrics {
                    Button("Export live metrics…", systemImage: "square.and.arrow.up") {
                        export(metrics)
                    }.controlSize(.small)
                    .help("Save aggregate performance, coverage and buffer counts as JSON. No media or conversation text.")
                }
            }
            if s.postureEnabled, !s.liveEnded {
                let matches = s.currentFrame.map { frame in
                    frame.poses.filter { pose in
                        pose.isStable && pose.matchedFace(in: frame) != nil &&
                            (s.selected == nil || pose.track == s.selected)
                    }
                } ?? []
                HStack {
                    Label("Shoulder tilt", systemImage: "figure.stand").foregroundStyle(HUDStyle.secondary)
                    Spacer()
                    if matches.count == 1, let tilt = matches.first?.shoulderTilt {
                        Text(String(format: "%+.1f°", tilt)).monospacedDigit()
                    } else {
                        Text(matches.isEmpty ? "—" : matches.count == 1 ? "—" : "Select track")
                    }
                }.font(.caption).help("Screen angle. Positive slopes down to your right.")
                if let rate = s.shoulderRate {
                    Text(String(format: "Shoulder rhythm  %.0f cycles/min", rate))
                        .font(.caption.monospacedDigit())
                        .help("Experimental periodic movement of both shoulders. Camera motion can distort it.")
                } else {
                    Text(s.selected == nil ? "Select a track for shoulder rhythm" : "Rhythm needs 24 s of steady tracking")
                        .font(.caption).foregroundStyle(HUDStyle.secondary)
                }
            }
        }.padding(.horizontal, 15).padding(.vertical, 12)
    }

    private func export(_ metrics: LiveMetrics) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Telemio-Live-Metrics.json"
        panel.message = "Save the aggregate diagnostics at stop. Excludes window titles, media, captions and speaker names."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try metrics.json().write(to: url, options: .atomic) }
        catch { s.message = "Could not export live metrics. " + error.localizedDescription }
    }
}
