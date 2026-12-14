import SwiftUI

/// The floating window is anonymous and click-through. On the stage only
/// evidence labels intercept a click. Reticles and names belong to the video.
struct ParticipantOverlay: View {
    @ObservedObject var s: Session
    let frame: AnalysisFrame?
    var bottomInset: CGFloat = 0
    var floating = false

    var body: some View {
        let style = s.options
        if let frame, style.frames || style.labels {
            let pin = s.focus.pin
            let selected = pin?.face(in: frame)?.id
            let zoom = pin?.zoomOnly(in: frame)
            let cues = style.labels ? s.reactionFeed.visible(s, frame: frame) : [:]
            let turns = floating ? [:] : s.linkedTurns(frame)
            GeometryReader { geometry in
                let layout = ParticipantLayout(frame: frame, selected: selected,
                    zoom: zoom?.separateDetection == nil ? zoom?.box : nil, size: geometry.size,
                    bottomInset: bottomInset, style: style, floating: floating, cues: cues, turns: turns)
                ZStack(alignment: .topLeading) {
                    if style.frames {
                        Canvas { ctx, _ in
                            ctx.clip(to: Path(layout.bounds))
                            if let rect = layout.zoom {
                                ctx.stroke(Path(roundedRect: rect, cornerRadius: 6), with: .color(HUDStyle.aqua),
                                           style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                            }
                            for face in layout.faces {
                                Self.corners(ctx, box: face.box, pinned: face.id == selected, focused: pin != nil)
                            }
                        }.allowsHitTesting(false)
                    }
                    ForEach(layout.labels) { item in
                        Group {
                            if item.badge != nil && !floating {
                                Button {
                                    guard !s.seekPending, !s.liveEnded,
                                          TrackPin(id: item.id, epoch: frame.sourceEpoch).face(in: s.currentFrame) != nil
                                    else { return }
                                    s.inspectTrack(item.id)
                                } label: {
                                    ParticipantTag(item: item).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("participant.badge.\(item.id)")
                                .help("Show evidence for " + item.name)
                            } else {
                                ParticipantTag(item: item).allowsHitTesting(false)
                            }
                        }
                        .position(x: item.rect.midX, y: item.rect.midY)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            }
            .allowsHitTesting(!floating)
            .transaction { $0.disablesAnimations = true }
        }
    }

    private static func corners(_ ctx: GraphicsContext, box: CGRect, pinned: Bool, focused: Bool) {
        let length = min(16, min(box.width, box.height) * 0.13)
        var ticks = Path()
        for x in [box.minX, box.maxX] {
            for y in [box.minY, box.maxY] {
                ticks.move(to: CGPoint(x: x, y: y + (y == box.minY ? length : -length)))
                ticks.addLine(to: CGPoint(x: x, y: y))
                ticks.addLine(to: CGPoint(x: x + (x == box.minX ? length : -length), y: y))
            }
        }
        ctx.stroke(ticks, with: .color(.black.opacity(0.42)), lineWidth: pinned ? 4 : 2.6)
        let tint = HUDStyle.aqua.opacity(pinned ? 1 : focused ? 0.55 : 0.82)
        ctx.stroke(ticks, with: .color(tint), lineWidth: pinned ? 2.5 : 1.2)
    }
}

struct ParticipantLayout {
    struct Item: Identifiable {
        let id: Int
        let rect: CGRect
        let name: String
        let pinned: Bool
        let badge: ParticipantBadge?
        let stacked: Bool
    }

    let bounds: CGRect
    let faces: [(id: Int, box: CGRect)]
    let zoom: CGRect?
    private(set) var labels = [Item]()

    init(frame: AnalysisFrame, selected: Int?, zoom: CGRect?, size: CGSize, bottomInset: CGFloat,
         style: ReviewOptions, floating: Bool, cues: [Int: ParticipantCue], turns: [Int: ParticipantLinkIndex.Turn]) {
        let scale = CGAffineTransform(scaleX: size.width, y: size.height)
        let area = CGRect(x: 0, y: 0, width: size.width, height: max(0, size.height - bottomInset))
        bounds = area
        self.zoom = zoom?.applying(scale)
        faces = frame.faces.compactMap { face -> (id: Int, box: CGRect)? in
            guard face.id > 0, !face.box.isEmpty else { return nil }
            let box = face.box.applying(scale).insetBy(dx: -4, dy: -4)
            return box.intersects(area) ? (face.id, box) : nil
        }.sorted { ($0.id == selected ? 0 : 1, $0.id) < ($1.id == selected ? 0 : 1, $1.id) }
        guard style.labels, area.width > 6, area.height > 6 else { return }
        let space = area.insetBy(dx: 3, dy: 3)
        var occupied = faces.map(\.box)
        if let zoom = self.zoom { occupied.append(zoom) }

        func place(_ id: Int, near box: CGRect, name: String, pinned: Bool, badge: ParticipantBadge?) -> Item? {
            let nameWidth = ParticipantTag.width(name, font: ParticipantTag.nameFont) + (pinned ? 34 : 18)
            let semanticWidth = badge.map(ParticipantTag.width) ?? 0
            for stacked in [false, true] {
                if stacked && badge == nil { break }
                let width = stacked ? max(nameWidth, semanticWidth) : nameWidth + semanticWidth + (badge == nil ? 0 : 5)
                let size = CGSize(width: width, height: stacked ? 54 : badge == nil ? 24 : 26)
                guard let rect = HUDPlacement.badge(near: box, size: size, bounds: space, obstacles: occupied)
                        ?? HUDPlacement.panel(near: box, size: size, bounds: space, obstacles: occupied) else { continue }
                occupied.append(rect)
                return Item(id: id, rect: rect, name: name, pinned: pinned, badge: badge, stacked: stacked)
            }
            return nil
        }

        if let zoom = self.zoom, let label = place(0, near: zoom, name: "Pinned zoom", pinned: true, badge: nil) {
            labels.append(label)
        }
        var seen = Set<Int>()
        for (id, box) in faces where seen.insert(id).inserted {
            let label = ParticipantLabel(track: id, time: frame.time, cue: cues[id], turn: turns[id],
                                         showReactions: style.showReactions, floating: floating)
            let pinned = id == selected
            if let badge = label.badge, let item = place(id, near: box, name: label.name, pinned: pinned, badge: badge) {
                labels.append(item)
            } else if let item = place(id, near: box, name: label.name, pinned: pinned, badge: nil)
                        ?? place(id, near: box, name: "#\(id)", pinned: pinned, badge: nil) {
                labels.append(item)
            }
        }
    }
}

private struct ParticipantTag: View {
    let item: ParticipantLayout.Item
    static let nameFont = NSFont.systemFont(ofSize: 13, weight: .bold)
    static let titleFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let sourceFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    static func width(_ value: String, font: NSFont) -> CGFloat {
        ceil((value as NSString).size(withAttributes: [.font: font]).width)
    }

    static func width(_ badge: ParticipantBadge) -> CGFloat {
        let source = badge.source.isEmpty ? 0 : width(badge.source, font: sourceFont) + 5
        return width(badge.title, font: titleFont) + source + 39
    }

    var body: some View {
        let layout = item.stacked ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 5))
        layout {
            HStack(spacing: 4) {
                if item.pinned {
                    Image(systemName: "pin.fill").font(.system(size: 11)).frame(width: 12).accessibilityLabel("Pinned")
                }
                Text(verbatim: item.name).font(Font(Self.nameFont))
            }
            .foregroundStyle(item.pinned ? HUDStyle.aqua : Color.white)
            .padding(.horizontal, 8).frame(height: 24)
            .background(.black.opacity(0.76), in: Capsule())
            .overlay { if item.pinned { Capsule().strokeBorder(HUDStyle.aqua, lineWidth: 1) } }
            if let badge = item.badge {
                HStack(spacing: 5) {
                    Image(systemName: badge.icon).font(.system(size: 12, weight: .bold)).frame(width: 13)
                        .accessibilityHidden(!badge.reviewed).accessibilityLabel("Reviewed")
                    if !badge.source.isEmpty {
                        Text(verbatim: badge.source).font(Font(Self.sourceFont))
                    }
                    Text(verbatim: badge.title).font(Font(Self.titleFont)).foregroundStyle(.white)
                }
                .foregroundStyle(badge.tint)
                .padding(.horizontal, 9).frame(height: 26)
                .background(HUDStyle.panel.opacity(0.91), in: Capsule())
                .background { Capsule().fill(badge.tint.opacity(0.2)) }
                .overlay { Capsule().strokeBorder(badge.tint.opacity(0.92), lineWidth: 1) }
            }
        }
        .lineLimit(1).minimumScaleFactor(0.9)
        .frame(width: item.rect.width, height: item.rect.height)
        .accessibilityElement(children: .combine)
    }
}

private extension ParticipantBadge {
    var tint: Color {
        switch kind {
        case .question: Color(red: 0.56, green: 0.76, blue: 1)
        case .interest: HUDStyle.mint
        case .concern: Color(red: 1, green: 0.78, blue: 0.38)
        case .statement: HUDStyle.aqua
        case .note: HUDStyle.reviewed
        }
    }

    var icon: String {
        if reviewed { return "checkmark.circle.fill" }
        switch kind {
        case .question: return "questionmark"
        case .note: return "note.text"
        default: return "quote.opening"
        }
    }
}
