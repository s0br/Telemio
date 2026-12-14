import Vision

/// Some close-ups omit enough surrounding context for Vision to return no
/// skeleton. Add a constant border at 1:1 scale. Never accept any border joint.
struct ShoulderFraming {
    let side: Int
    let pixels: CGRect  // top-left source rectangle inside the square

    init?(width: Int, height: Int) {
        guard min(width, height) >= 48, max(width, height) <= 1400 else { return nil }
        side = Int(Double(max(width, height)) * 1.55)
        let top = side - height - Int(Double(side - height) * 0.7)
        pixels = CGRect(x: (side - width) / 2, y: top, width: width, height: height)
    }

    func framed(_ input: CGImage) -> CGImage? {
        guard input.width == Int(pixels.width), input.height == Int(pixels.height),
              let context = CGContext(data: nil, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        context.setFillColor(gray: 0.45, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.draw(input, in: CGRect(x: pixels.minX, y: CGFloat(side) - pixels.maxY,
                                       width: pixels.width, height: pixels.height))
        return context.makeImage()
    }

    func local(_ upright: CGPoint) -> CGPoint? {
        let pixel = CGPoint(x: upright.x * CGFloat(side), y: upright.y * CGFloat(side))
        guard pixel.x.isFinite, pixel.y.isFinite, pixels.contains(pixel) else { return nil }
        return CGPoint(x: (pixel.x - pixels.minX) / pixels.width, y: (pixel.y - pixels.minY) / pixels.height)
    }

    func measure(_ crop: CGImage, face: FaceSample, time: Double,
                 preference: FaceDetector.ComputePreference) throws -> PostureSample? {
        guard let image = framed(crop) else { return nil }
        let request = VNDetectHumanBodyPoseRequest()
        if let device = FaceDetector.preferredComputeDevice(preference, for: request) {
            request.setComputeDevice(device, for: .main)
        }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        guard let bodies = request.results, bodies.count == 1, let points = try? bodies[0].recognizedPoints(.all)
        else { return nil }
        func point(_ name: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
            guard let p = points[name], let upright = PostureDetector.upright(p.location, confidence: p.confidence)
            else { return nil }
            return local(upright)
        }
        guard let nose = point(.nose), face.box.contains(nose),
              let a = point(.leftShoulder), let b = point(.rightShoulder),
              min(a.x, b.x) < face.box.midX, max(a.x, b.x) > face.box.midX,
              min(a.y, b.y) > face.box.midY,
              abs(a.x - b.x) >= face.box.width * 0.8 else { return nil }
        return PostureSample(time: time, track: face.id, joints: [.leftShoulder: a, .rightShoulder: b], size: pixels.size)
    }

    static func control(_ image: CGImage, preference: FaceDetector.ComputePreference) -> Bool {
        let request = VNDetectFaceRectanglesRequest()
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) }
        catch { return false }
        guard let faces = request.results, faces.count == 1, let face = faces.first else { return false }
        let box = face.boundingBox
        let upright = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
        guard let region = PinnedAnalysis.torso(upright, width: image.width, height: image.height),
              let crop = image.cropping(to: region), let layout = Self(width: crop.width, height: crop.height) else { return false }
        let local = upright.applying(.init(scaleX: CGFloat(image.width), y: CGFloat(image.height)))
            .offsetBy(dx: -region.minX, dy: -region.minY)
            .applying(.init(scaleX: 1 / region.width, y: 1 / region.height))
        let sample = FaceSample(id: 1, box: local, points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
        let result = try? layout.measure(crop, face: sample, time: 0, preference: preference)
        return result?.shoulderTilt != nil
    }
}
