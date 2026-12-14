import SwiftUI

/// The inspector follows a lone face without changing the selection used by
/// the HUD, movement list and timeline. Never aggregate different tracks.
struct FacialSignals: View {
    @ObservedObject var s: Session
    var preview = false

    var body: some View {
        let faces = s.currentFrame?.faces ?? []
        let track = s.selected ?? (faces.count == 1 ? faces.first?.id : nil)
        let now = s.time
        let samples = samples(for: track, at: now)
        let recent = samples.last.flatMap { now - $0.time < 0.35 ? $0.face : nil }
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "face.dashed").foregroundStyle(HUDStyle.aqua)
                Text("Facial movement").fontWeight(.semibold)
                Spacer(minLength: 1)
                if preview { Text(track.map { "Track #\($0)" } ?? "Automatic") } else {
                Menu {
                    Button("Automatic · one face") { s.selected = nil }
                    if !faces.isEmpty {
                        Divider()
                        ForEach(faces.sorted { $0.id < $1.id }) { face in
                            Button("Track \(face.id)") { s.inspectTrack(face.id) }
                        }
                    }
                } label: {
                    Text(s.selected.map { "Track \($0)" } ?? track.map { "Auto · #\($0)" } ?? "Choose track")
                        .monospacedDigit()
                }
                .menuStyle(.borderlessButton).fixedSize()
                .disabled(faces.isEmpty && s.selected == nil)
                .accessibilityLabel("Face track")
                }
            }
            .font(.system(size: 12)).frame(height: 20)
            ForEach(HUDMetric.allCases, id: \.self) { metric in
                channel(metric, samples: samples, current: recent, now: now)
            }
            HStack(spacing: 4) {
                Text(status(recent, track: track, faces: faces)).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 1)
                Text("3 s").monospacedDigit()
            }
            .font(.system(size: 11)).foregroundStyle(HUDStyle.secondary)
        }
        .padding(.horizontal, 15).padding(.vertical, 11)
        .help("Change from this track’s baseline. Each trace scales independently. Gaps mean no usable measurement.")
    }

    private func status(_ face: FaceSample?, track: Int?, faces: [FaceSample]) -> String {
        if s.liveEnded { return "Capture ended" }
        if !FaceDetector.supportsSurfaces || (!faces.isEmpty && faces.allSatisfy(isBox)) {
            return "Unavailable · face boxes only"
        }
        if track == nil, faces.count > 1 { return "Choose a track to see changes" }
        if s.analyzing && s.through < s.time { return "Scanning video…" }
        guard let face else { return s.selected == nil ? "Waiting for a face" : "Track out of view" }
        if isBox(face) { return "Unavailable · face box only" }
        if !face.quality.isFinite || face.quality < 0.5 { return "Low landmark quality" }
        if HUDMetric.ranked(face).isEmpty { return "Calibrating baseline…" }
        return "Change from baseline"
    }

    private func isBox(_ face: FaceSample) -> Bool {
        HUDSignal.boxOnly(face)
    }

    private struct Sample {
        let time: Double
        let face: FaceSample?
    }

    private func samples(for track: Int?, at now: Double) -> [Sample] {
        guard let track, let current = s.currentFrame else { return [] }
        // Preserve missing observations. Filtering them out bridges short
        // occlusions and can make an interrupted movement look continuous.
        return s.trace.compactMap { frame in
            guard (0...3).contains(now - frame.time), frame.sourceEpoch == current.sourceEpoch else { return nil }
            let face = frame.faces.first { $0.id == track }
            return Sample(time: frame.time, face: face)
        }
    }

    private func channel(_ metric: HUDMetric, samples: [Sample], current: FaceSample?, now: Double) -> some View {
        let color: Color = switch metric {
        case .brow: HUDStyle.aqua
        case .eye: HUDStyle.mint
        case .mouth: HUDStyle.gold
        }
        let value = current.flatMap(metric.value)
        let points = samples.map { ($0.time, $0.face.flatMap(metric.value)) }
        let peak = max(10, points.compactMap { $0.1.map(abs) }.max() ?? 0)
        return VStack(spacing: 2) {
            HStack {
                Text(metric.name).font(.system(size: 12, weight: .medium))
                Spacer()
                Text(value.map(HUDMetric.percent) ?? "—")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(value == nil ? HUDStyle.secondary : color)
            }
            Canvas { context, size in
                let w = max(0, size.width - 6), mid = size.height / 2
                context.hudLine(.init(x: 3, y: mid), .init(x: 3 + w, y: mid), .white.opacity(0.14))
                for i in 0...3 {
                    let x = 3 + CGFloat(i) * w / 3
                    context.hudLine(.init(x: x, y: 0), .init(x: x, y: size.height), .white.opacity(0.08))
                }
                var previous: (time: Double, point: CGPoint)?
                for (time, reading) in points {
                    guard let reading else { previous = nil; continue }
                    let point = CGPoint(x: 3 + w * (1 - (now - time) / 3),
                                        y: mid - (mid - 3) * (reading / peak))
                    if let previous, time > previous.time, time - previous.time <= 0.3 {
                        context.hudLine(previous.point, point, color, width: 1.5)
                    } else {
                        context.hudDot(point, 1, color)
                    }
                    previous = (time, point)
                }
                if let previous, value != nil { context.hudDot(previous.point, 2.5, color) }
            }.frame(height: 20)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(metric.name)
        .accessibilityValue(value.map(HUDMetric.percent) ?? "Unavailable")
    }
}
