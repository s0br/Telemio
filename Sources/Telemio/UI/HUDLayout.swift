import Foundation
import CoreGraphics

/// Geometry shared by the movie layer, reticles and hit testing, in display points.
enum HUDViewport {
    static func fit(aspect: CGFloat, in size: CGSize) -> CGRect {
        guard aspect.isFinite, aspect > 0, size.width > 0, size.height > 0 else { return .zero }
        let width = min(size.width, size.height * aspect), height = width / aspect
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    static func track(at point: CGPoint, in viewport: CGRect, faces: [FaceSample]) -> Int? {
        guard viewport.contains(point), !viewport.isEmpty else { return nil }
        let location = CGPoint(x: (point.x - viewport.minX) / viewport.width,
                               y: (point.y - viewport.minY) / viewport.height)
        func distance(_ face: FaceSample) -> CGFloat {
            hypot((face.box.midX - location.x) * viewport.width, (face.box.midY - location.y) * viewport.height)
        }
        return faces.filter { $0.box.contains(location) }.min {
            let a = distance($0), b = distance($1)
            return a == b ? $0.id < $1.id : a < b
        }?.id
    }
}

struct LiveHUDRegions {
    let goalOffset: CGFloat
    let showGoal: Bool
    let bottomInset: CGFloat
    let audio: CGRect?
    let stacked: Bool

    init(size: CGSize, goals: Bool, captions: Bool, streams: Int, faces: [FaceSample] = []) {
        showGoal = goals && size.width >= 640 && size.height >= 410
        goalOffset = captions || size.height > 580 ? 68 : 8
        bottomInset = showGoal ? 94 + goalOffset : (captions ? 68 : 0)
        stacked = streams == 2 && size.width < 346
        let width: CGFloat = streams == 2 && !stacked ? 326 : 166
        let height: CGFloat = stacked ? 110 : 58
        guard streams > 0, size.width >= width + 20, size.height >= height + bottomInset + 20 else {
            audio = nil
            return
        }
        let scale = CGAffineTransform(scaleX: size.width, y: size.height)
        let boxes = faces.map { $0.box.applying(scale).insetBy(dx: -5, dy: -5) }
        let xs: [CGFloat] = [10, size.width - width - 10, (size.width - width) / 2]
        let ys: [CGFloat] = [10, size.height - bottomInset - height - 10]
        let candidates = ys.flatMap { y in xs.map { CGRect(x: $0, y: y, width: width, height: height) } }
        audio = candidates.first { rect in !boxes.contains { $0.intersects(rect) } }
    }
}

/// This cache belongs to one canvas. Keep only visible track rectangles and mesh
/// index pairs. Never reuse measurements or landmark coordinates across frames.
final class HUDLayout {
    struct Item {
        let face: FaceSample
        let box: CGRect
        var panel: CGRect?
        var rows: [HUDSignal] = []
        var badge: CGRect?
        var review: CGRect?
    }
    private struct Anchor {
        let center: CGPoint
        let rect: CGRect
        let rows: Int
    }

    private var anchors: [Int: Anchor] = [:]
    private var meshes: [Int: HUDMesh] = [:]
    private var time = -Double.infinity
    private var epoch: UInt64?
    private var focus: Int?
    private var oldBounds = CGRect.zero
    private var detailed = false

    func layout(frame: AnalysisFrame, history: [AnalysisFrame], size: CGSize, selected: Int?,
                details: Bool, bottomInset: CGFloat = 0, protected: [CGRect] = [],
                reviewedCue: HUDReviewTag? = nil) -> [Item] {
        let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 6)
        var space = bounds
        space.size.height = max(0, bounds.height - max(0, bottomInset))
        let continuous = frame.sourceEpoch == epoch && (0...0.3).contains(frame.time - time)
        epoch = frame.sourceEpoch
        let previous = continuous && oldBounds == space && focus == selected && details == detailed ? anchors : [:]
        time = frame.time
        focus = selected
        detailed = details
        oldBounds = space
        anchors.removeAll(keepingCapacity: true)
        if !continuous || !details { meshes.removeAll() }
        guard !space.isEmpty else { return [] }

