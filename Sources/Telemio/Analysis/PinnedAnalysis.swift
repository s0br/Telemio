import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Vision

/// A pin is scoped to an assigned tracking run, never a screen location.
struct TrackPin: Equatable, Sendable {
    let id: Int
    let epoch: UInt64?

    func face(in frame: AnalysisFrame?) -> FaceSample? {
        guard let frame, frame.sourceEpoch == epoch else { return nil }
        let matches = frame.faces.filter { $0.id == id }
        guard matches.count == 1, let match = matches.first, !match.box.isEmpty,
              !frame.faces.contains(where: {
                  $0.id != id && FocusedAnalysis.overlap($0.box, match.box) >= 0.25
              }) else { return nil }
        return match
    }

    /// Never cross a gap, cut, or a different assignment when collecting history.
    func neighbors(_ trace: [AnalysisFrame], now: Double) -> [AnalysisFrame] {
        var result: [AnalysisFrame] = []
        var previous = now
        for frame in trace.reversed() {
            guard frame.time <= previous, previous - frame.time <= 0.17,
                  now-frame.time <= 0.64, face(in: frame) != nil else { break }
            previous = frame.time
            if let newer = result.last, newer.time-frame.time < 0.085 { continue }
            result.append(frame)
            if result.count == 6 { break }
        }
        return result
    }
}

enum PinnedAnalysis {
    struct Sample: Sendable {
        let time: Double
        let crop: CGImage
        let signal: Bool
        let mouth: Double?
        let shoulder: Double?
        let eyeLine: Double?
    }
    struct Reading: Sendable {
        let current: Sample
        var samples: [Sample]
        var explanation: String? {
            guard let first = samples.first, first.time < current.time,
                  current.time - first.time >= 0.24, samples.count >= 3 else { return nil }
            let values = samples.compactMap(\.eyeLine)
            if values.count == samples.count, let a = values.first, let b = values.last, abs(b-a) >= 8 {
                return "The line between the eyes changed angle."
            }
            let shoulders = samples.compactMap(\.shoulder)
            if shoulders.count == samples.count, let a = shoulders.first, let b = shoulders.last, abs(b-a) >= 8 {
                return "The shoulder line changed angle."
            }
            let openings = samples.compactMap(\.mouth)
            if openings.count == samples.count, let a = openings.first, let b = openings.last, abs(b-a) > 0.08 {
                return b > a ? "Lips moved apart." : "Lips moved closer."
            }
            return nil
        }
    }

    /// Use an asymmetric region below the face. Discard any pose with an
    /// ambiguous nose or shoulders, even if a neighboring tile is clearer.
    static func torso(_ box: CGRect, width: Int, height: Int) -> CGRect? {
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let face = box.applying(.init(scaleX: CGFloat(width), y: CGFloat(height)))
        guard bounds.contains(face), min(face.width, face.height) >= 16 else { return nil }
        let body = CGRect(x: face.midX - face.width*1.9, y: face.minY - face.height*0.25,
                          width: face.width*3.8, height: face.height*3.8).integral.intersection(bounds)
        return body.width >= face.width*2 && body.maxY >= face.maxY + face.height*0.6 ? body : nil
    }

    private static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()

    /// Direct NV12/BGRA torso-region posture measurement without software rendering
    /// the full video frame. Uses a reusable IOSurface pixel buffer and the caller's
    /// Vision request (with optional 1.55x ShoulderFraming retry on close-ups).
    static func bodySample(from source: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                           face: FaceSample, frame: AnalysisFrame,
                           context: CIContext,
                           cropBuffer: inout CVPixelBuffer?,
                           framedBuffer: inout CVPixelBuffer?,
                           request: inout VNDetectHumanBodyPoseRequest,
                           mayRetryWithoutPreference: inout Bool,
                           requests: inout Int, failures: inout Int,
                           lastVisionCode: inout Int?) -> PostureSample? {
        guard FaceDetector.supportsSurfaces, face.quality >= 0.5 else { return nil }
        let orientedSize = FaceDetector.orientedSize(of: source, orientation: orientation)
        let imgW = Int(orientedSize.width), imgH = Int(orientedSize.height)
        guard let region = torso(face.box, width: imgW, height: imgH) else { return nil }
        let w = Int(region.width), h = Int(region.height)
        guard w > 0, h > 0 else { return nil }

        let buffer: CVPixelBuffer
        if let existing = cropBuffer,
           CVPixelBufferGetWidth(existing) == w,
           CVPixelBufferGetHeight(existing) == h,
           CVPixelBufferGetPixelFormatType(existing) == kCVPixelFormatType_32BGRA {
            buffer = existing
        } else {
            var created: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA,
                                      attrs as CFDictionary, &created) == kCVReturnSuccess,
                  let created else { return nil }
            cropBuffer = created
            buffer = created
        }

