import SwiftUI

/// The HUD's reduced picture is authoritative. Newer analysis can invalidate
/// it, but must never reposition its reticle or supply its signal quality.
struct LiveCropSnapshot {
    let preview: LivePreview
    let face: FaceSample
    let crop: ParticipantCrop

    init?(preview: LivePreview?, selected: Int?, trace: [AnalysisFrame], time: Double,
          aspect: CGFloat, viewport: CGSize) {
        guard let preview, let selected, let latest = trace.last,
              preview.aspect == aspect, aspect.isFinite, aspect > 0,
              preview.frame.sourceEpoch == latest.sourceEpoch,
              latest.time >= preview.frame.time, latest.time <= time,
              let face = preview.frame.faces.first(where: { $0.id == selected }) else { return nil }
        // A tile disappearing and then re-entering must wait for fresh pixels.
        // Coalescing can leave the paired preview frame absent from the trace.
        var older = trace[...]
        while let frame = older.last, frame.time >= preview.frame.time {
            guard frame.sourceEpoch == preview.frame.sourceEpoch,
                  frame.faces.contains(where: { $0.id == selected }) else { return nil }
            older = older.dropLast()
        }
        let samples = Array(older.suffix(6)) + [preview.frame]
        guard let crop = ParticipantCrop(selected: selected, trace: samples, time: time,
                                          seeking: false, aspect: aspect, viewport: viewport) else { return nil }
        self.preview = preview
        self.face = face
        self.crop = crop
    }
}

/// No player, second stream, frame cache, or separate analysis clock.
struct LiveParticipantCrop: View {
    @ObservedObject var session: Session
    let track: Int

    var body: some View {
        GeometryReader { proxy in
            let viewport = CGSize(width: proxy.size.width, height: max(0, proxy.size.height - 25))
            if session.mode == .live, !session.liveEnded, session.selected == track,
               let snapshot = LiveCropSnapshot(preview: session.livePreview, selected: track,
                                               trace: session.trace, time: session.time,
                                               aspect: session.aspect, viewport: viewport) {
                let crop = snapshot.crop
                let good = snapshot.face.hasLandmarks && (0.5...1).contains(snapshot.face.quality)
                let color = good ? HUDStyle.aqua : HUDStyle.gold
                VStack(spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        Image(decorative: snapshot.preview.image, scale: 1).resizable()
                            .frame(width: crop.picture.width, height: crop.picture.height)
                            .position(x: crop.picture.midX, y: crop.picture.midY)
                        if session.diagnostics { Canvas { context, _ in
                            let r = crop.reticle
                            let arm = min(9, min(r.width, r.height) * 0.22)
                            for x in [r.minX, r.maxX] {
                                for y in [r.minY, r.maxY] {
                                    let p = CGPoint(x: x, y: y)
                                    let a = CGPoint(x: x + (x == r.minX ? arm : -arm), y: y)
                                    let b = CGPoint(x: x, y: y + (y == r.minY ? arm : -arm))
                                    context.hudLine(a, p, .black.opacity(0.5), width: 3)
                                    context.hudLine(p, b, .black.opacity(0.5), width: 3)
                                    context.hudLine(a, p, color, width: 1.4)
                                    context.hudLine(p, b, color, width: 1.4)
                                }
                            }
                        }
                    } }
                    .frame(width: viewport.width, height: viewport.height)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .allowsHitTesting(false)
                    HStack(spacing: 5) {
                        Image(systemName: "viewfinder").foregroundStyle(HUDStyle.aqua)
                        if session.diagnostics { Text(String(format: "%.1f×", crop.magnification)) }
                        Text(HUDTime.precise(snapshot.preview.frame.time)).foregroundStyle(HUDStyle.secondary)
                        Spacer(minLength: 2)
                        Text(session.diagnostics ? (!snapshot.face.hasLandmarks ? "Box only" : good ? "Landmarks" : "Low signal") : (good ? "Live" : "Limited detail"))
                            .foregroundStyle(color)
                    }
                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.8).frame(height: 25)
                }
                .accessibilityElement(children: .combine)
            } else {
                Label("View unavailable · still pinned", systemImage: "viewfinder")
                    .font(.caption).foregroundStyle(HUDStyle.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(height: 144)
        .transaction { $0.disablesAnimations = true }
        .help("Digital zoom of the live preview. The reticle and quality label use the same captured frame. Zoom cannot recover missing detail.")
        .accessibilityIdentifier("participant.liveDetail")
    }
}
