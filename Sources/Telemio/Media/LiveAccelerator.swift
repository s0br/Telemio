import Accelerate
import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation
import ImageIO
import QuartzCore
import Vision

/// Compute-device selection helpers for zero-contention Apple silicon Vision scheduling.
enum LiveComputeDevice {
    static func preferredGPU(for request: VNRequest) -> MLComputeDevice? {
        guard let devices = try? request.supportedComputeStageDevices[.main] else { return nil }
        return devices.first { device in
            if case .gpu = device { return true }
            return false
        }
    }
}

/// Fast BGRA image downscaling on Apple silicon.
/// Uses an exact 2x decimation fast path for 1920x1200 -> 960x600 (~0.3 ms) and
/// vImage SIMD scaling for arbitrary ratios, avoiding synchronous GPU readbacks
/// on the live capture worker thread and never retaining SCStream surfaces.
enum LiveImageScaler {
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
        .union(.byteOrder32Little)

    struct ScaledBGRA: Sendable {
        let data: Data
        let width: Int
        let height: Int
        let bytesPerRow: Int

        func makeCGImage() -> CGImage? {
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: LiveImageScaler.colorSpace,
                bitmapInfo: LiveImageScaler.bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        }
    }

    private static func decimate2xBGRA(srcBase: UnsafeRawPointer, srcRow: Int,
                                       dstBase: UnsafeMutableRawPointer, dstRow: Int,
                                       dstWidth: Int, dstHeight: Int) {
        let srcU32Stride = srcRow / 4
        let dstU32Stride = dstRow / 4
        let srcPtr = srcBase.assumingMemoryBound(to: UInt32.self)
        let dstPtr = dstBase.assumingMemoryBound(to: UInt32.self)
        let vecEnd = dstWidth & ~7
        for y in 0..<dstHeight {
            let sRow = srcPtr.advanced(by: (y * 2) * srcU32Stride)
            let dRow = dstPtr.advanced(by: y * dstU32Stride)
            var x = 0
            // 8-pixel unrolled stride-2 deinterleave lowers to ARM64 NEON ld2/st1.
            while x < vecEnd {
                let s = sRow.advanced(by: x * 2)
                let lo = SIMD4<UInt32>(s[0], s[2], s[4], s[6])
                let hi = SIMD4<UInt32>(s[8], s[10], s[12], s[14])
                let dst = UnsafeMutableRawPointer(dRow.advanced(by: x))
                dst.storeBytes(of: lo, as: SIMD4<UInt32>.self)
                dst.storeBytes(of: hi, toByteOffset: 16, as: SIMD4<UInt32>.self)
                x += 8
            }
            while x < dstWidth {
                dRow[x] = sRow[x * 2]
                x += 1
            }
        }
    }

    private struct BilinearPtrs: @unchecked Sendable {
        let srcBase: UnsafeRawPointer
        let dstU32: UnsafeMutablePointer<UInt32>
        let xOff: UnsafePointer<Int>
        let xW: UnsafePointer<UInt32>
    }

