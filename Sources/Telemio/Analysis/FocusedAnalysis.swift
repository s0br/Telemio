import AVFoundation
import SwiftUI

/// Optional single-frame analysis. Never feeds extra observations to the
/// ordered tracker or replaces the calibrated first-pass timeline.
enum FocusedAnalysis {
    enum Failure: String, LocalizedError {
        case unavailable = "Landmarks unavailable on this Mac."
        case invalid = "The selected region is too small or missing."
        case uncertain = "No unique face in this crop. Try another frame."
        case missing = "Could not verify the original frame."
        var errorDescription: String? { rawValue }
    }

    struct Region {
        let pixels: CGRect
        let unit: CGRect

        init?(target: CGRect, width: Int, height: Int, padding: CGFloat) {
            guard width > 0, height > 0, (0...1).contains(padding),
                  target.size.width > 0, target.size.height > 0,
                  CGRect(x: 0, y: 0, width: 1, height: 1).contains(target) else { return nil }
            let w = CGFloat(width), h = CGFloat(height)
            let face = CGRect(x: target.minX * w, y: target.minY * h,
                              width: target.width * w, height: target.height * h)
            guard min(face.width, face.height) >= 16 else { return nil }
            let crop = face.insetBy(dx: -face.width * padding, dy: -face.height * padding)
                .integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
            guard !crop.isEmpty else { return nil }
            pixels = crop
            // Map using the actual integer pixel edges, including edge clipping.
            unit = CGRect(x: crop.minX / w, y: crop.minY / h, width: crop.width / w, height: crop.height / h)
        }

        func mapped(_ detection: Detection) -> Detection {
            func point(_ p: CGPoint) -> CGPoint {
                CGPoint(x: unit.minX + p.x * unit.width, y: unit.minY + p.y * unit.height)
            }
            let box = CGRect(origin: point(detection.box.origin),
                             size: CGSize(width: detection.box.width * unit.width,
                                          height: detection.box.height * unit.height))
            return Detection(box: box, points: detection.points.map(point), quality: detection.quality,
                             brow: detection.brow, eye: detection.eye, mouth: detection.mouth,
                             geometry: detection.geometry, coarseTilt: detection.coarseTilt)
        }
    }

    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let region = a.intersection(b)
        guard !region.isEmpty else { return 0 }
        let area = region.width * region.height
        return area / (a.width * a.height + b.width * b.height - area)
    }

    /// Candidate must fit the original box and be clearly separated from
    /// other plausible matches in both passes. Reject rather than pick a winner.
    static func select(_ detections: [Detection], target: CGRect, neighbors: [CGRect]) throws -> Detection? {
        let nearby = detections.filter { overlap(target, $0.box) >= 0.25 }
        guard nearby.count <= 1 else { throw Failure.uncertain }
        guard let face = nearby.first, overlap(target, face.box) >= 0.5,
              abs(face.box.midX - target.midX) <= target.width * 0.25,
              abs(face.box.midY - target.midY) <= target.height * 0.25 else { return nil }
        guard !neighbors.contains(where: { overlap($0, face.box) >= 0.25 }) else { throw Failure.uncertain }
        guard !face.points.isEmpty, (0.5...1).contains(face.quality),
              [face.brow, face.eye, face.mouth].contains(where: { $0.isFinite }) else { return nil }
        return face
    }

    struct Result: Sendable {
        let detection: Detection
        let originalPoints: Int
        let originalQuality: Double
        let sourceTime: Double
        let elapsedMS: Double
        let attempts: Int
    }

    private static func still(_ url: URL, at time: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // No maximumSize. The original decoded image is the only input to both passes.
        for await item in generator.images(for: [FrameExport.requestTime(time, indexed: true)]) {
            try Task.checkCancellation()
            if case let .success(_, image, actual) = item, FrameExport.matches(actual.seconds, time) {
                return image
            }
        }
        try Task.checkCancellation()
        var exact: CGImage?
        try await VideoReader.read(url, range: max(0, time - 0.04)..<(time + 0.04)) { buffer, orientation, pts, _ in
            if FrameExport.matches(pts, time) { exact = try FrameExport.render(buffer, orientation: orientation) }
        }
        guard let exact else { throw Failure.missing }
        return exact
    }

    static func run(_ url: URL, frame: AnalysisFrame, track: Int) async throws -> Result {
        try Task.checkCancellation()
        guard url.isFileURL, frame.time.isFinite, frame.time >= 0,
              let target = frame.faces.first(where: { $0.id == track }) else { throw Failure.invalid }
        guard FaceDetector.supportsSurfaces else { throw Failure.unavailable }
        let stamp = try SourceIdentity.Stamp(url)
        let start = CACurrentMediaTime()
        let image = try await still(url, at: frame.time)
        let detector = FaceDetector()
        let neighbors = frame.faces.filter { $0.id != track }.map(\.box)
        var last: CGRect?
        for (index, pad) in [CGFloat(0.42), CGFloat(0.9)].enumerated() {
            try Task.checkCancellation()
            guard let region = Region(target: target.box, width: image.width, height: image.height, padding: pad),
                  last != region.pixels, let imageCrop = image.cropping(to: region.pixels) else { break }
            last = region.pixels
            let detections = try detector.detect(imageCrop).map(region.mapped)
            try Task.checkCancellation()
            if let match = try select(detections, target: target.box, neighbors: neighbors) {
                guard try SourceIdentity.Stamp(url) == stamp else { throw Failure.missing }
                return Result(detection: match, originalPoints: target.points.count, originalQuality: target.quality,
                              sourceTime: frame.time, elapsedMS: (CACurrentMediaTime() - start) * 1_000,
                              attempts: index + 1)
            }
        }
        throw Failure.uncertain
    }
}

