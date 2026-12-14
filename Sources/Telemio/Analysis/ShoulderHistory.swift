import CMotion
import Foundation

/// Only geometry is retained. A seek consults a bounded slice of past observations.
struct ShoulderHistory {
    enum Status: String, Codable { case missing, stale, insufficient, unstable, measured }

    struct Assessment: Encodable {
        let status: Status
        let distinctObservations: Int
        let observedSeconds: Double
        let cyclesPerMinute: Double?
        let bilateralAgreement: Double?
        let commonMotion: Double?
    }

    private var tracks: [Int: [TelemioShoulderPoint]] = [:]
    private var lastFrame = -Double.infinity
    private var epoch: UInt64?
    private static let window = 24.75

    private static func point(_ pose: PostureSample, in frame: AnalysisFrame) -> TelemioShoulderPoint? {
        guard pose.isStable, let face = pose.matchedFace(in: frame),
              let a = pose.joints[.leftShoulder], let b = pose.joints[.rightShoulder],
              let tilt = pose.shoulderTilt, abs(tilt) <= 25,
              face.box.midY < min(a.y, b.y) else { return nil }
        return TelemioShoulderPoint(time: pose.time, leftY: a.y, rightY: b.y,
                                   centerX: (a.x + b.x) * 0.5, span: abs(a.x - b.x),
                                   faceY: face.box.midY, faceHeight: face.box.height)
    }

    mutating func append(_ frame: AnalysisFrame) {
        append(frame, selecting: nil)
    }

    private mutating func append(_ frame: AnalysisFrame, selecting selected: Int?) {
        guard frame.time.isFinite, frame.time >= 0 else { return }
        if frame.time < lastFrame || epoch != frame.sourceEpoch { tracks.removeAll() }
        epoch = frame.sourceEpoch
        lastFrame = frame.time
        var visible = Set<Int>()
        for pose in frame.poses where selected == nil || selected == pose.track {
            guard let id = pose.track, let p = Self.point(pose, in: frame) else { continue }
            visible.insert(id)
            if let last = tracks[id]?.last {
                if p.time == last.time { continue }
                if p.time < last.time || p.time - last.time > 0.65 { tracks[id] = nil }
            }
            tracks[id, default: []].append(p)
            while let first = tracks[id]?.first, first.time < p.time - Self.window {
                tracks[id]?.removeFirst()
            }
        }
        for id in tracks.keys where !visible.contains(id) { tracks[id] = nil }
    }

    /// Pearson agreement between the two shoulder traces and the fraction of
    /// their displacement shared with the head, pan or scale. Screen geometry
    /// is a camera-motion proxy, so reject ambiguous movement conservatively.
    private static func stability(_ samples: [TelemioShoulderPoint]) -> (Double, Double)? {
        let n = Double(samples.count)
        let origin = samples[0].time
        let middle = samples.reduce(0.0) { $0 + ($1.time - origin) } / n
        let times = samples.map { $0.time - origin - middle }
        let variance = times.reduce(0.0) { $0 + $1 * $1 }
        guard variance > 0 else { return nil }
        func residuals(_ key: KeyPath<TelemioShoulderPoint, Double>) -> [Double] {
            let mean = samples.reduce(0.0) { $0 + $1[keyPath: key] } / n
            var values = samples.map { $0[keyPath: key] - mean }
            var trend = 0.0
            for i in values.indices { trend += times[i] * values[i] }
            for i in values.indices { values[i] -= times[i] * (trend / variance) }
            return values
        }
        func product(_ a: [Double], _ b: [Double]) -> Double {
            var sum = 0.0
            for i in a.indices { sum += a[i] * b[i] }
            return sum
        }
        let left = residuals(\.leftY), right = residuals(\.rightY)
        let norm = sqrt(product(left, left) * product(right, right))
        let average = left.indices.map { (left[$0] + right[$0]) / 2 }
        let energy = product(average, average)
        guard norm > 1e-12, energy > 1e-12 else { return nil }
        let agreement = max(-1, min(1, product(left, right) / norm))
        let controls: [KeyPath<TelemioShoulderPoint, Double>] = [\.faceY, \.centerX, \.span, \.faceHeight]
        let common = controls.map { abs(product(average, residuals($0))) / energy }.max() ?? 0
        guard common.isFinite else { return nil }
        return (agreement, common)
    }

    func assessment(for track: Int, at time: Double) -> Assessment {
        let samples = tracks[track] ?? []
        let duration = (samples.last?.time ?? 0) - (samples.first?.time ?? 0)
        var stability: (Double, Double)?
        func result(_ status: Status, _ rate: Double? = nil) -> Assessment {
            Assessment(status: status, distinctObservations: samples.count, observedSeconds: duration,
                       cyclesPerMinute: rate, bilateralAgreement: stability?.0, commonMotion: stability?.1)
        }
        guard let last = samples.last else { return result(.missing) }
        guard time >= lastFrame, (0...0.5).contains(time - last.time) else { return result(.stale) }
        guard duration >= 24 - 1e-6, samples.count >= 72 else { return result(.insufficient) }
        stability = Self.stability(samples)
        guard let (agreement, common) = stability, agreement >= 0.65, common <= 0.60 else {
            return result(.unstable)
        }
        let rate = telemio_shoulder_rate(samples, samples.count)
        return rate.isFinite ? result(.measured, rate) : result(.unstable)
    }

    func rate(for track: Int, at time: Double) -> Double? {
        assessment(for: track, at: time).cyclesPerMinute
    }

    static func rate(in frames: [AnalysisFrame], for track: Int, at time: Double) -> Double? {
        guard time.isFinite else { return nil }
        let end = frames.pastEnd(at: time)
        guard end > 0, let pose = frames[end - 1].poses.first(where: { $0.track == track }) else { return nil }
        let start = frames.pastEnd(at: pose.time - window - 0.201)
        var history = Self()
        for frame in frames[start..<end] { history.append(frame, selecting: track) }
        return history.rate(for: track, at: time)
    }
}
