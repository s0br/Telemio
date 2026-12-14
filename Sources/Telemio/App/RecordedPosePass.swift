import Foundation
import QuartzCore

/// Posture is opt-in. This second reader reuses the original track IDs and cut
/// boundaries. Never associate a pose with a nearby but different presentation time.
enum RecordedPosePass {
    struct Result {
        var framesWithPose = 0
        var quality = SceneContext.Coverage()
        var events: [MotionEvent] = []
        var inputFrames = 0, matchedFrames = 0, observations = 0
        var requests = 0, failures = 0
        var shoulderPairs = 0, cropRequests = 0, cropMatches = 0
        var lastVisionCode: Int?
        var succeeded: Bool { aligned && requests > 0 && failures == 0 }
        var aligned: Bool { inputFrames > 0 && inputFrames == matchedFrames }
    }

    static func run(_ url: URL, faces: RecordedFrameStore, output: RecordedFrameStore,
                    preference: FaceDetector.ComputePreference = .automatic,
                    progress: @escaping (Double) -> Void) async throws -> Result {
        let detector = PostureDetector(preference: preference)
        let dynamics = BodyDynamics()
        let regional = PostureDetector(preference:preference)
        var candidate = 0, previousPass = 0
        var result = Result()
        var lastProgress = CACurrentMediaTime()
        var previous = -Double.infinity
        var previousCount = 0
        try await VideoReader.read(url) { buffer, orientation, time, _ in
            try Task.checkCancellation()
            guard time >= 0, time.isFinite, time > previous else { return }
            previous = time
            result.inputFrames += 1
            defer {
                let now = CACurrentMediaTime()
                if now - lastProgress >= 0.25 {
                    progress(time)
                    lastProgress = now
                }
            }
            guard let match = faces.exact(at: time) else {
                detector.reset()
                dynamics.reset()
                if previousCount > 0 { output.append([AnalysisFrame(time: time, faces: [])]) }
                previousCount = 0
                return
            }
            result.matchedFrames += 1
            if match.cut {
                detector.reset()
                dynamics.reset()
            }
            var frame = match.frame
            frame.poses = detector.detect(buffer, orientation: orientation, at: time, faces: frame.faces)
            // One extra native-resolution upper-body region on a sampling
            // tick. Full-frame poses take priority. Never use a held crop or a
            // neighboring tile as a substitute for the scheduled participant.
            if previousPass != detector.requests && detector.failures == 0 &&
                FaceDetector.supportsSurfaces && regional.failures == 0 {
                let eligible = frame.faces.filter { f in
                    f.quality >= 0.5 && !frame.poses.contains { $0.track == f.id }
                }.sorted { $0.id < $1.id }
                if !eligible.isEmpty, let image = try? FrameExport.render(buffer,orientation:orientation) {
                    let selected = eligible[candidate % eligible.count]
                    candidate += 1
                    regional.reset()
                    if let pose = PinnedAnalysis.bodySample(image,face:selected,frame:frame,detector:regional) {
                        frame.poses.append(pose)
                        result.cropMatches += 1
                    }
                }
            }
            previousPass = detector.requests
            result.shoulderPairs += frame.poses.filter {
                $0.time == time && $0.shoulderTilt != nil && $0.isStable && $0.matchedFace(in:frame) != nil
            }.count
            try Task.checkCancellation()
            result.quality.count(frame)
            result.events.append(contentsOf: dynamics.process(frame))
            if !frame.poses.isEmpty { result.framesWithPose += 1 }
            result.observations += frame.poses.lazy.filter { $0.time == time }.count
            // Only persist distinct measurements and explicit invalidations.
            // Cached poses are held for at most 200 ms by both detector and replay.
            if frame.poses.first?.time == time || frame.poses.count < previousCount {
                let tracks = Set(frame.poses.compactMap(\.track))
                let boxes = frame.faces.filter { tracks.contains($0.id) }.map {
                    FaceSample(id: $0.id, box: $0.box, points: [], quality: $0.quality,
                               brow: nil, eye: nil, mouth: nil)
                }
                output.append([AnalysisFrame(time: time, faces: boxes, poses: frame.poses,
                                             sourceEpoch: frame.sourceEpoch)])
            }
            previousCount = frame.poses.count
        }
        try Task.checkCancellation()
        guard result.inputFrames > 0 else { throw CocoaError(.fileReadCorruptFile) }
        result.requests = detector.requests + regional.requests
        result.cropRequests = regional.requests
        result.failures = detector.failures + regional.failures
        result.lastVisionCode = detector.lastVisionCode ?? regional.lastVisionCode
        return result
    }

    static func overlay(_ frames: [AnalysisFrame], from poses: RecordedFrameStore, through: Double = .infinity) -> [AnalysisFrame] {
        guard let first = frames.first, let last = frames.last else { return frames }
        let samples = poses.nearby(at: last.time, seconds: last.time - first.time + 0.201, maxAge: .infinity)
        guard !samples.isEmpty else { return frames }
        var index = 0
        return frames.map { frame in
            while index + 1 < samples.count && samples[index + 1].time <= frame.time { index += 1 }
            let sample = samples[index]
            guard frame.sourceEpoch == sample.sourceEpoch,
                  frame.time <= through, (0..<(0.2 - 1e-8)).contains(frame.time - sample.time) else { return frame }
            var value = frame
            // A partial invalidation may retain older poses for unchanged tiles.
            // Keep their original expiry rather than restarting the hold.
            value.poses = sample.poses.filter { (0..<(0.2 - 1e-8)).contains(frame.time - $0.time) }
            return value
        }
    }
}