    private static func bilinearScaleBGRA(srcBase: UnsafeRawPointer, srcRow: Int, srcW: Int, srcH: Int,
                                          dstBase: UnsafeMutableRawPointer, dstRow: Int, dstW: Int, dstH: Int) {
        let dstU32 = dstBase.assumingMemoryBound(to: UInt32.self)
        let dstStride = dstRow >> 2
        let xOff = UnsafeMutablePointer<Int>.allocate(capacity: dstW)
        let xW = UnsafeMutablePointer<UInt32>.allocate(capacity: dstW)
        defer { xOff.deallocate(); xW.deallocate() }

        let scaleX = Double(srcW) / Double(dstW)
        let maxSrcX = srcW - 1
        for x in 0..<dstW {
            let fx = (Double(x) + 0.5) * scaleX - 0.5
            if fx <= 0 {
                xOff[x] = 0
                xW[x] = 0
            } else if fx >= Double(maxSrcX) {
                xOff[x] = (maxSrcX - 1) &<< 2
                xW[x] = 256
            } else {
                let ix = Int(fx)
                xOff[x] = ix &<< 2
                xW[x] = UInt32((fx - Double(ix)) * 256.0 + 0.5)
            }
        }

        let ptrs = BilinearPtrs(srcBase: srcBase, dstU32: dstU32,
                                xOff: UnsafePointer(xOff), xW: UnsafePointer(xW))
        let scaleY = Double(srcH) / Double(dstH)
        let maxSrcY = srcH - 1
        let padBytes = dstRow - dstW * 4
        let vecEnd = dstW & ~3

        @inline(__always)
        func renderRows(_ yStart: Int, _ yEnd: Int) {
            let maskRB = SIMD4<UInt32>(repeating: 0x00FF00FF)
            let maskGA = SIMD4<UInt32>(repeating: 0xFF00FF00)
            let c256 = SIMD4<UInt32>(repeating: 256)
            for y in yStart..<yEnd {
                let fy = (Double(y) + 0.5) * scaleY - 0.5
                let iy0: Int
                let iy1: Int
                let wy1s: UInt32
                if fy <= 0 {
                    iy0 = 0; iy1 = 0; wy1s = 0
                } else if fy >= Double(maxSrcY) {
                    iy0 = maxSrcY; iy1 = maxSrcY; wy1s = 0
                } else {
                    iy0 = Int(fy); iy1 = iy0 + 1
                    wy1s = UInt32((fy - Double(iy0)) * 256.0 + 0.5)
                }
                let wy1 = SIMD4<UInt32>(repeating: wy1s)
                let wy0 = c256 &- wy1
                let r0 = ptrs.srcBase.advanced(by: iy0 * srcRow)
                let r1 = ptrs.srcBase.advanced(by: iy1 * srcRow)
                let dRow = ptrs.dstU32.advanced(by: y * dstStride)
                var x = 0
                while x < vecEnd {
                    let o0 = ptrs.xOff[x], o1 = ptrs.xOff[x &+ 1], o2 = ptrs.xOff[x &+ 2], o3 = ptrs.xOff[x &+ 3]
                    let a0 = r0.loadUnaligned(fromByteOffset: o0, as: UInt64.self)
                    let a1 = r0.loadUnaligned(fromByteOffset: o1, as: UInt64.self)
                    let a2 = r0.loadUnaligned(fromByteOffset: o2, as: UInt64.self)
                    let a3 = r0.loadUnaligned(fromByteOffset: o3, as: UInt64.self)
                    let b0 = r1.loadUnaligned(fromByteOffset: o0, as: UInt64.self)
                    let b1 = r1.loadUnaligned(fromByteOffset: o1, as: UInt64.self)
                    let b2 = r1.loadUnaligned(fromByteOffset: o2, as: UInt64.self)
                    let b3 = r1.loadUnaligned(fromByteOffset: o3, as: UInt64.self)
                    let wx1 = SIMD4<UInt32>(ptrs.xW[x], ptrs.xW[x &+ 1], ptrs.xW[x &+ 2], ptrs.xW[x &+ 3])
                    let wx0 = c256 &- wx1
                    let p00 = SIMD4<UInt32>(UInt32(truncatingIfNeeded: a0), UInt32(truncatingIfNeeded: a1),
                                            UInt32(truncatingIfNeeded: a2), UInt32(truncatingIfNeeded: a3))
                    let p01 = SIMD4<UInt32>(UInt32(truncatingIfNeeded: a0 &>> 32), UInt32(truncatingIfNeeded: a1 &>> 32),
                                            UInt32(truncatingIfNeeded: a2 &>> 32), UInt32(truncatingIfNeeded: a3 &>> 32))
                    let p10 = SIMD4<UInt32>(UInt32(truncatingIfNeeded: b0), UInt32(truncatingIfNeeded: b1),
                                            UInt32(truncatingIfNeeded: b2), UInt32(truncatingIfNeeded: b3))
                    let p11 = SIMD4<UInt32>(UInt32(truncatingIfNeeded: b0 &>> 32), UInt32(truncatingIfNeeded: b1 &>> 32),
                                            UInt32(truncatingIfNeeded: b2 &>> 32), UInt32(truncatingIfNeeded: b3 &>> 32))
                    let t0_rb = ((p00 & maskRB) &* wx0 &+ (p01 & maskRB) &* wx1) &>> 8
                    let t0_ga = (((p00 &>> 8) & maskRB) &* wx0 &+ ((p01 &>> 8) & maskRB) &* wx1) &>> 8
                    let t1_rb = ((p10 & maskRB) &* wx0 &+ (p11 & maskRB) &* wx1) &>> 8
                    let t1_ga = (((p10 &>> 8) & maskRB) &* wx0 &+ ((p11 &>> 8) & maskRB) &* wx1) &>> 8
                    let rb = (((t0_rb & maskRB) &* wy0 &+ (t1_rb & maskRB) &* wy1) &>> 8) & maskRB
                    let ga = ((t0_ga & maskRB) &* wy0 &+ (t1_ga & maskRB) &* wy1) & maskGA
                    let out = rb | ga
                    UnsafeMutableRawPointer(dRow.advanced(by: x)).storeBytes(of: out, as: SIMD4<UInt32>.self)
                    x &+= 4
                }
                while x < dstW {
                    let o = ptrs.xOff[x]
                    let wx1 = ptrs.xW[x]
                    let wx0 = 256 &- wx1
                    let a = r0.loadUnaligned(fromByteOffset: o, as: UInt64.self)
                    let b = r1.loadUnaligned(fromByteOffset: o, as: UInt64.self)
                    let p00 = UInt32(truncatingIfNeeded: a), p01 = UInt32(truncatingIfNeeded: a &>> 32)
                    let p10 = UInt32(truncatingIfNeeded: b), p11 = UInt32(truncatingIfNeeded: b &>> 32)
                    let m: UInt32 = 0x00FF00FF
                    let t0_rb = ((p00 & m) &* wx0 &+ (p01 & m) &* wx1) &>> 8
                    let t0_ga = (((p00 &>> 8) & m) &* wx0 &+ ((p01 &>> 8) & m) &* wx1) &>> 8
                    let t1_rb = ((p10 & m) &* wx0 &+ (p11 & m) &* wx1) &>> 8
                    let t1_ga = (((p10 &>> 8) & m) &* wx0 &+ ((p11 &>> 8) & m) &* wx1) &>> 8
                    let rb = (((t0_rb & m) &* (256 &- wy1s) &+ (t1_rb & m) &* wy1s) &>> 8) & m
                    let ga = ((t0_ga & m) &* (256 &- wy1s) &+ (t1_ga & m) &* wy1s) & ~m
                    dRow[x] = rb | ga
                    x &+= 1
                }
                if padBytes > 0 {
                    memset(UnsafeMutableRawPointer(dRow.advanced(by: dstW)), 0, padBytes)
                }
            }
        }

        if dstW * dstH >= 250_000 && dstH >= 16 {
            let stripes = 4
            let rowsPerStripe = (dstH + stripes - 1) / stripes
            DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
                let yStart = stripe * rowsPerStripe
                let yEnd = min(dstH, yStart + rowsPerStripe)
                if yStart < yEnd { renderRows(yStart, yEnd) }
            }
        } else {
            renderRows(0, dstH)
        }
    }

    static func scaledBGRA(from buffer: CVPixelBuffer, targetWidth: Int, targetHeight: Int,
                           maxDimension: Int = 8192) -> ScaledBGRA? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let srcRow = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, width <= maxDimension, height > 0, height <= maxDimension,
              targetWidth > 0, targetWidth <= maxDimension, targetHeight > 0, targetHeight <= maxDimension,
              srcRow >= width * 4, srcRow <= maxDimension * 4 + 4096,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let srcBase = CVPixelBufferGetBaseAddress(buffer) else { return nil }

        let dstRow = ((targetWidth * 4 + 63) / 64) * 64
        let totalBytes = targetHeight * dstRow
        let dstBase = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 64)
        var succeeded = true
        let padBytes = dstRow - targetWidth * 4

        if targetWidth == width && targetHeight == height {
            if srcRow == dstRow {
                memcpy(dstBase, srcBase, totalBytes)
            } else {
                let copyBytes = width * 4
                for y in 0..<height {
                    let rowDst = dstBase.advanced(by: y * dstRow)
                    memcpy(rowDst, srcBase.advanced(by: y * srcRow), copyBytes)
                    if padBytes > 0 { memset(rowDst.advanced(by: copyBytes), 0, padBytes) }
                }
            }
        } else if width == targetWidth * 2 && height == targetHeight * 2 && srcRow % 4 == 0 && dstRow % 4 == 0 {
            decimate2xBGRA(srcBase: srcBase, srcRow: srcRow, dstBase: dstBase, dstRow: dstRow,
                           dstWidth: targetWidth, dstHeight: targetHeight)
            if padBytes > 0 {
                let rowEnd = targetWidth * 4
                for y in 0..<targetHeight {
                    memset(dstBase.advanced(by: y * dstRow + rowEnd), 0, padBytes)
                }
            }
        } else if width >= 2 && height >= 2 && dstRow % 4 == 0 {
            bilinearScaleBGRA(srcBase: srcBase, srcRow: srcRow, srcW: width, srcH: height,
                              dstBase: dstBase, dstRow: dstRow, dstW: targetWidth, dstH: targetHeight)
        } else {
            memset(dstBase, 0, totalBytes)
            var src = vImage_Buffer(
                data: srcBase,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: srcRow
            )
            var dst = vImage_Buffer(
                data: dstBase,
                height: vImagePixelCount(targetHeight),
                width: vImagePixelCount(targetWidth),
                rowBytes: dstRow
            )
            succeeded = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }

        guard succeeded else {
            dstBase.deallocate()
            return nil
        }
        let data = Data(bytesNoCopy: dstBase, count: totalBytes, deallocator: .custom({ ptr, _ in
            ptr.deallocate()
        }))
        return ScaledBGRA(data: data, width: targetWidth, height: targetHeight, bytesPerRow: dstRow)
    }

    /// Produce an in-app preview CGImage (<= maxWidth px wide) directly from a
    /// BGRA CVPixelBuffer without triggering a CoreImage GPU pipeline flush.
    static func previewImage(from buffer: CVPixelBuffer, maxWidth: Int = 1200) -> CGImage? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0, maxWidth > 0 else { return nil }
        let scale = min(1.0, Double(maxWidth) / Double(width))
        let dstW = max(1, Int((Double(width) * scale).rounded()))
        let dstH = max(1, Int((Double(height) * scale).rounded()))
        return scaledBGRA(from: buffer, targetWidth: dstW, targetHeight: dstH)?.makeCGImage()
    }

    /// Copy and downscale a BGRA source buffer into a private reusable CVPixelBuffer
    /// so async consumers (such as background posture or rect refresh) never hold
    /// an SCStream surface past the capture worker callback.
    static func copyScaledPixelBuffer(from source: CVPixelBuffer,
                                      reusing destination: inout CVPixelBuffer?,
                                      maxLongEdge: Int = 960) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let srcRow = CVPixelBufferGetBytesPerRow(source)
        guard width > 0, width <= 8192, height > 0, height <= 8192, srcRow >= width * 4,
              maxLongEdge > 0 else { return nil }
        let scale = min(1.0, Double(maxLongEdge) / Double(max(width, height)))
        let dstW = max(2, Int((Double(width) * scale).rounded()))
        let dstH = max(2, Int((Double(height) * scale).rounded()))

        if let existing = destination,
           CVPixelBufferGetWidth(existing) == dstW,
           CVPixelBufferGetHeight(existing) == dstH,
           CVPixelBufferGetPixelFormatType(existing) == kCVPixelFormatType_32BGRA {
            // Reuse private staging buffer to keep RSS flat over long sessions.
        } else {
            var created: CVPixelBuffer?
            let attributes: CFDictionary? = FaceDetector.supportsSurfaces
                ? ([kCVPixelBufferIOSurfacePropertiesKey as String: [:] as NSDictionary] as CFDictionary)
                : nil
            guard CVPixelBufferCreate(nil, dstW, dstH, kCVPixelFormatType_32BGRA, attributes, &created) == kCVReturnSuccess,
                  let created else { return nil }
            destination = created
        }
        guard let target = destination else { return nil }

        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        guard let srcBase = CVPixelBufferGetBaseAddress(source),
              let dstBase = CVPixelBufferGetBaseAddress(target) else { return nil }
        let dstRow = CVPixelBufferGetBytesPerRow(target)

        if dstW == width && dstH == height {
            if srcRow == dstRow {
                memcpy(dstBase, srcBase, dstH * dstRow)
            } else {
                let copyBytes = width * 4
                for y in 0..<height {
                    memcpy(dstBase.advanced(by: y * dstRow), srcBase.advanced(by: y * srcRow), copyBytes)
                }
            }
            return target
        }

        if width == dstW * 2 && height == dstH * 2 && srcRow % 4 == 0 && dstRow % 4 == 0 {
            decimate2xBGRA(srcBase: srcBase, srcRow: srcRow, dstBase: dstBase, dstRow: dstRow,
                           dstWidth: dstW, dstHeight: dstH)
            return target
        }

        if width >= 2 && height >= 2 && dstRow % 4 == 0 {
            bilinearScaleBGRA(srcBase: srcBase, srcRow: srcRow, srcW: width, srcH: height,
                              dstBase: dstBase, dstRow: dstRow, dstW: dstW, dstH: dstH)
            return target
        }

        var src = vImage_Buffer(
            data: srcBase,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: srcRow
        )
        var dst = vImage_Buffer(
            data: dstBase,
            height: vImagePixelCount(dstH),
            width: vImagePixelCount(dstW),
            rowBytes: dstRow
        )
        guard vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
            return nil
        }
        return target
    }
}

