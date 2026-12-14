import SwiftUI

/// Lightweight view shared by playback and the live window. Labels can
/// only refer to current tracks or explicitly confirmed turn associations.
struct ParticipantOverlay: View {
    @ObservedObject var s: Session
    let frame: AnalysisFrame?
    var bottomInset: CGFloat = 0

    var body: some View {
        let pin = s.focus.pin
        let selected = pin?.face(in:frame)?.id
        let review = selected == nil || !s.options.showReactions ? nil : s.reviewedHUDCue
        let style = s.options
        let linked = s.linkedHUDSpeakers(frame)
        return Canvas { ctx, size in
            guard let frame, style.frames || style.labels else { return }
            let bounds = CGRect(x:0,y:0,width:size.width,height:max(0,size.height-bottomInset))
            ctx.clip(to: Path(bounds))
            let scale = CGAffineTransform(scaleX:size.width,y:size.height)
            let faces = frame.faces.filter { !$0.box.isEmpty && $0.id > 0 }.sorted {
                ($0.id == selected ? 0 : 1, $0.id) < ($1.id == selected ? 0 : 1, $1.id)
            }
            let boxes = faces.map { $0.box.applying(scale).insetBy(dx:-4,dy:-4) }
            var occupied = boxes
            if let preview = pin?.zoomOnly(in:frame), preview.separateDetection == nil {
                let rect = preview.box.applying(scale)
                if style.frames {
                    ctx.stroke(Path(roundedRect:rect,cornerRadius:6),with:.color(HUDStyle.aqua),
                               style:StrokeStyle(lineWidth:2,dash:[6,4]))
                }
                occupied.append(rect)
                if style.labels {
                    let label = ctx.resolve(Text("Pinned zoom").font(.system(size:12,weight:.semibold)).foregroundColor(.black))
                    let width = label.measure(in:CGSize(width:200,height:24)).width + 16
                    if let badge = HUDPlacement.badge(near:rect,size:CGSize(width:width,height:22),
                        bounds:bounds.insetBy(dx:3,dy:3),obstacles:occupied) {
                        ctx.fill(Path(roundedRect:badge,cornerRadius:5),with:.color(HUDStyle.aqua))
                        ctx.draw(label,at:CGPoint(x:badge.midX,y:badge.midY))
                        occupied.append(badge)
                    }
                }
            }
            for (i,face) in faces.enumerated() {
                let box = boxes[i]
                let pinned = face.id == selected
                let accent = pinned ? HUDStyle.aqua : Color.white.opacity(0.90)
                if style.frames {
                    let rect = Path(roundedRect:box,cornerRadius:6)
                    ctx.stroke(rect,with:.color(.black.opacity(0.45)),lineWidth:pinned ? 4 : 2.8)
                    ctx.stroke(rect,with:.color(accent.opacity(pin == nil || pinned ? 0.95 : 0.62)),lineWidth:pinned ? 2.3 : 1.2)
                }
                guard style.labels else { continue }
                let name = linked[face.id] ?? "Person \(face.id)"
                var label = (pinned ? "Pinned  ·  " : "") + name
                if let review, pinned, review.applies(to:frame,selected:selected) {
                    let from = review.evidence == .reviewer ? "Note" : review.evidence == .tentative ? "Possible wording" : "Stated"
                    label = from + " · " + review.label.title.lowercased()
                }
                for title in [label, name, "#\(face.id)"] {
                    let resolved = ctx.resolve(Text(title).font(.system(size:12,weight:.semibold))
                        .foregroundColor(pinned ? .black : .white))
                    let extent = resolved.measure(in:CGSize(width:400,height:24))
                    guard let badge = HUDPlacement.badge(near:box,size:CGSize(width:ceil(extent.width)+16,height:22),
                        bounds:bounds.insetBy(dx:3,dy:3),obstacles:occupied) else { continue }
                    ctx.fill(Path(roundedRect:badge,cornerRadius:5),with:.color(pinned ? HUDStyle.aqua : Color.black.opacity(0.78)))
                    ctx.draw(resolved,at:CGPoint(x:badge.midX,y:badge.midY))
                    occupied.append(badge)
                    break
                }
            }
        }.allowsHitTesting(false)
    }
}

extension Session {
    func linkedHUDSpeakers(_ frame: AnalysisFrame?) -> [Int:String] {
        guard let frame, !seekPending, options.labels, !speakerLinks.isEmpty, mode == .recording else { return [:] }
        var names = [Int:Set<String>]()
        for link in speakerLinks where link.anchor.start <= frame.time && frame.time < link.anchor.end {
            guard let ref = speakerLinkFrames.exact(at:link.sampleTime)?.frame,
                  ref.sourceEpoch == frame.sourceEpoch,
                  let source = TrackPin(id:link.track,epoch:ref.sourceEpoch).face(in:ref),
                  FocusedAnalysis.overlap(source.box,link.box) >= 0.7,
                  TrackPin(id:link.track,epoch:ref.sourceEpoch).face(in:frame) != nil,
                  let line = link.anchor.resolve(in: lines), !line.speaker.isEmpty else { continue }
            names[link.track,default:[]].insert(String(line.speaker.prefix(24)))
        }
        return names.compactMapValues { $0.count == 1 ? $0.first : nil }
    }
}
