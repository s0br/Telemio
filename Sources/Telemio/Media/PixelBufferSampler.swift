import CoreVideo
import Foundation

/// Read-only sparse pixel reader supporting both 32BGRA and native planar NV12
/// (420v / 420f) pixel buffers without full-frame color-space conversion.
struct PixelBufferSampler {
    private enum Storage {
        case bgra(base: UnsafeRawPointer, rowBytes: Int)
        case nv12(yBase: UnsafeRawPointer, yRow: Int,
                  uvBase: UnsafeRawPointer, uvRow: Int,
                  uvWidth: Int, uvHeight: Int, fullRange: Bool)
    }

    let width: Int
    let height: Int
    private let storage: Storage

    static func withLocked<R>(_ buffer: CVPixelBuffer, _ body: (PixelBufferSampler) -> R) -> R? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return nil }

        switch format {
        case kCVPixelFormatType_32BGRA:
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
            let row = CVPixelBufferGetBytesPerRow(buffer)
            guard row >= width * 4 else { return nil }
            return body(PixelBufferSampler(width: width, height: height,
                                           storage: .bgra(base: base, rowBytes: row)))

        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard CVPixelBufferIsPlanar(buffer), CVPixelBufferGetPlaneCount(buffer) >= 2,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
            let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let uvRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let uvW = CVPixelBufferGetWidthOfPlane(buffer, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(buffer, 1)
            guard yRow >= width, uvW > 0, uvH > 0, uvRow >= uvW * 2 else { return nil }
            let fullRange = (format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            return body(PixelBufferSampler(width: width, height: height,
                                           storage: .nv12(yBase: yBase, yRow: yRow,
                                                          uvBase: uvBase, uvRow: uvRow,
                                                          uvWidth: uvW, uvHeight: uvH,
                                                          fullRange: fullRange)))

        default:
            return nil
        }
    }

    @inline(__always)
    func bgr(x: Int, y: Int) -> SIMD3<UInt8> {
        switch storage {
        case .bgra(let base, let rowBytes):
            let p = base.advanced(by: y * rowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
            return SIMD3(p[0], p[1], p[2])

        case .nv12(let yBase, let yRow, let uvBase, let uvRow, let uvWidth, let uvHeight, let fullRange):
            let yVal = Int(yBase.advanced(by: y * yRow + x).assumingMemoryBound(to: UInt8.self).pointee)
            let ux = min(uvWidth - 1, x >> 1)
            let uy = min(uvHeight - 1, y >> 1)
            let uv = uvBase.advanced(by: uy * uvRow + ux * 2).assumingMemoryBound(to: UInt8.self)
            let cb = Int(uv[0]) - 128
            let cr = Int(uv[1]) - 128
            let c: Int
            let r: Int, g: Int, b: Int
            if fullRange {
                c = yVal << 8
                r = (c + 359 * cr + 128) >> 8
                g = (c - 88 * cb - 183 * cr + 128) >> 8
                b = (c + 454 * cb + 128) >> 8
            } else {
                // BT.601/709 video-range approximation matching AVFoundation BGRA conversion.
                c = max(0, yVal - 16) * 298
                r = (c + 409 * cr + 128) >> 8
                g = (c - 100 * cb - 208 * cr + 128) >> 8
                b = (c + 516 * cb + 128) >> 8
            }
            return SIMD3(UInt8(clamping: b), UInt8(clamping: g), UInt8(clamping: r))
        }
    }

    @inline(__always)
    func luma(x: Int, y: Int) -> Int {
        switch storage {
        case .bgra(let base, let rowBytes):
            let bgr = base.advanced(by: y * rowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
            return (29 * Int(bgr[0]) + 150 * Int(bgr[1]) + 77 * Int(bgr[2])) >> 8

        case .nv12(let yBase, let yRow, _, _, _, _, let fullRange):
            let yVal = Int(yBase.advanced(by: y * yRow + x).assumingMemoryBound(to: UInt8.self).pointee)
            if fullRange { return yVal }
            return min(255, max(0, (max(0, yVal - 16) * 298 + 128) >> 8))
        }
    }

    /// True allocated pixel footprint across all planes (including row stride padding).
    static func byteFootprint(of buffer: CVPixelBuffer) -> Int {
        if CVPixelBufferIsPlanar(buffer) {
            let planes = CVPixelBufferGetPlaneCount(buffer)
            var total = 0
            for p in 0..<planes {
                total += CVPixelBufferGetBytesPerRowOfPlane(buffer, p) * CVPixelBufferGetHeightOfPlane(buffer, p)
            }
            return total
        }
        return CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
    }
}