        let scale = CGAffineTransform(scaleX: size.width, y: size.height)
        var items = frame.faces.compactMap { face -> Item? in
            let box = face.box.applying(scale).intersection(bounds)
            guard !box.isEmpty, box.intersects(space) else { return nil }
            return Item(face: face, box: box)
        }.sorted {
            if ($0.face.id == selected) != ($1.face.id == selected) { return $0.face.id == selected }
            return $0.face.id < $1.face.id
        }
        let visible = Set(items.map { $0.face.id })
        meshes = meshes.filter { visible.contains($0.key) }
        var occupied = items.map(\.box) + protected
        let focused = selected.map(visible.contains) == true
        let dense = items.count > 5 || (items.count > 1 && space.width * space.height < CGFloat(items.count) * 75_000)
        for i in items.indices {
            let face = items[i].face, box = items[i].box
            let primary = selected == face.id
            let chart = details && box.width >= 34 && (primary || (!focused && !dense))
            let signals = chart ? Array(HUDSignal.channels(face, history: history, now: frame.time)
                .filter { $0.value(face) != nil }.prefix(primary ? 3 : 2)) : []
            let width = min(228, max(150, size.width * 0.13, min(size.width * 0.165, box.width * 1.35)))
            var options: [(CGSize, Int)] = []
            if !signals.isEmpty {
                options.append((CGSize(width: width, height: width * 0.268 * CGFloat(signals.count) + 9), signals.count))
                for n in (1...signals.count).reversed() {
                    options.append((CGSize(width: 138, height: 36 * CGFloat(n) + 8), n))
                }
            }
            // When a track is in focus, leave space for its graph. The other
            // reticles keep a short identifier so another person is one click away.
            if !focused || primary { options.append((CGSize(width: 138, height: 25), 0)) }
            options.append((CGSize(width: 48, height: 21), 0))
            let center = CGPoint(x: box.midX, y: box.midY)
            for (size, count) in options {
                let panel: CGRect?
                if let old = previous[face.id], old.rows == count,
                   abs(old.rect.width - size.width) < 6, abs(old.rect.height - size.height) < 6,
                   hypot(old.center.x - center.x, old.center.y - center.y) <= 6,
                   space.contains(old.rect),
                   !occupied.contains(where: { $0.intersects(old.rect.insetBy(dx: -4, dy: -4)) }) {
                    panel = old.rect
                    anchors[face.id] = old
                } else {
                    panel = HUDPlacement.panel(near: box, size: size, bounds: space, obstacles: occupied)
                }
                guard let panel else { continue }
                if anchors[face.id] == nil { anchors[face.id] = Anchor(center: center, rect: panel, rows: count) }
                occupied.append(panel)
                items[i].panel = panel
                items[i].rows = Array(signals.prefix(count))
                break
            }
            // A reviewed observation has its own backing and never replaces
            // signal quality. Reserve its space before laying out other tracks.
            if primary, reviewedCue?.applies(to: frame, selected: selected) == true {
                let tag = CGSize(width: 162, height: 24)
                let near = items[i].panel ?? box
                if let rect = HUDPlacement.badge(near: near, size: tag, bounds: space, obstacles: occupied)
                    ?? HUDPlacement.badge(near: box, size: tag, bounds: space, obstacles: occupied)
                    ?? HUDPlacement.panel(near: box, size: tag, bounds: space, obstacles: occupied) {
                    items[i].review = rect
                    occupied.append(rect)
                }
            }
        }
        // A secondary label may never displace a chart or claim another track's space.
        for i in items.indices where !items[i].rows.isEmpty {
            let size = CGSize(width: 174, height: 25)
            if let badge = HUDPlacement.badge(near: items[i].box, size: size, bounds: space, obstacles: occupied) {
                items[i].badge = badge
                occupied.append(badge)
            }
        }
        return items
    }

