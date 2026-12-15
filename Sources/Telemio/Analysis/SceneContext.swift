import AVFoundation
import CoreVideo
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Sample only a small ring around each face in upright image coordinates.
/// Fixed background points are compared between successive pose observations.
/// Keep no frames, face crops or identifiers across source changes.
final class SceneContext {
    enum Cue: String, Codable, Sendable {
        case partial = "Shoulders obscured"
        case framing = "At frame edge"
        case illumination = "Lighting change"
        case background = "Background changed"
        case camera = "Possible camera motion"
        case tile = "Tile discontinuity"
        case weak = "Weak tracking"

        var interrupts: Bool { self == .camera || self == .tile || self == .weak }
    }

    struct Coverage: Codable, Sendable {
        var opportunities = 0
        var visibleShoulders = 0
        var usableArms = 0
        var exclusions = 0
        var unmatched = 0
        var cueCounts = [String: Int]()

        mutating func count(_ frame: AnalysisFrame) {
            // Frame-level coverage (including valid 200 ms holds) is distinct
            // from the existing count of newly measured skeletons.
            opportunities += frame.faces.count
            var matched = 0
            for pose in frame.poses {
                for cue in pose.context ?? [] { cueCounts[cue.rawValue, default: 0] += 1 }
                if pose.track == nil { unmatched += 1 }
                guard pose.matchedFace(in: frame) != nil, pose.isStable,
                      let angle = pose.shoulderTilt, abs(angle) < 35 else { continue }
                matched += 1
                if pose.joints[.leftWrist] != nil || pose.joints[.rightWrist] != nil { usableArms += 1 }
            }
            visibleShoulders += matched
            exclusions += max(0, frame.faces.count - matched)
        }
    }

    private struct Sample {
        let face: CGRect
        let center: CGPoint?
        let mask: [Int: Int]
        let time: Double
    }
    private var previous: [Int: Sample] = [:]
    func reset() { previous.removeAll(keepingCapacity: true) }

    /// Colour-independent luma change shared across the ring is an illumination
    /// change. Large spatially mixed changes remain an advisory background cue.
    static func backgroundChange(_ a: [Int: Int], _ b: [Int: Int]) -> Cue? {
        let delta = a.compactMap { key, value in b[key].map { $0 - value } }
        guard delta.count >= 12 else { return nil }
        let median = delta.sorted()[delta.count / 2]
        if abs(median) >= 24, delta.filter({ abs($0 - median) <= 16 }).count * 4 >= delta.count * 3 {
            return .illumination
        }
        return delta.filter { abs($0) >= 31 }.count * 10 >= delta.count * 3 ? .background : nil
    }

    private static func encoded(_ x: Double, _ y: Double, _ orientation: CGImagePropertyOrientation) -> (Double, Double) {
        switch orientation {
        case .up: (x, y)
        case .upMirrored: (1-x, y)
        case .down: (1-x, 1-y)
        case .downMirrored: (x, 1-y)
        case .leftMirrored: (y, x)
        case .right: (y, 1-x)
        case .rightMirrored: (1-y, 1-x)
        case .left: (1-y, x)
        @unknown default: (x, y)
        }
    }

    /// Statelessly extract the 40x24 luma halo ring for each matched pose so a
    /// parallel worker can sample `buffer` immediately and release it before ordered
    /// temporal evaluation in `assess(at:faces:poses:masks:)`.
    static func sampleLumaMasks(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                                faces: [FaceSample], poses: [PostureSample]) -> [Int: [Int: Int]]? {
        PixelBufferSampler.withLocked(buffer) { sampler in
            let width = sampler.width, height = sampler.height
            var masks: [Int: [Int: Int]] = [:]
            for pose in poses {
                guard let track = pose.track, let face = faces.first(where: { $0.id == track }),
                      face.box.midX.isFinite, face.box.midY.isFinite, face.box.width > 0, face.box.height > 0 else { continue }
                let box = face.box
                var mask = [Int: Int]()
                let halo = box.insetBy(dx: -box.width * 0.54, dy: -box.height * 0.38)
                let centerExclusion = box.insetBy(dx: -box.width * 0.07, dy: -box.height * 0.06)
                for row in 0..<24 {
                    let y = (Double(row) + 0.5) / 24
                    guard y >= halo.minY, y <= box.maxY else { continue }
                    for col in 0..<40 {
                        let x = (Double(col) + 0.5) / 40
                        let point = CGPoint(x: x, y: y)
                        guard halo.contains(point), !centerExclusion.contains(point) else { continue }
                        let d = hypot(x - box.midX, y - box.midY)
                        guard !faces.contains(where: { $0.id != track &&
                            ($0.box.contains(point) || hypot(x - $0.box.midX, y - $0.box.midY) < d * 1.1) }) else { continue }
                        let (u, v) = Self.encoded(x, y, orientation)
                        let ix = min(width - 1, Int(u * Double(width))), iy = min(height - 1, Int(v * Double(height)))
                        mask[row * 40 + col] = sampler.luma(x: max(0, ix), y: max(0, iy))
                    }
                }
                masks[track] = mask
            }
            return masks
        }
    }

