import Foundation

/// A navigation index. An audio interval belongs to the recording mix, never a face.
/// These records are derived in memory and never add annotations to saved reviews.
struct ReplayMoment: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable { case tilt, pause, movement, posture, wording, note, coaching }
    let id: String
    let kind: Kind
    let start, end: Double
    let title: String
    var detail: String
    var track: Int? = nil
    var epoch: UInt64? = nil
    var source: String?
    var suggestion: String?
    var context: [String] = []
    var traceDetail: String?
    var motion: MotionEvent.Category?

    /// Hide a duplicated coaching card in the side rail only. Preserve the
    /// underlying replay target and every non-coaching mark at that time.
    func duplicatesPrompt(_ line: TranscriptLine) -> Bool {
        kind == .coaching && abs(start - line.start) < 0.001 && detail.contains("“" + line.text + "”")
    }

    func replayRange(in duration: Double) -> Range<Double>? {
        guard duration.isFinite, start.isFinite, end.isFinite, start >= 0,
              end >= start, start < duration, end <= duration + 0.001 else { return nil }
        let lo = max(0, start - 2.5), hi = min(duration, end + 2.5)
        return hi - lo >= IntervalPlayback.minimum ? lo..<hi : nil
    }

    static func movement(_ m: MotionEvent, through time: Double) -> Self? {
        guard m.isConfirmed(through: time), m.end <= time, m.modality != .unknown else { return nil }
        let source: String
        switch m.category {
        case .headTurn: source = "Head direction moved at least 14° from this track’s baseline for 0.4 s or more."
        case .smileShape: source = "Both lip corners rose and the mouth widened from this track’s baseline for at least 0.32 s."
        case .lean: source = "Face size changed relative to shoulder width."
        case .shoulderSlope: source = "The line between the shoulders changed angle."
        case .handNearFace, .wristMovement: source = "Wrist position changed relative to the upper body."
        case .pupilShift: source = "The pupil moved within the visible eye."
        case .headNod, .headShake: source = "Head angle changed and returned."
        case .brow, .browAsymmetry: source = "Brow position changed relative to the eyes."
        case .eye, .blink, .eyeAsymmetry: source = "Eyelid separation changed across frames."
        case .mouth, .sustainedOpening, .mouthOpeningCycle, .lipWidth, .lipThinning:
            source = "Lip positions changed across frames."
        case .unknown: return nil
        }
        return Self(id: "m-\(m.sourceEpoch)-\(m.track)-\(m.category.rawValue)-\(m.start)",
                    kind: m.modality == .posture ? .posture : .movement, start: m.start, end: m.end,
                    title: String(m.label.components(separatedBy: " · ").first ?? m.label),
                    detail: source, track: m.track, epoch: m.sourceEpoch, motion:m.category)
    }

    static func reaction(_ item: ReactionEvent, lines: [TranscriptLine]) -> Self? {
        guard item.valid, item.decision != .dismissed else { return nil }
        let note = item.evidence == .reviewer
        let quote = item.anchor?.resolve(in: lines)?.text
        guard item.anchor == nil || quote != nil, quote != nil || note else { return nil }
        let title = note ? "Reviewer · " + item.label.title.lowercased() :
            (item.evidence == .tentative ? "Possible wording · " : "Expressed · ") + item.label.title.lowercased()
        var cue = Self(id: "r-" + item.id, kind: note ? .note : .wording, start: item.start, end: item.end,
                    title: item.resolved ? "Resolved · " + item.label.title.lowercased() : title,
                    detail: quote.map { "“" + $0 + "”" } ?? (item.topic.isEmpty ? "Added during review." : item.topic))
        if !item.resolved { cue.suggestion = ConversationCoach.prompt(item.label) }
        return cue
    }
}

/// The same 100 ms mix windows used by Voice Lab. Both boundaries must be
/// audible and continuous. Missing samples and invalid audio break the run.
struct QuietRun: Sendable {
    private var last: VoicePoint?
    private var start: Double?
    mutating func consume(_ p: VoicePoint) -> ReplayMoment? {
        defer { last = p }
        guard let prior = last, p.follows(prior), case .file(let index) = p.source,
              let quiet = p.quiet(below: -45) else { start = nil; return nil }
        if quiet {
            if prior.quiet(below: -45) == false { start = prior.refinedQuietStart }
            return nil
        }
        defer { start = nil }
        guard let a = start else { return nil }
        let b = p.refinedQuietEnd
        guard b - a >= 1.2 else { return nil }
        return ReplayMoment(id: "p-\(index)-\(a)", kind: .pause, start: a, end: b,
                            title: String(format: "%.1f seconds of quiet", b-a),
                            detail: "The recording goes quiet between two audible passages. This covers the whole mix.")
    }
}

