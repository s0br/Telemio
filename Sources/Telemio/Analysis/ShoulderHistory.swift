import CMotion
import Foundation

/// Keep only geometry for live tracking. Replays use a bounded slice of the
/// existing file trace, so a seek never consults future observations.
struct ShoulderHistory {
    private var tracks: [Int: [TelemioShoulderPoint]] = [:]
    private var lastFrame = -Double.infinity
    private var visible: Set<Int> = []
    private static let window = 24.75

    private static func point(_ pose: PostureSample, in frame: AnalysisFrame) -> TelemioShoulderPoint? {
        guard let track = pose.track,
              let face = frame.faces.first(where: { $0.id == track }),
              let a = pose.joints[.leftShoulder], let b = pose.joints[.rightShoulder],
              let tilt = pose.shoulderTilt, abs(tilt) <= 25,
              (0...0.201).contains(frame.time - pose.time),
              face.box.midY < min(a.y, b.y) else { return nil }
        return TelemioShoulderPoint(time: pose.time, leftY: a.y, rightY: b.y,
                                centerX: (a.x + b.x) * 0.5, span: abs(a.x - b.x),
                                faceY: face.box.midY, faceHeight: face.box.height)
    }

    mutating func append(_ frame: AnalysisFrame) {
        guard frame.time.isFinite, frame.time >= 0 else { return }
        if frame.time < lastFrame { tracks.removeAll() }
        lastFrame = frame.time
        visible.removeAll(keepingCapacity: true)
        for pose in frame.poses {
            guard let id = pose.track, let p = Self.point(pose, in: frame) else { continue }
            visible.insert(id)
            // Vision holds a pose for up to 200 ms between measurements.
            if let last = tracks[id]?.last, p.time <= last.time { continue }
            tracks[id, default: []].append(p)
            while let first = tracks[id]?.first, first.time < p.time - Self.window {
                tracks[id]?.removeFirst()
            }
        }
        for id in tracks.keys where frame.time - (tracks[id]?.last?.time ?? 0) > 0.65 {
            tracks[id] = nil
        }
    }

    private static func estimate(_ points: [TelemioShoulderPoint], at time: Double) -> Double? {
        guard let end = points.last, (0...0.5).contains(time - end.time) else { return nil }
        let rate = telemio_shoulder_rate(points, points.count)
        return rate.isFinite ? rate : nil
    }

    func rate(for track: Int, at time: Double) -> Double? {
        guard visible.contains(track), time >= lastFrame, let samples = tracks[track] else { return nil }
        return Self.estimate(samples, at: time)
    }

    static func rate(in frames: [AnalysisFrame], for track: Int, at time: Double) -> Double? {
        guard time.isFinite else { return nil }
        let end = frames.pastEnd(at: time)
        guard end > 0, let pose = frames[end - 1].poses.first(where: { $0.track == track }),
              let latest = point(pose, in: frames[end - 1]) else { return nil }
        let start = frames.pastEnd(at: latest.time - window - 0.201)
        var points: [TelemioShoulderPoint] = []
        points.reserveCapacity(128)
        for frame in frames[start..<end] {
            guard let pose = frame.poses.first(where: { $0.track == track }),
                  pose.time >= latest.time - window,
                  pose.time != points.last?.time,
                  let p = point(pose, in: frame) else { continue }
            points.append(p)
        }
        return estimate(points, at: time)
    }
}