    func inspect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                 at time: Double, faces: [FaceSample], poses: [PostureSample]) -> [PostureSample] {
        guard let result = PixelBufferSampler.withLocked(buffer, { sampler in
            let width = sampler.width, height = sampler.height
            return assess(at: time, faces: faces, poses: poses) { x, y in
                let (u, v) = Self.encoded(x, y, orientation)
                let ix = min(width - 1, Int(u * Double(width))), iy = min(height - 1, Int(v * Double(height)))
                return sampler.luma(x: max(0, ix), y: max(0, iy))
            }
        }) else {
            return assess(at: time, faces: faces, poses: poses)
        }
        return result
    }

    func assess(at time: Double, faces: [FaceSample], poses: [PostureSample],
                masks: [Int: [Int: Int]]?) -> [PostureSample] {
        guard time.isFinite, time >= 0 else { reset(); return [] }
        var next: [Int: Sample] = [:]
        var result = poses
        for i in result.indices {
            let pose = result[i]
            guard let track = pose.track, let face = faces.first(where: { $0.id == track }),
                  face.box.midX.isFinite, face.box.midY.isFinite, face.box.width > 0, face.box.height > 0 else { continue }
            let box = face.box
            let prior = previous[track].flatMap { old in time > old.time && time - old.time <= 0.65 ? old : nil }
            var cues = [Cue]()
            if !(0.5...1).contains(face.quality) { cues.append(.weak) }
            if box.minX < 0.01 || box.minY < 0.01 || box.maxX > 0.99 || box.maxY > 0.99 { cues.append(.framing) }
            var center: CGPoint?
            if let left = pose.joints[.leftShoulder], let right = pose.joints[.rightShoulder], pose.shoulderTilt != nil {
                center = CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
            } else { cues.append(.partial) }
            let mask = masks?[track] ?? [:]
            if let prior {
                let old = prior.face
                let dx = (box.midX - old.midX) / old.width
                let dy = (box.midY - old.midY) / old.height
                let change = Self.backgroundChange(prior.mask, mask)
                if let change { cues.append(change) }
                if abs(dx) > 0.55 || abs(dy) > 0.55 || !(0.62...1.6).contains(box.width / old.width) {
                    cues.append(.tile)
                } else if let center, let previousCenter = prior.center {
                    let sx = (center.x - previousCenter.x) / old.width
                    let sy = (center.y - previousCenter.y) / old.height
                    if change == .background, hypot(dx, dy) >= 0.065,
                       hypot(sx - dx, sy - dy) < 0.55 * hypot(dx, dy) { cues.append(.camera) }
                }
            }
            result[i].context = cues.isEmpty ? nil : cues
            next[track] = Sample(face: box, center: center, mask: mask, time: time)
        }
        previous = next
        return result
    }

    func assess(at time: Double, faces: [FaceSample], poses: [PostureSample],
                luma: (Double, Double) -> Int? = { _,_ in nil }) -> [PostureSample] {
        guard time.isFinite, time >= 0 else { reset(); return [] }
        var next: [Int: Sample] = [:]
        var result = poses
        for i in result.indices {
            let pose = result[i]
            guard let track = pose.track, let face = faces.first(where: { $0.id == track }),
                  face.box.midX.isFinite, face.box.midY.isFinite, face.box.width > 0, face.box.height > 0 else { continue }
            let box = face.box
            let prior = previous[track].flatMap { old in time > old.time && time - old.time <= 0.65 ? old : nil }
            var cues = [Cue]()
            if !(0.5...1).contains(face.quality) { cues.append(.weak) }
            if box.minX < 0.01 || box.minY < 0.01 || box.maxX > 0.99 || box.maxY > 0.99 { cues.append(.framing) }
            var center: CGPoint?
            if let left = pose.joints[.leftShoulder], let right = pose.joints[.rightShoulder], pose.shoulderTilt != nil {
                center = CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
            } else { cues.append(.partial) }
            // Fixed sparse 40x24 image lattice. Comparing the same screen points
            // avoids converting face-box jitter into changes in background.
            var mask = [Int:Int]()
            let halo = box.insetBy(dx: -box.width * 0.54, dy: -box.height * 0.38)
            let centerExclusion = box.insetBy(dx: -box.width * 0.07, dy: -box.height * 0.06)
            for row in 0..<24 {
                let y = (Double(row) + 0.5) / 24
                guard y >= halo.minY, y <= box.maxY else { continue }
                for col in 0..<40 {
                    let x = (Double(col) + 0.5) / 40
                    let point = CGPoint(x: x,y: y)
                    guard halo.contains(point), !centerExclusion.contains(point) else { continue }
                    // Exclude the adjacent tile, even if its face is smaller.
                    let d = hypot(x-box.midX,y-box.midY)
                    guard !faces.contains(where: { $0.id != track &&
                        ($0.box.contains(point) || hypot(x-$0.box.midX,y-$0.box.midY) < d * 1.1) }) else { continue }
                    if let sample = luma(x,y) { mask[row * 40 + col] = sample }
                }
            }
            if let prior {
                let old = prior.face
                let dx = (box.midX - old.midX) / old.width
                let dy = (box.midY - old.midY) / old.height
                let change = Self.backgroundChange(prior.mask, mask)
                if let change { cues.append(change) }
                if abs(dx) > 0.55 || abs(dy) > 0.55 || !(0.62...1.6).contains(box.width / old.width) {
                    cues.append(.tile)
                } else if let center, let previousCenter = prior.center {
                    let sx = (center.x - previousCenter.x) / old.width
                    let sy = (center.y - previousCenter.y) / old.height
                    // Coherent screen translation alone is ambiguous. Require
                    // a background shift too before calling it camera motion.
                    if change == .background, hypot(dx,dy) >= 0.065,
                       hypot(sx-dx,sy-dy) < 0.55 * hypot(dx,dy) { cues.append(.camera) }
                }
            }
            result[i].context = cues.isEmpty ? nil : cues
            next[track] = Sample(face: box, center: center, mask: mask, time: time)
        }
        previous = next
        return result
    }
}