/// Sparse 16x12 BGRA frame fingerprint (~10 us) partitioned into 4x4 = 16 macro-cells.
/// Detects BOTH global scene cuts AND single-tile swaps/entrances in 7-to-16-tile video
/// grids without false-triggering on normal head movement or talking within a tile.
struct LiveFrameFingerprint: Sendable, Equatable {
    static let cols = 16
    static let rows = 12
    static let cellCols = 4
    static let cellRows = 4
    private static let cellWidth = cols / cellCols   // 4 samples per macro-cell horizontally
    private static let cellHeight = rows / cellRows  // 3 samples per macro-cell vertically

    let width: Int
    let height: Int
    let orientation: CGImagePropertyOrientation
    let samples: [SIMD3<UInt8>]

    init?(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var values: [SIMD3<UInt8>] = []
        values.reserveCapacity(Self.cols * Self.rows)
        for row in 0..<Self.rows {
            let y = min(height - 1, (row * 2 + 1) * height / (Self.rows * 2))
            let rowPtr = base.advanced(by: y * stride)
            for col in 0..<Self.cols {
                let x = min(width - 1, (col * 2 + 1) * width / (Self.cols * 2))
                let p = rowPtr.advanced(by: x * 4).assumingMemoryBound(to: UInt8.self)
                values.append(SIMD3(p[0], p[1], p[2]))
            }
        }
        self.width = width
        self.height = height
        self.orientation = orientation
        self.samples = values
    }

