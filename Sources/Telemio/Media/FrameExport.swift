import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO

/// Software-rendered stills from the same presentation timeline used by Analyzer.
/// Retain one candidate buffer and stop decoding as soon as the target is resolved.
enum FrameExport {
    private enum Stop: Error { case found }

    enum Failure: String, LocalizedError {
        case invalid = "Choose a local movie and a nonnegative time in seconds."
        case missing = "No video frame exists at or before this time."
        case bitmap = "Could not render the selected frame."
        var errorDescription: String? { rawValue }
    }

    // AV timestamps such as 6002/90000 are not integral multiples of 1/60000.
    // Round an indexed target toward the start of its own display interval.
    static func requestTime(_ seconds: Double, indexed: Bool) -> CMTime {
        let scale = 600_000_000.0
        let rounded = (seconds * scale).rounded(indexed ? .up : .down) / scale
        return CMTime(seconds: rounded, preferredTimescale: 600_000_000)
    }

    static func matches(_ actual: Double, _ target: Double) -> Bool {
        actual.isFinite && target.isFinite && abs(actual - target) <= max(1e-7, 4 * max(actual.ulp, target.ulp))
    }

    static func read(_ url: URL, at time: Double) async throws -> (image: CGImage, time: Double) {
        try Task.checkCancellation()
        guard time.isFinite, time >= 0, url.isFileURL else { throw Failure.invalid }
        var candidate: (CVPixelBuffer, CGImagePropertyOrientation, Double)?
        do {
            try await VideoReader.read(url) { buffer, orientation, pts, duration in
                guard pts.isFinite, pts >= 0 else { return }
                let limit = duration > 0 ? min(time, duration) : time
                // Rational timestamps can differ by a few ulps once converted to seconds.
                let tolerance = max(pts.ulp, limit.ulp) * 4
                if pts > limit + tolerance { throw Stop.found }
                if pts >= (candidate?.2 ?? 0) { candidate = (buffer, orientation, pts) }
                if abs(pts - limit) <= tolerance { throw Stop.found }
            }
        } catch Stop.found {}
        try Task.checkCancellation()
        guard let (buffer, orientation, pts) = candidate else { throw Failure.missing }
        return (try render(buffer, orientation: orientation), pts)
    }

    static func render(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> CGImage {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw Failure.bitmap }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let pixels = CVPixelBufferGetBaseAddress(buffer),
              let source = CGContext(data: pixels, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                     bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                         CGImageAlphaInfo.noneSkipFirst.rawValue),
              let raw = source.makeImage() else { throw Failure.bitmap }

        // Draw into an owned bitmap so the result remains valid when the reader
        // releases its buffer. The same unit-square transform drives box detection.
        let transform = SoftwareFaceBoxes.upright(orientation)
        let size = CGSize(width: w, height: h).applying(transform)
        let width = abs(size.width), height = abs(size.height)
        guard let output = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8,
                                     bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure.bitmap }
        output.scaleBy(x: width, y: height)
        output.concatenate(transform)
        output.interpolationQuality = .none
        output.draw(raw, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let image = output.makeImage() else { throw Failure.bitmap }
        return image
    }
}