/// Use the same manual reference format as --validate. An unassigned label
/// stays unassigned. Importing it while inspecting a track never reassigns it.
enum BodyReviewLabels {
    static func label(_ kind: String, track: Int?) -> String {
        "Reviewed · " + kind + (track.map { " · Track \($0)" } ?? "")
    }

    static func imported(_ data: Data, duration: Double) throws -> [MomentMark] {
        guard data.count <= 4 * 1024 * 1024, duration.isFinite, duration > 0 else { throw ResearchValidation.Failure.local }
        let reference = try JSONDecoder().decode(ResearchValidation.Reference.self, from: data)
        try reference.validate(duration: duration)
        let windows = reference.shoulderWindows ?? []
        guard reference.events.count + windows.count <= 5000 else { throw ResearchValidation.Failure.invalid }
        var output = reference.events.compactMap { item -> MomentMark? in
            guard item.category == .yawn else { return nil }
            return MomentMark(time: item.start, label: label("Yawn", track: item.track))
        }
        output += windows.map { item in
            let text = String(format: "%.2f shoulder cycles over %.2f s", item.cycles, item.end - item.start)
            return MomentMark(time: item.start, label: label(text, track: item.track))
        }
        guard !output.isEmpty else { throw ResearchValidation.Failure.empty }
        return output.sorted { $0.time < $1.time }
    }

