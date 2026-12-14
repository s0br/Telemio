import AVFoundation
import SwiftUI

/// A display transform only. Both the player and exported stills are upright,
/// and the analysis boxes use the same top-left unit coordinates as the HUD.
struct ParticipantCrop {
    let picture: CGRect
    let reticle: CGRect
    let magnification: CGFloat

    private static func visibleBox(_ rect: CGRect) -> CGRect? {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0 else { return nil }
        let bounded = rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return bounded.isEmpty ? nil : bounded
    }

    /// Stabilize only the camera framing. The reticle always follows the current
    /// measurement. Reconstructing from recorded samples makes seeks repeatable.
    private static func framing(_ box: CGRect, id: Int, trace: [AnalysisFrame]) -> CGRect {
        guard let now = trace.last else { return box }
        var result = box
        var weight: CGFloat = 1
        var previous = now.time
        for frame in trace.dropLast().suffix(6).reversed() {
            let age = now.time - frame.time
            guard frame.sourceEpoch == now.sourceEpoch,
                  frame.time < previous, age < 0.14,
                  let face = frame.faces.first(where: { $0.id == id }),
                  let prior = visibleBox(face.box),
                  abs(prior.midX - box.midX) <= box.width * 0.25,
                  abs(prior.midY - box.midY) <= box.height * 0.25,
                  abs(prior.width - box.width) <= box.width * 0.2,
                  abs(prior.height - box.height) <= box.height * 0.2 else { break }
            previous = frame.time
            let contribution = CGFloat(1 - age / 0.14)
            weight += contribution
            let k = contribution / weight
            result.origin.x += (prior.minX - result.minX) * k
            result.origin.y += (prior.minY - result.minY) * k
            result.size.width += (prior.width - result.width) * k
            result.size.height += (prior.height - result.height) * k
        }
        return result
    }

    init?(selected: Int?, trace: [AnalysisFrame], time: Double, seeking: Bool,
          aspect: CGFloat, viewport: CGSize, preview: ZoomRegion? = nil) {
        guard !seeking, let selected, let current = trace.last,
              current.time >= 0, (0..<0.35).contains(time - current.time),
              let rect = current.faces.first(where: { $0.id == selected })?.box ??
                (preview?.track == selected ? TrackPin(id:selected,epoch:current.sourceEpoch).zoomOnly(in:current)?.box : nil),
              let box = Self.visibleBox(rect),
              viewport.width.isFinite, viewport.height.isFinite else { return nil }
        let base = HUDViewport.fit(aspect: aspect, in: viewport)
        guard !base.isEmpty, base.width.isFinite, base.height.isFinite else { return nil }
        let target = Self.framing(box, id: selected, trace: trace)
        let factor = min(viewport.width * 0.76 / (target.width * base.width),
                         viewport.height * 0.68 / (target.height * base.height))
        let zoom = min(12, max(1, factor))
        let width = base.width * zoom, height = base.height * zoom
        // Prefer the center, except at image edges or if the current face would
        // leave the crop. Letterbox when the full image is smaller on one axis.
        func origin(_ center: CGFloat, _ lo: CGFloat, _ hi: CGFloat,
                    _ length: CGFloat, _ available: CGFloat) -> CGFloat {
            guard length > available else { return (available - length) / 2 }
            let lower = max(available - length, -lo * length)
            let upper = min(0, available - hi * length)
            return min(upper, max(lower, available / 2 - center * length))
        }
        let x = origin(target.midX, box.minX, box.maxX, width, viewport.width)
        let y = origin(target.midY, box.minY, box.maxY, height, viewport.height)
        picture = CGRect(x: x, y: y, width: width, height: height)
        reticle = CGRect(x: x + width * box.minX, y: y + height * box.minY,
                         width: width * box.width, height: height * box.height)
        magnification = zoom
    }
}

/// The second surface shares the stage's player, transport and source clock.
/// No image generator, extra player, frame cache or independent seek is needed.
struct ParticipantDetail: View {
    @ObservedObject var session: Session
    let face: FaceSample?
    @ObservedObject var focus: PinController

    init(session: Session, face: FaceSample?) {
        self.session = session
        self.face = face
        self.focus = session.focus
    }

    private struct SurfaceID: Hashable {
        let item: ObjectIdentifier
        let epoch: UInt64?
        let track: Int
    }