        let ciSource = CIImage(cvPixelBuffer: source).oriented(orientation)
        let ciRect = CGRect(x: region.minX, y: CGFloat(imgH) - region.maxY,
                            width: region.width, height: region.height)
        let croppedCI = ciSource.cropped(to: ciRect)
            .transformed(by: CGAffineTransform(translationX: -ciRect.minX, y: -ciRect.minY))
        context.render(croppedCI, to: buffer, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       colorSpace: rgbColorSpace)

        let scaled = face.box.applying(.init(scaleX: CGFloat(imgW), y: CGFloat(imgH)))
            .offsetBy(dx: -region.minX, dy: -region.minY)
            .applying(.init(scaleX: 1 / region.width, y: 1 / region.height))
        let local = FaceSample(id: face.id, box: scaled, points: [], quality: face.quality,
                               brow: nil, eye: nil, mouth: nil)

        requests += 1
        do {
            do {
                try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([request])
            } catch {
                guard mayRetryWithoutPreference else { throw error }
                mayRetryWithoutPreference = false
                request = VNDetectHumanBodyPoseRequest()
                try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([request])
            }
        } catch {
            failures += 1
            let failure = error as NSError
            if failure.domain == VNErrorDomain { lastVisionCode = failure.code }
            return nil
        }

        let bodies = PostureDetector.extractBodies(from: request.results ?? [])
        let associated = PostureDetector.associate(bodies, faces: [local], at: frame.time,
                                                   size: CGSize(width: w, height: h))
        var poses = SceneContext().assess(at: frame.time, faces: [local], poses: associated, masks: nil)
        if poses.isEmpty, !Task.isCancelled, failures == 0,
           !frame.faces.contains(where: { other in
               guard other.id != face.id else { return false }
               let box = other.box.applying(.init(scaleX: CGFloat(imgW), y: CGFloat(imgH)))
               return region.contains(CGPoint(x: box.midX, y: box.midY))
           }), let layout = ShoulderFraming(width: w, height: h) {
            requests += 1
            do {
                if let retry = try layout.measure(cropCI: croppedCI, context: context,
                                                  reusableBuffer: &framedBuffer, face: local,
                                                  time: frame.time, request: &request,
                                                  mayRetryWithoutPreference: &mayRetryWithoutPreference) {
                    poses = [retry]
                }
            } catch {
                failures += 1
                lastVisionCode = (error as NSError).code
            }
        }
        guard poses.count == 1, let pose = poses.first, pose.track == face.id, pose.isStable,
              let left = pose.joints[.leftShoulder], let right = pose.joints[.rightShoulder],
              min(left.y, right.y) > scaled.midY, min(left.x, right.x) < scaled.midX,
              max(left.x, right.x) > scaled.midX else { return nil }
        return mapPose(pose, region: region, size: orientedSize, frame: frame, face: face)
    }

    static func bodySample(_ image: CGImage, face: FaceSample, frame: AnalysisFrame,
                           detector: PostureDetector) -> PostureSample? {
        guard FaceDetector.supportsSurfaces, face.quality >= 0.5,
              let region = torso(face.box, width: image.width, height: image.height),
              let crop = image.cropping(to: region) else { return nil }
        let w = crop.width, h = crop.height
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        let drawn: Bool = {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(buffer),
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                        CGImageAlphaInfo.noneSkipFirst.rawValue) else { return false }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }()
        guard drawn else { return nil }
        let scaled = face.box.applying(.init(scaleX: CGFloat(image.width), y: CGFloat(image.height)))
            .offsetBy(dx: -region.minX, dy: -region.minY)
            .applying(.init(scaleX: 1/region.width, y: 1/region.height))
        let local = FaceSample(id: face.id, box: scaled, points: [], quality: face.quality, brow: nil, eye: nil, mouth: nil)
        var poses = detector.detect(buffer, orientation: .up, at: frame.time, faces: [local])
        if poses.isEmpty, !Task.isCancelled,
           !frame.faces.contains(where: { other in
               guard other.id != face.id else { return false }
               let box = other.box.applying(.init(scaleX: CGFloat(image.width), y: CGFloat(image.height)))
               return region.contains(CGPoint(x: box.midX, y: box.midY))
           }), let retry = detector.retryFraming(crop, face: local, at: frame.time) {
            poses = [retry]
        }
        guard poses.count == 1, let pose = poses.first, pose.track == face.id, pose.isStable,
              let left = pose.joints[.leftShoulder], let right = pose.joints[.rightShoulder],
              min(left.y,right.y) > scaled.midY, min(left.x,right.x) < scaled.midX,
              max(left.x,right.x) > scaled.midX else { return nil }
        let full = CGSize(width:image.width,height:image.height)
        return mapPose(pose, region:region, size:full, frame:frame, face:face)
    }

    static func mapPose(_ pose: PostureSample, region: CGRect, size: CGSize,
                        frame: AnalysisFrame, face: FaceSample) -> PostureSample? {
        guard pose.time == frame.time, pose.track == face.id, pose.shoulderTilt != nil,
              pose.isStable, face.quality >= 0.5, size.width > 0, size.height > 0,
              !region.isEmpty, CGRect(origin:.zero,size:size).contains(region) else { return nil }
        let points = pose.joints.mapValues { p in
            CGPoint(x:(region.minX + p.x*region.width)/size.width,
                    y:(region.minY + p.y*region.height)/size.height)
        }
        guard let left = points[.leftShoulder], let right = points[.rightShoulder],
              min(left.y,right.y) > face.box.midY, min(left.x,right.x) < face.box.midX,
              max(left.x,right.x) > face.box.midX,
              !frame.faces.contains(where:{ other in
                  other.id != face.id && (other.box.intersects(face.box) || other.box.contains(left) || other.box.contains(right))
              }) else { return nil }
        return PostureSample(time:frame.time,track:face.id,joints:points,size:size)
    }

    /// Source PTS only. No scaling, screen capture, or second whole-file scan.
    static func run(url: URL, pin: TrackPin, frames: [AnalysisFrame], posture: Bool,
                    device: FaceDetector.ComputePreference = .automatic, software: Bool = !FaceDetector.supportsSurfaces,
                    first: @Sendable (Reading) async -> Void) async throws -> Reading {
        guard let target = frames.first else { throw FocusedAnalysis.Failure.invalid }
        let stamp = try SourceIdentity.Stamp(url)
        let detector = FaceDetector(boxesOnly:software, landmarksPreference:device)
        func measure(_ image: CGImage, _ frame: AnalysisFrame) throws -> Sample {
            try Task.checkCancellation()
            guard let face = pin.face(in: frame),
                  let region = FocusedAnalysis.Region(target: face.box, width: image.width,
                                                      height: image.height, padding: 0.5),
                  let crop = image.cropping(to: region.pixels) else { throw FocusedAnalysis.Failure.invalid }
            let neighbors = frame.faces.filter { $0.id != pin.id }.map(\.box)
            let candidates = ((try? detector.detect(crop)) ?? []).map(region.mapped)
            let unique = try? FocusedAnalysis.select(candidates, target: face.box, neighbors: neighbors)
            let angles = candidates.filter { FocusedAnalysis.overlap($0.box, face.box) > 0.25 }
            let eye = angles.count == 1 && FocusedAnalysis.overlap(angles[0].box, face.box) >= 0.55 &&
                !neighbors.contains(where: { FocusedAnalysis.overlap(angles[0].box, $0) > 0.25 })
                    ? angles[0].coarseTilt?.angle : nil
            let angle = posture ? bodySample(image, face: face, frame: frame, detector:PostureDetector(preference:device))?.shoulderTilt : nil
            // Keep the wider analysis context out of the portrait so a
            // neighboring tile does not appear above the selected participant.
            let display = FocusedAnalysis.Region(target:face.box,width:image.width,height:image.height,padding:0.25)
                .flatMap { image.cropping(to:$0.pixels) } ?? crop
            return Sample(time: frame.time, crop: display, signal: unique != nil,
                          mouth: unique.flatMap { $0.mouth.isFinite ? $0.mouth : nil }, shoulder: angle, eyeLine: eye)
        }
        func fetch(_ wanted: [AnalysisFrame]) async throws -> [Sample] {
            guard let newest = wanted.first, let oldest = wanted.last else { return [] }
            var values: [Sample] = []
            let range = max(0,oldest.time-0.002)..<(newest.time+0.002)
            try await VideoReader.read(url, range: range) { buffer, orientation, time, _ in
                guard let frame = wanted.first(where: { FrameExport.matches($0.time, time) }) else { return }
                let upright = try FrameExport.render(buffer, orientation: orientation)
                values.append(try measure(upright, frame))
            }
            guard try SourceIdentity.Stamp(url) == stamp else { throw FocusedAnalysis.Failure.missing }
            return values
        }
        // Deliver the paused frame first, then fill in at most 0.64 s of history.
        guard let current = try await fetch([target]).first else { throw FocusedAnalysis.Failure.missing }
        var result = Reading(current: current, samples: [current])
        if frames.count >= 3 {
            await first(result)
            try Task.checkCancellation()
            let neighbors = try await fetch(Array(frames.dropFirst()))
            if neighbors.count + 1 == frames.count { result.samples = neighbors + [current] }
        }
        return result
    }
}
