import CoreVideo
import Foundation

/// Sparse scene and zoom samples only. The retained buffer stays locked until
/// the final read, even when a helper closure captures the sampler.
final class PixelBufferSampler {
    private enum Storage {
        case bgra(UnsafePointer<UInt8>, Int)
        case nv12(UnsafePointer<UInt8>, Int, UnsafePointer<UInt8>, Int, Transform)
    }

    let width, height: Int
    private let buffer: CVPixelBuffer
    private let storage: Storage

    static func withLocked<R>(_ buffer: CVPixelBuffer, _ body: (PixelBufferSampler) -> R) -> R? {
        PixelBufferSampler(buffer).map(body)
    }

    init?(_ buffer: CVPixelBuffer, requireMatrix: Bool = false) {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0, width <= Int.max / 4, height < Int.max,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        guard let storage = Self.storage(buffer, width: width, height: height, requireMatrix: requireMatrix) else {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            return nil
        }
        self.buffer = buffer
        self.width = width
        self.height = height
        self.storage = storage
    }

    deinit { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

    private static func storage(_ buffer: CVPixelBuffer, width: Int, height: Int, requireMatrix: Bool) -> Storage? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        if format == kCVPixelFormatType_32BGRA {
            let row = CVPixelBufferGetBytesPerRow(buffer)
            guard let base = CVPixelBufferGetBaseAddress(buffer), row >= 4 * width,
                  row <= Int.max / height else { return nil }
            return .bgra(base.assumingMemoryBound(to: UInt8.self), row)
        }
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferGetWidthOfPlane(buffer, 0) >= width,
              CVPixelBufferGetHeightOfPlane(buffer, 0) >= height,
              CVPixelBufferGetWidthOfPlane(buffer, 1) >= (width + 1) / 2,
              CVPixelBufferGetHeightOfPlane(buffer, 1) >= (height + 1) / 2,
              let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1),
              let transform = Transform(buffer, requireMatrix: requireMatrix) else { return nil }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        guard yRow >= width, uvRow >= (width + 1) / 2 * 2,
              max(yRow, uvRow) <= Int.max / height else { return nil }
        return .nv12(y.assumingMemoryBound(to: UInt8.self), yRow,
                     uv.assumingMemoryBound(to: UInt8.self), uvRow, transform)
    }

    @inline(__always)
    func bgr(x: Int, y: Int) -> SIMD3<UInt8> {
        precondition(x >= 0 && x < width && y >= 0 && y < height)
        switch storage {
        case .bgra(let base, let row):
            let i = y * row + 4 * x
            return SIMD3(base[i], base[i+1], base[i+2])
        case .nv12(let luma, let yRow, let uv, let uvRow, let transform):
            let i = (y >> 1) * uvRow + (x & ~1)
            return transform.bgr(y: luma[y * yRow + x], cb: uv[i], cr: uv[i+1])
        }
    }

    @inline(__always)
    func luma(x: Int, y: Int) -> Int {
        precondition(x >= 0 && x < width && y >= 0 && y < height)
        switch storage {
        case .bgra(let base, let row):
            let i = y * row + 4 * x
            return (29 * Int(base[i]) + 150 * Int(base[i+1]) + 77 * Int(base[i+2])) >> 8
        case .nv12(let luma, let yRow, _, _, let transform):
            // Stay on the Y plane for scene context. No chroma reads or RGB conversion.
            let value = Int32(luma[y * yRow + x])
            return Int(UInt8(clamping: ((value - transform.offset) * transform.cy + 8192) >> 14))
        }
    }

    /// Count chroma and row padding, plus any inter-plane alignment reported by Core Video.
    static func byteFootprint(of buffer: CVPixelBuffer) -> Int {
        let planes = CVPixelBufferGetPlaneCount(buffer)
        var bytes = 0
        for plane in 0..<max(1, planes) {
            let stride = planes == 0 ? CVPixelBufferGetBytesPerRow(buffer) : CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let rows = planes == 0 ? CVPixelBufferGetHeight(buffer) : CVPixelBufferGetHeightOfPlane(buffer, plane)
            guard stride > 0, rows > 0, rows <= (Int.max - bytes) / stride else { return 0 }
            bytes += stride * rows
        }
        return max(bytes, CVPixelBufferGetDataSize(buffer))
    }

    /// Fixed-point conversion at 14 fractional bits. Resolve range and matrix
    /// once per buffer. Unknown color tags must not silently select another matrix.
    private struct Transform {
        let offset, cy, rv, gu, gv, bu: Int32
        init?(_ buffer: CVPixelBuffer, requireMatrix: Bool) {
            let full = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let matrix: String
            if let attachment = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) {
                guard let tag = attachment as? String else { return nil }
                matrix = tag
            } else {
                // Preserve the existing BT.601 default for untagged production frames.
                guard !requireMatrix else { return nil }
                matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String
            }
            offset = full ? 0 : 16
            cy = full ? 16384 : 19077
            if matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) {
                (rv, gu, gv, bu) = full ? (22970, 5638, 11700, 29032) : (26149, 6419, 13320, 33050)
            } else if matrix == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
                (rv, gu, gv, bu) = full ? (25802, 3069, 7670, 30402) : (29372, 3494, 8731, 34610)
            } else if matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
                (rv, gu, gv, bu) = full ? (24160, 2696, 9361, 30825) : (27503, 3069, 10657, 35091)
            } else { return nil }
        }

        @inline(__always)
        func bgr(y: UInt8, cb: UInt8, cr: UInt8) -> SIMD3<UInt8> {
            let u = Int32(cb) &- 128, v = Int32(cr) &- 128
            let scaled = (Int32(y) &- offset) &* cy &+ 8192
            let b = (scaled &+ bu &* u) &>> 14
            let g = (scaled &- gu &* u &- gv &* v) &>> 14
            let r = (scaled &+ rv &* v) &>> 14
            return SIMD3(UInt8(clamping: b), UInt8(clamping: g), UInt8(clamping: r))
        }
    }
}