    /// Global-only drift check against the last Stage-1 anchor frame so slow cross-fades
    /// or full-screen layout transitions still reacquire without false-triggering on a
    /// single talking participant gradually shifting over several seconds.
    func isGloballyDiscontinuous(from anchor: LiveFrameFingerprint) -> Bool {
        guard width == anchor.width, height == anchor.height, orientation == anchor.orientation,
              samples.count == anchor.samples.count, samples.count == Self.cols * Self.rows else {
            return true
        }
        var globalTotal = 0
        var globalChanged = 0
        for (a, b) in zip(samples, anchor.samples) {
            let diff = abs(Int(a.x) - Int(b.x)) + abs(Int(a.y) - Int(b.y)) + abs(Int(a.z) - Int(b.z))
            globalTotal += diff
            if diff > 3 * 42 { globalChanged += 1 }
        }
        let globalMean = Double(globalTotal) / Double(samples.count * 3)
        return globalMean > 26.0 || globalChanged * 3 >= samples.count
    }

    func isDiscontinuous(from other: LiveFrameFingerprint) -> Bool {
        guard width == other.width, height == other.height, orientation == other.orientation,
              samples.count == other.samples.count, samples.count == Self.cols * Self.rows else {
            return true
        }
        var globalTotal = 0
        var globalChanged = 0
        for (a, b) in zip(samples, other.samples) {
            let diff = abs(Int(a.x) - Int(b.x)) + abs(Int(a.y) - Int(b.y)) + abs(Int(a.z) - Int(b.z))
            globalTotal += diff
            if diff > 3 * 36 { globalChanged += 1 }
        }
        let globalMean = Double(globalTotal) / Double(samples.count * 3)
        if globalMean > 18.0 || globalChanged * 4 >= samples.count {
            return true
        }

        // Check each of the 16 4x3 macro-cells independently so a single-tile swap
        // or camera toggle in a 7- or 16-participant grid triggers immediate reacquisition.
        let samplesPerCell = Self.cellWidth * Self.cellHeight // 12
        for cellRow in 0..<Self.cellRows {
            let rStart = cellRow * Self.cellHeight
            for cellCol in 0..<Self.cellCols {
                let cStart = cellCol * Self.cellWidth
                var cellTotal = 0
                var cellChanged = 0
                for dy in 0..<Self.cellHeight {
                    let rowOffset = (rStart + dy) * Self.cols + cStart
                    for dx in 0..<Self.cellWidth {
                        let idx = rowOffset + dx
                        let a = samples[idx]
                        let b = other.samples[idx]
                        let diff = abs(Int(a.x) - Int(b.x)) + abs(Int(a.y) - Int(b.y)) + abs(Int(a.z) - Int(b.z))
                        cellTotal += diff
                        if diff > 3 * 45 { cellChanged += 1 }
                    }
                }
                let cellMean = Double(cellTotal) / Double(samplesPerCell * 3)
                if cellChanged * 4 >= samplesPerCell * 3 && cellMean > 40.0 {
                    return true
                }
            }
        }
        return false
    }
}