    static func append(_ additions: [MomentMark], to marks: inout [MomentMark]) -> Int {
        var seen = Set(marks.map { "\($0.time.bitPattern)|\($0.label)" })
        let fresh = additions.filter { seen.insert("\($0.time.bitPattern)|\($0.label)").inserted }
        marks.append(contentsOf: fresh)
        return fresh.count
    }

    /// A sustained opening has no reliable closure until a separate return
    /// movement has been observed. Its displayed interval is a lower bound.
    static func observation(_ event: MotionEvent) -> String? {
        let label: String
        switch event.category {
        case .headNod: label = "Nod cue"
        case .headShake: label = "Shake cue"
        case .mouthOpeningCycle: label = "Opening cycle"
        case .sustainedOpening: label = "Mouth held open"
        default: return nil
        }
        let duration = (event.recovery ?? event.confirmation) - event.start
        guard duration.isFinite, duration >= 0 else { return nil }
        return label + " · " + (event.recovery == nil ? "≥" : "") + String(format: "%.2f s", duration)
    }
}

@MainActor
struct BodyReviewPanel: View {
    @ObservedObject var s: Session
    let track: Int
    @State private var expanded = false

    private var visible: Bool { s.currentFrame?.faces.contains { $0.id == track } == true }

    var body: some View {
        DisclosureGroup("Body & scene", isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 7) {
                    Text(quality).foregroundStyle(HUDStyle.secondary)
                    if let recent = recentMeasurement, let detail = BodyReviewLabels.observation(recent) {
                        Button {
                            s.pause()
                            s.seek(max(0, recent.start - 1))
                        } label: {
                            Label(detail, systemImage: "backward.end")
                        }.disabled(s.mode != .recording)
                        .help("Replay the last measured movement with a one-second lead-in.")
                    }
                    HStack {
                        Button("Mark yawn") {
                            let mark = MomentMark(time: s.time, label: BodyReviewLabels.label("Yawn", track: track))
                            if BodyReviewLabels.append([mark], to: &s.marks) > 0 {
                                s.message = "Reviewer bookmark added. Save the review to keep it."
                            }
                        }.disabled(!visible || s.seekPending || s.liveEnded)
                        .help("Add your own yawn observation at this time. An open mouth alone never adds this label.")
                        if s.mode == .recording {
                            Button("Import labels…") { loadReferences() }
                                .help("Add reviewed yawns and independently counted shoulder windows from local validation JSON.")
                        }
                    }.controlSize(.small)
                    Text("Reviewer labels are bookmarks. Edit or remove them in Moments.")
                        .foregroundStyle(HUDStyle.secondary)
                }.padding(.top, 5)
            }
        }.font(.caption)
    }

    private var quality: String {
        guard s.postureEnabled else { return "Enable upper body signals to inspect posture and scene quality." }
        guard visible, let pose = s.currentFrame?.poses.first(where: { $0.track == track }) else {
            return "No matched posture at this time."
        }
        if let cues = pose.context, !cues.isEmpty {
            return cues.map(\.rawValue).joined(separator: " · ")
        }
        return pose.shoulderTilt == nil ? "Shoulders partially visible" : "Shoulders visible"
    }

    private var recentMeasurement: MotionEvent? {
        guard let frame = s.currentFrame, visible else { return nil }
        return s.filtered.last { event in
            event.track == track && event.sourceEpoch == (frame.sourceEpoch ?? 0)
                && event.isConfirmed(through: s.time) && s.time - event.confirmation <= 12
                && BodyReviewLabels.observation(event) != nil
        }
    }

    private func loadReferences() {
        s.pause()
        let item = s.player.currentItem
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "Import reviewer yawns and shoulder counts as bookmarks for the entire recording. Choose the matching validation JSON."
        panel.prompt = "Import bookmarks"
        guard panel.runModal() == .OK, let url = panel.url, url.isFileURL, s.mode == .recording,
              let item, item === s.player.currentItem else { return }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: 4 * 1024 * 1024 + 1) ?? Data()
            let labels = try BodyReviewLabels.imported(bytes, duration: s.duration)
            let count = BodyReviewLabels.append(labels, to: &s.marks)
            s.message = "Added \(count) reviewer bookmarks. Save the review to keep them."
        } catch {
            s.message = "Choose valid yawn or shoulder references for this recording. " + error.localizedDescription
        }
    }
}