/// Coarse image-plane tilt, separate from Vision mesh landmarks and all gaze
/// and expression metrics. Require separated eye centers from usable Vision
/// contours or agreement between reflected and original software detections.
struct TiltWindow {
    struct EyeLine {
        let angle: Double
        init?(left: [CGPoint], right: [CGPoint], faceWidth: CGFloat) {
            func center(_ points: [CGPoint]) -> CGPoint? {
                guard points.count >= 4 else { return nil }
                return CGPoint(x:points.map(\.x).reduce(0,+)/CGFloat(points.count),
                               y:points.map(\.y).reduce(0,+)/CGFloat(points.count))
            }
            guard let a = center(left), let b = center(right), let raw = Self.measure(a,b,faceWidth:faceWidth)
            else { return nil }
            angle = -raw
        }
        static func measure(_ a: CGPoint, _ b: CGPoint, faceWidth: CGFloat) -> Double? {
            let dx = b.x-a.x
            guard faceWidth.isFinite, faceWidth > 0, abs(dx) >= 24,
                  (0.26...0.6).contains(abs(dx)/faceWidth) else { return nil }
            let angle = atan((b.y-a.y)/dx) * 180 / Double.pi
            return abs(angle) <= 30 ? angle : nil
        }
        init?(_ direct: Double?, _ mirrored: Double?) {
            guard let direct, let mirrored, abs(direct-mirrored) <= 4, abs(direct) <= 30, abs(mirrored) <= 30 else { return nil }
            angle = (direct+mirrored)/2
        }
    }

    private struct Point { let t, angle: Double }
    private struct Series {
        var points: [Point] = []
        var last = -Double.infinity
        var lastCue = -Double.infinity
        var box = CGRect.zero
    }
    private var series: [Int: Series] = [:]
    private var epoch: UInt64?
    mutating func consume(_ frame: AnalysisFrame, lines: [Int: EyeLine]) -> [ReplayMoment] {
        if epoch != frame.sourceEpoch { series = [:]; epoch = frame.sourceEpoch }
        let now = frame.time
        series = series.filter { now - $0.value.last <= 0.20 }
        var results = [ReplayMoment]()
        for face in frame.faces {
            guard let line = lines[face.id], face.id > 0 else { continue }
            var s = series.removeValue(forKey: face.id) ?? Series()
            defer { series[face.id] = s }
            guard now > s.last else { continue }
            if !s.box.isEmpty && (!face.box.intersects(s.box) || !(0.75...1.33).contains(face.box.width/s.box.width)) {
                s.points = []
            }
            s.box = face.box
            s.last = now
            if let t = s.points.last?.t, now - t < 0.06 { continue }
            s.points.removeAll { now - $0.t > 1.65 }
            s.points.append(Point(t: now, angle: line.angle))
            guard now - s.lastCue > 3, let first = s.points.first, now-first.t >= 1.3 else { continue }
            func stable(_ values: [Double]) -> Double? {
                guard values.count >= 4 else { return nil }
                let sorted = values.sorted(), mid = sorted[values.count/2]
                return values.filter { abs($0-mid) <= 3 }.count * 4 >= values.count * 3 ? mid : nil
            }
            guard let a = stable(s.points.filter { now-$0.t > 1.0 }.map(\.angle)),
                  let b = stable(s.points.filter { now-$0.t < 0.46 }.map(\.angle)),
                  abs(a-b) >= 10 else { continue }
            s.lastCue = now
            let location = Self.location(s.box)
            results.append(ReplayMoment(id: "t-\(face.id)-\(now)", kind: .tilt, start: first.t, end: now,
                title: "Head tilt changes", detail: "\(location) · The line between the eyes rotates by about \(Int(abs(a-b).rounded()))° across consecutive frames.",
                track: face.id, epoch: frame.sourceEpoch))
        }
        return results
    }
    static func location(_ box: CGRect) -> String {
        let x = box.midX < 1.0/3 ? "left" : box.midX > 2.0/3 ? "right" : "center"
        let y = box.midY < 1.0/3 ? "Top" : box.midY > 2.0/3 ? "Bottom" : "Middle"
        return y == "Middle" && x == "center" ? "Center" : y + " " + x
    }
}