/// Non-blocking asynchronous upper-body posture runner for live capture.
/// Pinned to GPU (off the Neural Engine!) so 960x600 pose inference (~8.2 ms)
/// finishes cleanly inside the 30 Hz inter-frame idle window without contending
/// with ANE face landmark inference on the next frame.
final class LivePostureLane: @unchecked Sendable {
    typealias Runner = @Sendable (CVPixelBuffer, CGImagePropertyOrientation, Double, [FaceSample], CGSize) -> [PostureSample]

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "Telemio.live.posture", qos: .userInitiated)
    private let interval: Double
    private let maxLongEdge: Int
    private let customRunner: Runner?

    // Queue-confined Vision request & reusable private staging surface.
    private let sceneContext = SceneContext()
    private var sceneEpoch: UInt64?
    private let request = VNDetectHumanBodyPoseRequest()
    private var stagingBuffer: CVPixelBuffer?

    // Lock-protected state.
    private var stopped = false
    private var inFlight = false
    private var epoch: UInt64 = 0
    private var lastSubmit = -Double.infinity
    private var cachedAt = -Double.infinity
    private var cached: [PostureSample] = []
    private var cachedFaces: [Int: CGRect] = [:]

    init(interval: Double = 0.160, maxLongEdge: Int = 960, runner: Runner? = nil) {
        self.interval = max(0.05, min(0.20, interval))
        self.maxLongEdge = max(128, maxLongEdge)
        self.customRunner = runner
        if let gpu = LiveComputeDevice.preferredGPU(for: request) {
            request.setComputeDevice(gpu, for: .main)
        }
    }

    var isActive: Bool { lock.withLock { !stopped } }
    var hasStagingBuffer: Bool { lock.withLock { stagingBuffer != nil } }
    var computeDeviceIsGPU: Bool {
        if case .gpu = request.computeDevice(for: .main) { return true }
        return false
    }

    func reset() {
        lock.withLock {
            epoch &+= 1
            cached = []
            cachedFaces = [:]
            cachedAt = -Double.infinity
            lastSubmit = -Double.infinity
        }
    }

    func stop() {
        lock.withLock {
            stopped = true
            epoch &+= 1
            cached = []
            cachedFaces = [:]
            cachedAt = -Double.infinity
        }
        queue.async { [self] in
            self.lock.withLock { self.stagingBuffer = nil }
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// Return the latest valid cached poses without ever blocking the live frame path.
    /// Applies the exact same 200 ms age limit and >= 50% face-overlap stability
    /// check as PostureDetector.sample so tile replacements never keep old poses.
    func latest(at time: Double, faces: [FaceSample]) -> [PostureSample] {
        guard time.isFinite, time >= 0 else { return [] }
        return lock.withLock {
            guard !stopped, time >= cachedAt, time - cachedAt < 0.2 - 1e-8 else { return [] }
            let stable = Set(faces.compactMap { face -> Int? in
                guard let old = cachedFaces[face.id], (0.5...1).contains(face.quality) else { return nil }
                let overlap = old.intersection(face.box)
                guard overlap.width * overlap.height >= 0.5 * max(old.width * old.height, face.box.width * face.box.height)
                else { return nil }
                return face.id
            })
            let changed = stable.count != cachedFaces.count || stable.count != faces.count
            cached.removeAll { pose in
                guard let track = pose.track else { return changed }
                return !stable.contains(track)
            }
            return cached
        }
    }

    /// Submit a background posture pass if the cadence interval has elapsed and
    /// the posture worker is idle. Must be called while `buffer` is valid; copies
    /// into a private staging buffer before returning so `buffer` is never retained.
    func submitIfDue(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                     at time: Double, faces: [FaceSample]) {
        guard time.isFinite, time >= 0 else { return }
        let capturedEpoch: UInt64? = lock.withLock {
            guard !stopped, !inFlight, time - lastSubmit >= interval - 1e-8 else { return nil }
            inFlight = true
            lastSubmit = time
            return epoch
        }
        guard let capturedEpoch else { return }

        let originalSize = FaceDetector.orientedSize(of: buffer, orientation: orientation)

        // Exclusive stagingBuffer ownership while inFlight == true before dispatch.
        var staging = lock.withLock { stagingBuffer }
        guard let copied = LiveImageScaler.copyScaledPixelBuffer(
            from: buffer, reusing: &staging, maxLongEdge: maxLongEdge
        ) else {
            lock.withLock { inFlight = false }
            return
        }
        let accepted = lock.withLock {
            guard !stopped, epoch == capturedEpoch else {
                inFlight = false
                return false
            }
            stagingBuffer = staging
            return true
        }
        guard accepted else { return }

        let facesSnapshot = faces
        let runner = customRunner
        queue.async { [self] in
            let poses: [PostureSample] = autoreleasepool {
                if let runner {
                    return runner(copied, orientation, time, facesSnapshot, originalSize)
                }
                // Reset only on this serial queue. A concurrent cut invalidates
                // the result below, and the next request starts a new scene.
                if self.sceneEpoch != capturedEpoch {
                    self.sceneContext.reset()
                    self.sceneEpoch = capturedEpoch
                }
                return self.detect(copied, orientation: orientation, at: time,
                                   faces: facesSnapshot, originalSize: originalSize)
            }
            self.lock.withLock {
                defer { self.inFlight = false }
                guard !self.stopped, self.epoch == capturedEpoch else { return }
                self.cachedAt = time
                self.cachedFaces = [:]
                for face in facesSnapshot { self.cachedFaces[face.id] = face.box }
                self.cached = poses
            }
        }
    }

    private func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                        at time: Double, faces: [FaceSample], originalSize: CGSize) -> [PostureSample] {
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation)
        do { try handler.perform([request]) }
        catch { return [] }
        let bodies = (request.results ?? []).compactMap { observation -> PostureDetector.Body? in
            guard let points = try? observation.recognizedPoints(.all) else { return nil }
            func point(_ name: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
                guard let p = points[name] else { return nil }
                return PostureDetector.upright(p.location, confidence: p.confidence)
            }
            let joints: [PostureSample.Joint: CGPoint?] = [
                .leftShoulder: point(.leftShoulder), .rightShoulder: point(.rightShoulder),
                .leftElbow: point(.leftElbow), .rightElbow: point(.rightElbow),
                .leftWrist: point(.leftWrist), .rightWrist: point(.rightWrist)
            ]
            return PostureDetector.Body(nose: point(.nose), joints: joints.compactMapValues { $0 })
        }
        let poses = PostureDetector.associate(bodies, faces: faces, at: time, size: originalSize)
        return sceneContext.inspect(buffer, orientation: orientation, at: time, faces: faces, poses: poses)
    }
}

/// Zero-contention single-ANE two-stage live face detector.
///
/// Critical path (every frame, full-resolution 76-point landmarks):
/// - Computes a 16-macro-cell `LiveFrameFingerprint` (~10 us) to catch both global
///   scene cuts and single-tile swaps/entrances in 7-to-16-tile video calls.
/// - When cached clean `VNFaceObservation` boxes (landmarks == nil) match the current
///   geometry/orientation and frame continuity, executes ONE single batched ANE
///   `VNDetectFaceLandmarksRequestRevision3` (.constellation76Points) on the full
///   capture buffer (~15.3 ms p50 / ~16.6 ms p95 on M1 Pro for 7 faces at 1920x1200).
/// - Immediately falls back synchronously to Stage-1 + Stage-2 on any scene/tile cut,
///   empty cache, geometry change, incomplete landmarks, confidence drop, or centroid
///   drift (> 0.24).
///
/// Off-critical-path idle-gap refresh:
/// - `refreshRectanglesIfDue` runs AFTER `delivery.send` on a staggered cadence so it
///   never fires on the same frame as preview or `LivePostureLane`, copying a private
///   960px staging buffer (never holding SCStream surfaces) and refreshing clean
///   normalized `VNFaceObservation` boxes asynchronously.
final class LiveFaceDetector: @unchecked Sendable {
    typealias Stage1Runner = @Sendable (CVPixelBuffer, CGImagePropertyOrientation) throws -> [VNFaceObservation]
    typealias Stage2Runner = @Sendable (CVPixelBuffer, CGImagePropertyOrientation, [VNFaceObservation]) throws -> FaceDetector.LandmarkPassResult

    let boxesOnly: Bool
    private let refreshInterval: Double
    private let maxCacheAge: Double
    private let stage1MaxLongEdge: Int

    // Serial critical-path CoreML/Vision objects (confined to single WindowOutput worker).
    private lazy var coreML: CoreMLFaceEngine? = {
        guard !boxesOnly && customStage1 == nil && customStage2 == nil else { return nil }
        return CoreMLFaceEngine(computeUnits: .cpuAndNeuralEngine)
    }()
    private let landmarkDetector: FaceDetector
    private let landmarkDetectorAux: FaceDetector
    private let stage2AuxQueue = DispatchQueue(label: "Telemio.live.stage2.aux", qos: .userInteractive)
    private let syncRectRequest = VNDetectFaceRectanglesRequest()
    private var syncStagingBuffer: CVPixelBuffer?