@MainActor
struct FocusedAnalysisView: View {
    @ObservedObject var session: Session
    @State private var job: Task<Void, Never>?
    @State private var result: FocusedAnalysis.Result?
    @State private var errorText: String?
    @State private var token: UUID?
    @State private var target: Key?

    private struct Key: Equatable {
        let item: ObjectIdentifier
        let time: Double
        let epoch: UInt64?
        let track: Int
    }
    private var key: Key? {
        guard session.mode == .recording, !session.seekPending, let item = session.player.currentItem,
              let frame = session.currentFrame, let track = session.selected,
              (0..<0.35).contains(session.time - frame.time),
              frame.faces.contains(where: { $0.id == track }) else { return nil }
        return Key(item: ObjectIdentifier(item), time: frame.time, epoch: frame.sourceEpoch, track: track)
    }
    private func clear() {
        token = nil
        job?.cancel()
        job = nil
        target = nil
        result = nil
        errorText = nil
    }
    private func start() {
        session.pause()
        clear()
        guard let current = key, let frame = session.currentFrame else { return }
        target = current
        guard let url = session.focusedRecordingURL else {
            errorText = FocusedAnalysis.Failure.missing.rawValue
            return
        }
        let ticket = UUID()
        token = ticket
        job = Task { @MainActor in
            defer { if token == ticket { job = nil } }
            do {
                let sample = try await FocusedAnalysis.run(url, frame: frame, track: current.track)
                guard !Task.isCancelled, ticket == token, current == key, !session.playing,
                      url == session.focusedRecordingURL else { return }
                result = sample
            } catch {
                guard !Task.isCancelled, ticket == token, current == key else { return }
                errorText = (error as? FocusedAnalysis.Failure)?.rawValue ?? FocusedAnalysis.Failure.missing.rawValue
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(job == nil ? "Inspect original pixels" : "Cancel inspection") {
                    if job == nil { start() } else { clear() }
                }
                .disabled(key == nil && job == nil)
                .controlSize(.small)
                .accessibilityIdentifier("track.focusedAnalysis")
                Spacer()
                if job != nil { ProgressView().controlSize(.small) }
            }
            if target == key, !session.playing {
                if let result {
                    Text(String(format: "Landmarks   %d → %d  ·  %.0f ms", result.originalPoints,
                                result.detection.points.count, result.elapsedMS))
                    Text(String(format: "Signal quality   %.0f%% → %.0f%%", result.originalQuality * 100,
                                result.detection.quality * 100))
                    Text("Focused sample at " + HUDTime.precise(result.sourceTime) + " · timeline unchanged")
                        .foregroundStyle(HUDStyle.secondary)
                } else if let errorText {
                    Text(errorText).foregroundStyle(HUDStyle.gold)
                }
            }
        }
        .font(.caption.monospacedDigit())
        .onChange(of: key) { _, value in if value != target { clear() } }
        .onChange(of: session.playing) { _, playing in if playing { clear() } }
        .onDisappear { clear() }
        .help("Pause and try the original face crop. A second pass cannot recover detail absent from the source.")
    }
}