    func mesh(for track: Int, points: [CGPoint], width: CGFloat) -> HUDMesh {
        if let prior = meshes[track], prior.count == points.count, time - prior.builtAt < 0.5 {
            return prior
        }
        let mesh = HUDMesh(points: points, width: width, time: time)
        meshes[track] = mesh
        return mesh
    }
}

/// A local spatial grid limits neighbor searches. Reuse indices for nearby video
/// frames, then check lengths against the new observations when drawing.
struct HUDMesh {
    let builtAt: Double
    let count: Int
    let edges: [(Int, Int)]

    init(points: [CGPoint], width: CGFloat, time: Double) {
        count = points.count
        builtAt = time
        guard width >= 60, width.isFinite, (2...256).contains(count) else { edges = []; return }
        let cell = width * 0.18
        let keys = points.map { SIMD2<Int>(Int(floor($0.x / cell)), Int(floor($0.y / cell))) }
        let buckets = Dictionary(grouping: points.indices) { keys[$0] }
        var result: [(Int, Int)] = []
        for (i, p) in points.enumerated() {
            var near: [(index: Int, distance: CGFloat)] = []
            for x in -1...1 {
                for y in -1...1 {
                    guard let group = buckets[keys[i] &+ SIMD2(x, y)] else { continue }
                    for j in group where i != j {
                        let dx = p.x - points[j].x, dy = p.y - points[j].y
                        let d = dx * dx + dy * dy
                        guard d > 1, d <= cell * cell else { continue }
                        let k = near.firstIndex { $0.distance > d } ?? near.count
                        if k < 3 {
                            near.insert((j, d), at: k)
                            if near.count > 3 { near.removeLast() }
                        }
                    }
                }
            }
            for neighbor in near where neighbor.index > i { result.append((i, neighbor.index)) }
        }
        edges = result
    }
}

/// A short annotation on the inspected face, never a classification generated
/// from its landmarks. No quote, speaker name or topic leaves the inspector.
struct HUDReviewTag {
    let track: Int
    let label: ReactionLabel
    let evidence: ReactionEvidence
    let end: Double
    let epoch: UInt64?
    private let observedAt: Double

    init?(events: [ReactionEvent], lines: [TranscriptLine], track: Int, frame: AnalysisFrame, time: Double, live: Bool = false) {
        guard (0..<0.35).contains(time - frame.time),
              frame.faces.filter({ $0.id == track }).count == 1 else { return nil }
        let candidates = events.filter {
            $0.track == track && (0..<8).contains(time - $0.end) && (!live || $0.end <= frame.time)
        }
        let recent = ReactionTimeline.current(in: candidates, lines: lines, at: time)
        guard let item = recent.last(where: { $0.decision == .accepted }),
              let sample = item.sampleTime, sample.isFinite, sample <= frame.time,
              item.box?.isEmpty == false else { return nil }
        if let anchor = item.anchor {
            guard anchor.resolve(in: lines) != nil else { return nil }
        } else if item.evidence != .reviewer { return nil }
        self.track = track
        label = item.label
        evidence = item.evidence
        end = item.end
        epoch = frame.sourceEpoch
        observedAt = frame.time
    }

    func applies(to frame: AnalysisFrame, selected: Int?) -> Bool {
        selected == track && epoch == frame.sourceEpoch && frame.time >= observedAt && frame.time - end < 8
            && frame.faces.filter { $0.id == track }.count == 1
    }

    var spoken: String {
        let source: String = switch evidence {
        case .expressed: "stated in transcript"
        case .tentative: "tentative transcript wording"
        case .reviewer: "reviewer impression"
        }
        return "Reviewed reaction, \(label.title), \(source), at \(HUDTime.clock(end))"
    }
}