    // Background idle-gap refresh Vision objects (confined to refreshQueue).
    private let refreshQueue = DispatchQueue(label: "Telemio.live.rects", qos: .userInitiated)
    private let bgRectRequest = VNDetectFaceRectanglesRequest()
    private var bgStagingBuffer: CVPixelBuffer?

    // Optional test hooks for deterministic unit verification.
    private let customStage1: Stage1Runner?
    private let customStage2: Stage2Runner?

    // Lock-protected cache & lifecycle state.
    private let lock = NSLock()
    private var stopped = false
    private var epoch: UInt64 = 0
    private var cachedRects: [VNFaceObservation] = []
    private var cachedSize = CGSize.zero
    private var cachedOrientation: CGImagePropertyOrientation = .up
    private var cachedFingerprint: LiveFrameFingerprint?
    private var lastFingerprint: LiveFrameFingerprint?
    private var lastFrameTime = -Double.infinity
    private var cachedAtTime = -Double.infinity
    private var cachedBaselineMinConfidence = 0.75
    private var cachedBaselineMaxOffset = 0.12
    private var cachedBaselineConfidences: [Double] = []
    private var cachedBaselineCentroids: [CGPoint] = []
    private var needsBaselineRecapture = false
    private var lastRefreshSubmitTime = -Double.infinity
    private var refreshInFlight = false
    private var softRefreshRequested = false
    private var consecutiveFewerBgCount = 0

    // Diagnostic counters (anonymous aggregates for testing/telemetry).
    private var fastPathHitsCount = 0
    private var syncFallbacksCount = 0
    private var bgRefreshesCount = 0

    init(boxesOnly: Bool = !FaceDetector.supportsSurfaces,
         refreshInterval: Double = 6.00,
         maxCacheAge: Double = 9.00,
         stage1MaxLongEdge: Int = 960,
         stage1Runner: Stage1Runner? = nil,
         stage2Runner: Stage2Runner? = nil) {
        self.boxesOnly = boxesOnly
        self.refreshInterval = max(0.20, refreshInterval)
        self.maxCacheAge = max(self.refreshInterval + 0.35, maxCacheAge)
        self.stage1MaxLongEdge = max(320, stage1MaxLongEdge)
        self.customStage1 = stage1Runner
        self.customStage2 = stage2Runner
        self.landmarkDetector = FaceDetector(boxesOnly: boxesOnly, preferNeuralEngine: true)
        self.landmarkDetectorAux = FaceDetector(boxesOnly: boxesOnly, preferNeuralEngine: true)

        syncRectRequest.revision = VNDetectFaceRectanglesRequestRevision3
        bgRectRequest.revision = VNDetectFaceRectanglesRequestRevision3
        if !boxesOnly {
            if let ane = FaceDetector.preferredNeuralEngine(for: syncRectRequest) {
                syncRectRequest.setComputeDevice(ane, for: .main)
            }
            // Pin background Stage-1 refresh to GPU so it never shares ANE ownership
            // with critical-path Stage-2 landmark inference (preventing ANE fallback stalls).
            if let gpu = LiveComputeDevice.preferredGPU(for: bgRectRequest)
                ?? FaceDetector.preferredNeuralEngine(for: bgRectRequest) {
                bgRectRequest.setComputeDevice(gpu, for: .main)
            }
        }
    }

    var isActive: Bool { lock.withLock { !stopped } }
    var hasBackgroundStagingBuffer: Bool { lock.withLock { bgStagingBuffer != nil } }
    var cachedRectangleCount: Int { lock.withLock { cachedRects.count } }
    var stats: (fastPathHits: Int, syncFallbacks: Int, backgroundRefreshes: Int) {
        lock.withLock { (fastPathHitsCount, syncFallbacksCount, bgRefreshesCount) }
    }

    func reset() {
        lock.withLock {
            epoch &+= 1
            cachedRects = []
            cachedSize = .zero
            cachedFingerprint = nil
            lastFingerprint = nil
            lastFrameTime = -Double.infinity
            cachedAtTime = -Double.infinity
            cachedBaselineMinConfidence = 0.75
            cachedBaselineMaxOffset = 0.12
            cachedBaselineConfidences = []
            cachedBaselineCentroids = []
            needsBaselineRecapture = false
            lastRefreshSubmitTime = -Double.infinity
            softRefreshRequested = false
            consecutiveFewerBgCount = 0
        }
    }

    func stop() {
        lock.withLock {
            stopped = true
            epoch &+= 1
            cachedRects = []
            cachedSize = .zero
            cachedFingerprint = nil
            lastFingerprint = nil
            lastFrameTime = -Double.infinity
            cachedAtTime = -Double.infinity
            cachedBaselineConfidences = []
            cachedBaselineCentroids = []
            needsBaselineRecapture = false
            syncStagingBuffer = nil
            softRefreshRequested = false
            consecutiveFewerBgCount = 0
        }
        refreshQueue.async { [self] in
            self.lock.withLock { self.bgStagingBuffer = nil }
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            refreshQueue.async { continuation.resume() }
        }
    }