    var body: some View {
        GeometryReader { proxy in
            let viewport = CGSize(width: proxy.size.width, height: max(0, proxy.size.height - 29))
            let zoom = focus.pin?.zoomOnly(in:session.currentFrame)
            if session.mode == .recording, let track = session.selected,
               face?.id == track || zoom?.track == track,
               let crop = ParticipantCrop(selected:track, trace:session.trace, time:session.time,
                                          seeking:session.seekPending, aspect:session.aspect, viewport:viewport, preview:zoom),
               session.exportImage != nil || session.player.currentItem != nil {
                let good = face?.hasLandmarks == true && (0.5...1).contains(face?.quality ?? 0)
                let color = good ? HUDStyle.aqua : HUDStyle.gold
                VStack(spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        if !session.playing, !session.diagnostics, let exact = focus.lastView,
                           exact.time == session.currentFrame?.time {
                            Image(decorative: exact.crop, scale:1).resizable().scaledToFit()
                                .frame(width:viewport.width,height:viewport.height)
                        } else {
                        Group {
                            if let image = session.exportImage {
                                Image(decorative: image, scale: 1).resizable()
                            } else if let item = session.player.currentItem {
                                MovieSurface(player: session.player)
                                    .id(SurfaceID(item: ObjectIdentifier(item),
                                                  epoch: session.currentFrame?.sourceEpoch, track: track))
                            }
                        }
                        .frame(width: crop.picture.width, height: crop.picture.height)
                        .position(x: crop.picture.midX, y: crop.picture.midY)
                        if session.diagnostics && zoom == nil { brackets(crop.reticle, color: color) }
                        }
                    }
                    .frame(width: viewport.width, height: viewport.height)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .allowsHitTesting(false)
                    HStack(spacing: 5) {
                        if zoom != nil {
                            Text(zoom?.separateDetection == nil ? "Zoom only · readings unavailable" : "Zoom only · separate track").foregroundStyle(HUDStyle.gold)
                            Spacer(minLength:4)
                            Text(HUDTime.precise(session.currentFrame?.time ?? session.time))
                        } else if session.diagnostics, let face {
                        Image(systemName: "viewfinder").foregroundStyle(HUDStyle.aqua)
                        Text("Auto zoom")
                        Text(String(format: "%.1f×", crop.magnification)).monospacedDigit()
                        Spacer(minLength: 2)
                        Text(!face.hasLandmarks ? "Box only" : good ? "Landmarks" : "Low signal")
                            .foregroundStyle(color)
                        } else {
                            let exact = focus.reading?.current.time == session.currentFrame?.time
                            let limited = !good && !(exact && focus.reading?.current.signal == true)
                            let evidence = exact && session.options.timeline == .observations ? focus.reading?.explanation : nil
                            Text(limited ? "Limited detail" : (evidence ?? "Selected participant"))
                                .foregroundStyle(limited ? HUDStyle.gold : HUDStyle.aqua)
                            Spacer(minLength:4)
                            Text(HUDTime.precise(session.currentFrame?.time ?? session.time))
                        }
                    }
                    .font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(height: 25)
                }
                .accessibilityElement(children: .combine)
            } else {
                VStack(spacing:0) {
                    if let last = focus.lastView, last.time <= session.time {
                        Image(decorative:last.crop,scale:1).resizable().scaledToFit()
                            .frame(width:viewport.width,height:viewport.height)
                            .background(Color.black).clipShape(RoundedRectangle(cornerRadius:6))
                        Text("Held at " + HUDTime.precise(last.time) + String(format:"  ·  %.1f s earlier",session.time-last.time))
                            .foregroundStyle(HUDStyle.gold).frame(height:25)
                    } else if let seen = focus.lastVisible, seen <= session.time {
                        Text("Last seen " + HUDTime.precise(seen) + String(format:"  ·  %.1f s earlier",session.time-seen))
                    } else {
                        Text(session.seekPending ? "Seeking…" : session.analyzing && session.time > session.through
                            ? "Waiting for this frame" : "Pinned · waiting for a clear view")
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(HUDStyle.secondary)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(.black.opacity(0.35),in:RoundedRectangle(cornerRadius:6))
                    .accessibilityElement(children:.combine)
            }
        }
        .frame(height: session.diagnostics ? 144 : 190)
        .transaction { $0.disablesAnimations = true }
        .help("Zoom is relative to fitting the full recording here. It changes only the view, leaving the original measurements untouched.")
        .accessibilityIdentifier("participant.detail")
    }

    private func brackets(_ rect: CGRect, color: Color) -> some View {
        Canvas { context, _ in
            let length = min(9, min(rect.width, rect.height) * 0.22)
            for x in [rect.minX, rect.maxX] {
                for y in [rect.minY, rect.maxY] {
                    let p = CGPoint(x: x, y: y)
                    let a = CGPoint(x: x + (x == rect.minX ? length : -length), y: y)
                    let b = CGPoint(x: x, y: y + (y == rect.minY ? length : -length))
                    context.hudLine(a, p, .black.opacity(0.4), width: 3)
                    context.hudLine(p, b, .black.opacity(0.4), width: 3)
                    context.hudLine(a, p, color, width: 1.4)
                    context.hudLine(p, b, color, width: 1.4)
                }
            }
        }
    }
}
