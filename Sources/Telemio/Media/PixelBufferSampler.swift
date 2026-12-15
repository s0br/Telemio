import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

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

    /// Specialized 12x12 low-pass patch sampler for `ZoomContinuity`. Hoists
    /// pixel-format dispatch, bounds checks, and upright coordinate projection
    /// outside the 576-sample loop while keeping bit-exact integer arithmetic.
    func sampleZoomPatch(box: CGRect, orientation: CGImagePropertyOrientation,
                         outerPtr: UnsafeMutablePointer<Int16>,
                         centerPtr: UnsafeMutablePointer<Int16>) -> Double {
        let w = width, h = height
        let wF = Double(w), hF = Double(h)
        let maxCol = w - 3, maxLine = h - 3
        let stepX = box.width / 12
        let stepY = box.height / 12
        var total = 0
        var squares = 0
        var oi = 0
        var ci = 0

        @inline(__always)
        func emit(_ bx: Int32, _ gy: Int32, _ rz: Int32, inCenter: Bool) {
            let luma = Int((bx &+ (gy &<< 1) &+ rz) >> 2)
            total &+= luma
            squares &+= luma &* luma
            if inCenter {
                centerPtr[ci] = Int16(truncatingIfNeeded: bx)
                centerPtr[ci &+ 1] = Int16(truncatingIfNeeded: gy)
                centerPtr[ci &+ 2] = Int16(truncatingIfNeeded: rz)
                ci &+= 3
            } else {
                outerPtr[oi] = Int16(truncatingIfNeeded: bx)
                outerPtr[oi &+ 1] = Int16(truncatingIfNeeded: gy)
                outerPtr[oi &+ 2] = Int16(truncatingIfNeeded: rz)
                oi &+= 3
            }
        }

        if orientation == .up {
            var cols = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            withUnsafeMutablePointer(to: &cols) { ptr in
                let c = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: Int.self)
                for i in 0..<12 {
                    let x = box.minX + (Double(i) + 0.5) * stepX
                    c[i] = min(maxCol, max(1, Int(x * wF)))
                }
                switch storage {
                case .bgra(let base, let row):
                    for j in 0..<12 {
                        let y = box.minY + (Double(j) + 0.5) * stepY
                        let line = min(maxLine, max(1, Int(y * hF)))
                        let rTop = base.advanced(by: (line - 1) * row)
                        let rBot = base.advanced(by: (line + 1) * row)
                        let inCenterJ = j >= 2 && j < 10
                        for i in 0..<12 {
                            let col = c[i]
                            let iL = (col - 1) &<< 2
                            let iR = (col + 1) &<< 2
                            let bx = (Int32(rTop[iL]) &+ Int32(rTop[iR]) &+ Int32(rBot[iL]) &+ Int32(rBot[iR])) >> 2
                            let gy = (Int32(rTop[iL &+ 1]) &+ Int32(rTop[iR &+ 1]) &+ Int32(rBot[iL &+ 1]) &+ Int32(rBot[iR &+ 1])) >> 2
                            let rz = (Int32(rTop[iL &+ 2]) &+ Int32(rTop[iR &+ 2]) &+ Int32(rBot[iL &+ 2]) &+ Int32(rBot[iR &+ 2])) >> 2
                            emit(bx, gy, rz, inCenter: inCenterJ && i >= 2 && i < 10)
                        }
                    }
                case .nv12(let luma, let yRow, let uv, let uvRow, let transform):
                    for j in 0..<12 {
                        let y = box.minY + (Double(j) + 0.5) * stepY
                        let line = min(maxLine, max(1, Int(y * hF)))
                        let yTop = luma.advanced(by: (line - 1) * yRow)
                        let yBot = luma.advanced(by: (line + 1) * yRow)
                        let uvTop = uv.advanced(by: ((line - 1) >> 1) * uvRow)
                        let uvBot = uv.advanced(by: ((line + 1) >> 1) * uvRow)
                        let inCenterJ = j >= 2 && j < 10
                        for i in 0..<12 {
                            let col = c[i]
                            let cL = col - 1, cR = col + 1
                            let uL = cL & ~1, uR = cR & ~1
                            let a = transform.bgr(y: yTop[cL], cb: uvTop[uL], cr: uvTop[uL &+ 1])
                            let b = transform.bgr(y: yTop[cR], cb: uvTop[uR], cr: uvTop[uR &+ 1])
                            let p = transform.bgr(y: yBot[cL], cb: uvBot[uL], cr: uvBot[uL &+ 1])
                            let d = transform.bgr(y: yBot[cR], cb: uvBot[uR], cr: uvBot[uR &+ 1])
                            let bx = (Int32(a.x) &+ Int32(b.x) &+ Int32(p.x) &+ Int32(d.x)) >> 2
                            let gy = (Int32(a.y) &+ Int32(b.y) &+ Int32(p.y) &+ Int32(d.y)) >> 2
                            let rz = (Int32(a.z) &+ Int32(b.z) &+ Int32(p.z) &+ Int32(d.z)) >> 2
                            emit(bx, gy, rz, inCenter: inCenterJ && i >= 2 && i < 10)
                        }
                    }
                }
            }
        } else {
            switch storage {
            case .bgra(let base, let row):
                for j in 0..<12 {
                    let y = box.minY + (Double(j) + 0.5) * stepY
                    let inCenterJ = j >= 2 && j < 10
                    for i in 0..<12 {
                        let x = box.minX + (Double(i) + 0.5) * stepX
                        let (u, v) = SceneCuts.rawPosition(x, y, orientation)
                        let col = min(maxCol, max(1, Int(u * wF)))
                        let line = min(maxLine, max(1, Int(v * hF)))
                        let rTop = base.advanced(by: (line - 1) * row)
                        let rBot = base.advanced(by: (line + 1) * row)
                        let iL = (col - 1) &<< 2, iR = (col + 1) &<< 2
                        let bx = (Int32(rTop[iL]) &+ Int32(rTop[iR]) &+ Int32(rBot[iL]) &+ Int32(rBot[iR])) >> 2
                        let gy = (Int32(rTop[iL &+ 1]) &+ Int32(rTop[iR &+ 1]) &+ Int32(rBot[iL &+ 1]) &+ Int32(rBot[iR &+ 1])) >> 2
                        let rz = (Int32(rTop[iL &+ 2]) &+ Int32(rTop[iR &+ 2]) &+ Int32(rBot[iL &+ 2]) &+ Int32(rBot[iR &+ 2])) >> 2
                        emit(bx, gy, rz, inCenter: inCenterJ && i >= 2 && i < 10)
                    }
                }
            case .nv12(let luma, let yRow, let uv, let uvRow, let transform):
                for j in 0..<12 {
                    let y = box.minY + (Double(j) + 0.5) * stepY
                    let inCenterJ = j >= 2 && j < 10
                    for i in 0..<12 {
                        let x = box.minX + (Double(i) + 0.5) * stepX
                        let (u, v) = SceneCuts.rawPosition(x, y, orientation)
                        let col = min(maxCol, max(1, Int(u * wF)))
                        let line = min(maxLine, max(1, Int(v * hF)))
                        let yTop = luma.advanced(by: (line - 1) * yRow)
                        let yBot = luma.advanced(by: (line + 1) * yRow)
                        let uvTop = uv.advanced(by: ((line - 1) >> 1) * uvRow)
                        let uvBot = uv.advanced(by: ((line + 1) >> 1) * uvRow)
                        let cL = col - 1, cR = col + 1
                        let uL = cL & ~1, uR = cR & ~1
                        let a = transform.bgr(y: yTop[cL], cb: uvTop[uL], cr: uvTop[uL &+ 1])
                        let b = transform.bgr(y: yTop[cR], cb: uvTop[uR], cr: uvTop[uR &+ 1])
                        let p = transform.bgr(y: yBot[cL], cb: uvBot[uL], cr: uvBot[uL &+ 1])
                        let d = transform.bgr(y: yBot[cR], cb: uvBot[uR], cr: uvBot[uR &+ 1])
                        let bx = (Int32(a.x) &+ Int32(b.x) &+ Int32(p.x) &+ Int32(d.x)) >> 2
                        let gy = (Int32(a.y) &+ Int32(b.y) &+ Int32(p.y) &+ Int32(d.y)) >> 2
                        let rz = (Int32(a.z) &+ Int32(b.z) &+ Int32(p.z) &+ Int32(d.z)) >> 2
                        emit(bx, gy, rz, inCenter: inCenterJ && i >= 2 && i < 10)
                    }
                }
            }
        }
        let mean = Double(total) / 144.0
        return sqrt(max(0, Double(squares) / 144.0 - mean * mean))
    }

    /// Specialized 108-sample background ring sampler for `SceneCuts`.
    func sampleSceneRing(box: CGRect, orientation: CGImagePropertyOrientation,
                         into colors: inout [SIMD3<UInt8>]) {
        colors.removeAll(keepingCapacity: true)
        if colors.capacity < 108 { colors.reserveCapacity(108) }
        let w = width, h = height
        let wF = Double(w), hF = Double(h)
        let midX = box.midX, midY = box.midY
        let stepX = box.width / 6, stepY = box.height / 6
        if orientation == .up {
            var cols = (-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1)
            withUnsafeMutablePointer(to: &cols) { ptr in
                let c = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: Int.self)
                for i in 0..<12 {
                    let x = midX + (Double(i) - 5.5) * stepX
                    c[i] = (x >= 0 && x <= 1) ? min(w - 1, Int(x * wF)) : -1
                }
                switch storage {
                case .bgra(let base, let row):
                    for j in 0..<12 {
                        let y = midY + (Double(j) - 5.5) * stepY
                        guard y >= 0 && y <= 1 else { continue }
                        let rPtr = base.advanced(by: min(h - 1, Int(y * hF)) * row)
                        let innerJ = j >= 3 && j < 9
                        for i in 0..<12 {
                            if innerJ && i >= 3 && i < 9 { continue }
                            let col = c[i]
                            if col < 0 { continue }
                            let o = col &<< 2
                            colors.append(SIMD3(rPtr[o], rPtr[o &+ 1], rPtr[o &+ 2]))
                        }
                    }
                case .nv12(let luma, let yRow, let uv, let uvRow, let transform):
                    for j in 0..<12 {
                        let y = midY + (Double(j) - 5.5) * stepY
                        guard y >= 0 && y <= 1 else { continue }
                        let line = min(h - 1, Int(y * hF))
                        let yPtr = luma.advanced(by: line * yRow)
                        let uvPtr = uv.advanced(by: (line >> 1) * uvRow)
                        let innerJ = j >= 3 && j < 9
                        for i in 0..<12 {
                            if innerJ && i >= 3 && i < 9 { continue }
                            let col = c[i]
                            if col < 0 { continue }
                            let uOff = col & ~1
                            colors.append(transform.bgr(y: yPtr[col], cb: uvPtr[uOff], cr: uvPtr[uOff &+ 1]))
                        }
                    }
                }
            }
            return
        }
        for j in 0..<12 {
            let y = midY + (Double(j) - 5.5) * stepY
            guard y >= 0 && y <= 1 else { continue }
            let innerJ = j >= 3 && j < 9
            for i in 0..<12 {
                if innerJ && i >= 3 && i < 9 { continue }
                let x = midX + (Double(i) - 5.5) * stepX
                guard x >= 0 && x <= 1 else { continue }
                let (u, v) = SceneCuts.rawPosition(x, y, orientation)
                colors.append(bgr(x: min(w - 1, Int(u * wF)), y: min(h - 1, Int(v * hF))))
            }
        }
    }

    /// Specialized streaming background-ring diff for `SceneCuts` (zero allocation).
    func sceneRingChanged(box: CGRect, orientation: CGImagePropertyOrientation,
                          prior: [SIMD3<UInt8>]) -> Bool {
        let w = width, h = height
        let wF = Double(w), hF = Double(h)
        let midX = box.midX, midY = box.midY
        let stepX = box.width / 6, stepY = box.height / 6
        let prevCount = prior.count
        var idx = 0
        var changed = 0
        var total = 0

        @inline(__always)
        func step(_ b: SIMD3<UInt8>) {
            if idx < prevCount {
                let a = prior[idx]
                let distance = abs(Int(a.x) - Int(b.x)) + abs(Int(a.y) - Int(b.y)) + abs(Int(a.z) - Int(b.z))
                total &+= distance
                if distance > 3 * 40 { changed &+= 1 }
            }
            idx &+= 1
        }

        if orientation == .up {
            var cols = (-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1)
            withUnsafeMutablePointer(to: &cols) { ptr in
                let c = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: Int.self)
                for i in 0..<12 {
                    let x = midX + (Double(i) - 5.5) * stepX
                    c[i] = (x >= 0 && x <= 1) ? min(w - 1, Int(x * wF)) : -1
                }
                switch storage {
                case .bgra(let base, let row):
                    for j in 0..<12 {
                        let y = midY + (Double(j) - 5.5) * stepY
                        guard y >= 0 && y <= 1 else { continue }
                        let rPtr = base.advanced(by: min(h - 1, Int(y * hF)) * row)
                        let innerJ = j >= 3 && j < 9
                        for i in 0..<12 {
                            if innerJ && i >= 3 && i < 9 { continue }
                            let col = c[i]
                            if col < 0 { continue }
                            let o = col &<< 2
                            step(SIMD3(rPtr[o], rPtr[o &+ 1], rPtr[o &+ 2]))
                        }
                    }
                case .nv12(let luma, let yRow, let uv, let uvRow, let transform):
                    for j in 0..<12 {
                        let y = midY + (Double(j) - 5.5) * stepY
                        guard y >= 0 && y <= 1 else { continue }
                        let line = min(h - 1, Int(y * hF))
                        let yPtr = luma.advanced(by: line * yRow)
                        let uvPtr = uv.advanced(by: (line >> 1) * uvRow)
                        let innerJ = j >= 3 && j < 9
                        for i in 0..<12 {
                            if innerJ && i >= 3 && i < 9 { continue }
                            let col = c[i]
                            if col < 0 { continue }
                            let uOff = col & ~1
                            step(transform.bgr(y: yPtr[col], cb: uvPtr[uOff], cr: uvPtr[uOff &+ 1]))
                        }
                    }
                }
            }
        } else {
            for j in 0..<12 {
                let y = midY + (Double(j) - 5.5) * stepY
                guard y >= 0 && y <= 1 else { continue }
                let innerJ = j >= 3 && j < 9
                for i in 0..<12 {
                    if innerJ && i >= 3 && i < 9 { continue }
                    let x = midX + (Double(i) - 5.5) * stepX
                    guard x >= 0 && x <= 1 else { continue }
                    let (u, v) = SceneCuts.rawPosition(x, y, orientation)
                    step(bgr(x: min(w - 1, Int(u * wF)), y: min(h - 1, Int(v * hF))))
                }
            }
        }
        return changed * 5 >= idx * 3 && total > idx * 3 * 55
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
            offset = full ? 0 : 16
            cy = full ? 16384 : 19077
            if let attachment = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) {
                guard CFGetTypeID(attachment) == CFStringGetTypeID() else { return nil }
                if CFEqual(attachment, kCVImageBufferYCbCrMatrix_ITU_R_709_2) {
                    (rv, gu, gv, bu) = full ? (25802, 3069, 7670, 30402) : (29372, 3494, 8731, 34610)
                } else if CFEqual(attachment, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
                    (rv, gu, gv, bu) = full ? (22970, 5638, 11700, 29032) : (26149, 6419, 13320, 33050)
                } else if CFEqual(attachment, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
                    (rv, gu, gv, bu) = full ? (24160, 2696, 9361, 30825) : (27503, 3069, 10657, 35091)
                } else {
                    return nil
                }
            } else {
                // Preserve the existing BT.601 default for untagged production frames.
                guard !requireMatrix else { return nil }
                (rv, gu, gv, bu) = full ? (22970, 5638, 11700, 29032) : (26149, 6419, 13320, 33050)
            }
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