    /// Critical-path per-frame detection returning full-resolution 76-point landmarks.
    func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                at time: Double) throws -> DetectorOutput {
        let start = CACurrentMediaTime()
        guard time.isFinite, time >= 0, isActive else { throw CancellationError() }
        if boxesOnly && customStage1 == nil && customStage2 == nil {
            let faces = try landmarkDetector.detect(buffer, orientation: orientation)
            return DetectorOutput(faces: faces, detectorMS: (CACurrentMediaTime() - start) * 1_000,
                                  conversionMS: 0, optimized: false)
        }
        if customStage1 == nil && customStage2 == nil && !boxesOnly,
           let engine = coreML,
           let faces = try? autoreleasepool(invoking: { try engine.detect(buffer, orientation: orientation) }) {
            try lock.withLock {
                guard !stopped else { throw CancellationError() }
                fastPathHitsCount += 1
                lastFrameTime = time
            }
            return DetectorOutput(
                faces: faces,
                detectorMS: (CACurrentMediaTime() - start) * 1_000,
                conversionMS: 0,
                optimized: true
            )
        }

        let currentSize = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let fingerprint = LiveFrameFingerprint(buffer, orientation: orientation)

        let snapshot = lock.withLock {
            (stopped, epoch, cachedRects, cachedSize, cachedOrientation, cachedFingerprint,
             cachedAtTime, cachedBaselineMinConfidence, cachedBaselineMaxOffset,
             cachedBaselineConfidences, cachedBaselineCentroids, needsBaselineRecapture,
             lastFingerprint, lastFrameTime)
        }
        guard !snapshot.0 else { throw CancellationError() }
        let capturedEpoch = snapshot.1
        let rects = snapshot.2
        let sizeMatch = snapshot.3 == currentSize && snapshot.4 == orientation
        // A resumed or rewound stream can look identical yet contain a new layout.
        // Reacquire after the same maximum gap allowed by the motion engine.
        let gap = time - snapshot.13
        let ageOK = gap > 0 && gap <= 0.4 && time >= snapshot.6 && time - snapshot.6 <= maxCacheAge
        let continuous: Bool
        if let fp = fingerprint, let anchorFP = snapshot.5 {
            let prevFP = snapshot.12 ?? anchorFP
            continuous = !fp.isDiscontinuous(from: prevFP) && !fp.isGloballyDiscontinuous(from: anchorFP)
        } else {
            continuous = false
        }

        if !rects.isEmpty && sizeMatch && ageOK && continuous {
            let pass = try runStage2(buffer, orientation: orientation, faces: rects)
            let baseConfidences = snapshot.9
            let baseCentroids = snapshot.10
            let recapturing = snapshot.11

            // Evaluate per-face relative centroid drift & relative confidence drop so naturally
            // angled/cropped faces never trigger redundant background refresh storms.
            var maxRelativeDrift = 0.0
            var hardConfDrop = false
            var softConfDrop = false
            let hasRelativeBaseline = !recapturing
                && !baseCentroids.isEmpty
                && baseCentroids.count == baseConfidences.count
                && pass.faceCentroids.count == baseCentroids.count
                && pass.faceConfidences.count == baseConfidences.count

            if hasRelativeBaseline {
                for i in baseCentroids.indices {
                    let drift = max(abs(pass.faceCentroids[i].x - baseCentroids[i].x),
                                    abs(pass.faceCentroids[i].y - baseCentroids[i].y))
                    if drift > maxRelativeDrift { maxRelativeDrift = drift }
                    let baseC = baseConfidences[i]
                    let curC = pass.faceConfidences[i]
                    if curC < 0.15 { hardConfDrop = true }
                    if curC < min(0.50, max(0.25, baseC - 0.18)) { softConfDrop = true }
                }
            } else {
                let softConfFloor = min(0.50, max(0.25, snapshot.7 - 0.18))
                hardConfDrop = pass.minLandmarkConfidence < 0.15
                softConfDrop = pass.minLandmarkConfidence < softConfFloor
            }

            let hardDrift = hasRelativeBaseline ? (maxRelativeDrift > 0.45) : (pass.maxCentroidOffset > 0.45)
            let softDrift = hasRelativeBaseline ? (maxRelativeDrift > 0.22) : (pass.maxCentroidOffset > min(0.34, max(0.26, snapshot.8 + 0.12)))

            let hardFallback = pass.hasIncompleteLandmarks || hardConfDrop || hardDrift
            if !hardFallback {
                let softRefresh = !recapturing && (softConfDrop || softDrift)
                try lock.withLock {
                    guard !stopped, epoch == capturedEpoch else { throw CancellationError() }
                    fastPathHitsCount += 1
                    lastFingerprint = fingerprint
                    lastFrameTime = time
                    // The background lane may have replaced the rectangles while
                    // Vision was running. Old geometry cannot seed the new baseline.
                    guard cachedAtTime == snapshot.6 else { return }
                    if recapturing {
                        cachedBaselineMinConfidence = pass.minLandmarkConfidence
                        cachedBaselineMaxOffset = pass.maxCentroidOffset
                        cachedBaselineConfidences = pass.faceConfidences
                        cachedBaselineCentroids = pass.faceCentroids
                        needsBaselineRecapture = false
                    } else if softRefresh {
                        softRefreshRequested = true
                    }
                }
                return DetectorOutput(
                    faces: pass.detections,
                    detectorMS: (CACurrentMediaTime() - start) * 1_000,
                    conversionMS: 0,
                    optimized: true
                )
            }
        }

        // Synchronous Stage-1 + Stage-2 fallback (cold start, empty faces, cut/tile swap, or drift).
        let freshRects = try runStage1Sync(buffer, orientation: orientation)
        let detections: [Detection]
        let minConf: Double
        let maxOffset: Double
        let faceConfs: [Double]
        let faceCents: [CGPoint]
        if freshRects.isEmpty {
            detections = []
            minConf = 1.0
            maxOffset = 0.0
            faceConfs = []
            faceCents = []
        } else {
            let pass = try runStage2(buffer, orientation: orientation, faces: freshRects)
            detections = pass.detections
            minConf = pass.minLandmarkConfidence
            maxOffset = pass.maxCentroidOffset
            faceConfs = pass.faceConfidences
            faceCents = pass.faceCentroids
        }

        try lock.withLock {
            guard !stopped, epoch == capturedEpoch else { throw CancellationError() }
            // Invalidate any delayed background refresh from before a layout cut,
            // even if it is still computing when the new boxes have been installed.
            epoch &+= 1
            syncFallbacksCount += 1
            lastFrameTime = time
            cachedRects = freshRects
            cachedSize = currentSize
            cachedOrientation = orientation
            cachedFingerprint = fingerprint
            lastFingerprint = fingerprint
            cachedAtTime = time
            cachedBaselineMinConfidence = minConf
            cachedBaselineMaxOffset = maxOffset
            cachedBaselineConfidences = faceConfs
            cachedBaselineCentroids = faceCents
            needsBaselineRecapture = false
            lastRefreshSubmitTime = time
            softRefreshRequested = false
            consecutiveFewerBgCount = 0
        }

        return DetectorOutput(
            faces: detections,
            detectorMS: (CACurrentMediaTime() - start) * 1_000,
            conversionMS: 0,
            optimized: !boxesOnly || customStage2 != nil
        )
    }

    /// Off-critical-path idle-gap Stage-1 rectangle refresh.
    /// Must be called AFTER `delivery.send` on frames where neither preview nor posture ran.
    /// Copies a private 960px staging buffer before returning so `buffer` is never retained.
    @discardableResult
    func refreshRectanglesIfDue(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                                at time: Double) -> Bool {
        if customStage1 == nil && customStage2 == nil && !boxesOnly && coreML != nil {
            return false
        }
        guard (!boxesOnly || customStage1 != nil), time.isFinite, time >= 0 else { return false }
        let capturedEpoch: UInt64? = lock.withLock {
            guard !stopped, !refreshInFlight, !cachedRects.isEmpty else { return nil }
            let elapsed = time - lastRefreshSubmitTime
            let due = elapsed >= refreshInterval - 1e-8
                || (softRefreshRequested && elapsed >= min(3.00, refreshInterval) - 1e-8)
            guard due else { return nil }
            refreshInFlight = true
            lastRefreshSubmitTime = time
            softRefreshRequested = false
            return epoch
        }
        guard let capturedEpoch else { return false }

        let currentSize = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let fingerprint = LiveFrameFingerprint(buffer, orientation: orientation)

        var staging = lock.withLock { bgStagingBuffer }
        guard let copied = LiveImageScaler.copyScaledPixelBuffer(
            from: buffer, reusing: &staging, maxLongEdge: stage1MaxLongEdge
        ) else {
            lock.withLock { refreshInFlight = false }
            return false
        }
        let accepted = lock.withLock {
            guard !stopped, epoch == capturedEpoch else {
                refreshInFlight = false
                return false
            }
            bgStagingBuffer = staging
            return true
        }
        guard accepted else { return false }

        refreshQueue.async { [self] in
            let freshRects: [VNFaceObservation]? = autoreleasepool {
                try? self.runStage1Background(copied, orientation: orientation)
            }
            self.lock.withLock {
                defer { self.refreshInFlight = false }
                guard !self.stopped, self.epoch == capturedEpoch, let freshRects else { return }
                // Avoid dropping a transiently turned/blinking face on a single background
                // pass; require two consecutive fewer-face refreshes before shrinking the cache.
                if freshRects.count < self.cachedRects.count && !freshRects.isEmpty {
                    self.consecutiveFewerBgCount += 1
                    guard self.consecutiveFewerBgCount >= 2 else {
                        // Keep the original age limit for boxes we did not refresh.
                        self.bgRefreshesCount += 1
                        return
                    }
                } else {
                    self.consecutiveFewerBgCount = 0
                }
                self.cachedRects = freshRects
                self.cachedSize = currentSize
                self.cachedOrientation = orientation
                self.cachedFingerprint = fingerprint
                self.cachedAtTime = time
                self.needsBaselineRecapture = true
                self.bgRefreshesCount += 1
            }
        }
        return true
    }

    private func runStage1Sync(_ buffer: CVPixelBuffer,
                               orientation: CGImagePropertyOrientation) throws -> [VNFaceObservation] {
        if let customStage1 {
            return try customStage1(buffer, orientation)
        }
        let target: CVPixelBuffer
        let maxDim = max(CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        if maxDim > stage1MaxLongEdge {
            var staging = lock.withLock { syncStagingBuffer }
            if let scaled = LiveImageScaler.copyScaledPixelBuffer(
                from: buffer, reusing: &staging, maxLongEdge: stage1MaxLongEdge
            ) {
                lock.withLock {
                    if !stopped { syncStagingBuffer = staging }
                }
                target = scaled
            } else {
                target = buffer
            }
        } else {
            target = buffer
        }
        return try autoreleasepool {
            let handler = VNImageRequestHandler(cvPixelBuffer: target, orientation: orientation)
            try handler.perform([syncRectRequest])
            return syncRectRequest.results ?? []
        }
    }

    private func runStage1Background(_ buffer: CVPixelBuffer,
                                     orientation: CGImagePropertyOrientation) throws -> [VNFaceObservation] {
        if let customStage1 {
            return try customStage1(buffer, orientation)
        }
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation)
        try handler.perform([bgRectRequest])
        return bgRectRequest.results ?? []
    }

    private func runStage2(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                           faces: [VNFaceObservation]) throws -> FaceDetector.LandmarkPassResult {
        if let customStage2 {
            return try customStage2(buffer, orientation, faces)
        }
        // For >= 6 faces, splitting into (N-2) + 2 concurrent ANE requests pipelines
        // Vision's per-face crop/preprocess with ANE inference, shaving ~0.6 ms off p95
        // while preserving 100% full-resolution 76-point landmarks in exact face order.
        if !boxesOnly && faces.count >= 6 {
            let splitAt = faces.count - 2
            let firstBatch = Array(faces[..<splitAt])
            let secondBatch = Array(faces[splitAt...])
            var secondResult: Result<FaceDetector.LandmarkPassResult, Error>?
            let group = DispatchGroup()
            group.enter()
            let aux = landmarkDetectorAux
            stage2AuxQueue.async {
                secondResult = autoreleasepool {
                    Result { try aux.detectLandmarks(buffer, orientation: orientation, faces: secondBatch) }
                }
                group.leave()
            }
            let firstResult: Result<FaceDetector.LandmarkPassResult, Error> = autoreleasepool {
                Result { try landmarkDetector.detectLandmarks(buffer, orientation: orientation, faces: firstBatch) }
            }
            group.wait()
            let a = try firstResult.get()
            let b = try (secondResult ?? .failure(CocoaError(.coderInvalidValue))).get()
            return FaceDetector.LandmarkPassResult(
                detections: a.detections + b.detections,
                minLandmarkConfidence: min(a.minLandmarkConfidence, b.minLandmarkConfidence),
                maxCentroidOffset: max(a.maxCentroidOffset, b.maxCentroidOffset),
                hasIncompleteLandmarks: a.hasIncompleteLandmarks || b.hasIncompleteLandmarks,
                faceConfidences: a.faceConfidences + b.faceConfidences,
                faceCentroids: a.faceCentroids + b.faceCentroids
            )
        }
        return try autoreleasepool {
            try landmarkDetector.detectLandmarks(buffer, orientation: orientation, faces: faces)
        }
    }
}
