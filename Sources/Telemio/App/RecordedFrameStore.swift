import Compression
import CoreGraphics
import Darwin
import Foundation

/// Compact zero-reflection binary codec + LZ4 compression for anonymous per-session
/// `RecordedFrameStore` pages. Preserves every field of `AnalysisFrame` bit-for-bit
/// without `PropertyListEncoder`/Objective-C bridging overhead.
private enum FramePageCodec {
    private static let magicRaw: UInt8 = 0x54
    private static let magicLZ4: UInt8 = 0x55
    private static let jointOrder: [PostureSample.Joint] = [
        .leftShoulder, .rightShoulder, .leftElbow, .rightElbow, .leftWrist, .rightWrist
    ]
    private static let cueOrder: [SceneContext.Cue] = [
        .partial, .framing, .illumination, .background, .camera, .tile, .weak
    ]

    private struct Writer {
        var bytes: [UInt8]
        var count: Int = 0

        init(reusing buffer: inout [UInt8], minCapacity: Int) {
            if buffer.count < minCapacity {
                buffer = [UInt8](unsafeUninitializedCapacity: minCapacity) { _, c in c = minCapacity }
            }
            self.bytes = buffer
            buffer = []
        }

        mutating func finish(into buffer: inout [UInt8]) -> Int {
            let written = count
            buffer = bytes
            bytes = []
            return written
        }

        @inline(__always)
        mutating func ensure(_ needed: Int) {
            let req = count + needed
            if req > bytes.count {
                var newCap = max(bytes.count * 2, req)
                if newCap < 4096 { newCap = 4096 }
                let grown = [UInt8](unsafeUninitializedCapacity: newCap) { buf, c in
                    if count > 0 {
                        bytes.withUnsafeBytes { src in
                            _ = memcpy(buf.baseAddress!, src.baseAddress!, count)
                        }
                    }
                    c = newCap
                }
                bytes = grown
            }
        }

        @inline(__always) mutating func writeU8(_ v: UInt8) {
            ensure(1)
            bytes[count] = v
            count += 1
        }

        @inline(__always) mutating func writeU16(_ v: UInt16) {
            ensure(2)
            let le = v.littleEndian
            bytes.withUnsafeMutableBytes { dst in
                dst.storeBytes(of: le, toByteOffset: count, as: UInt16.self)
            }
            count += 2
        }

        @inline(__always) mutating func writeU32(_ v: UInt32) {
            ensure(4)
            let le = v.littleEndian
            bytes.withUnsafeMutableBytes { dst in
                dst.storeBytes(of: le, toByteOffset: count, as: UInt32.self)
            }
            count += 4
        }

        @inline(__always) mutating func writeU64(_ v: UInt64) {
            ensure(8)
            let le = v.littleEndian
            bytes.withUnsafeMutableBytes { dst in
                dst.storeBytes(of: le, toByteOffset: count, as: UInt64.self)
            }
            count += 8
        }

        @inline(__always) mutating func writeI64(_ v: Int) {
            writeU64(UInt64(bitPattern: Int64(v)))
        }

        @inline(__always) mutating func writeDouble(_ v: Double) {
            writeU64(v.bitPattern)
        }

        @inline(__always) mutating func writeBytes(_ src: UnsafeRawBufferPointer) {
            guard src.count > 0, let base = src.baseAddress else { return }
            ensure(src.count)
            bytes.withUnsafeMutableBytes { dst in
                _ = memcpy(dst.baseAddress!.advanced(by: count), base, src.count)
            }
            count += src.count
        }

        mutating func writeRect(_ r: CGRect) {
            writeDouble(Double(r.origin.x))
            writeDouble(Double(r.origin.y))
            writeDouble(Double(r.size.width))
            writeDouble(Double(r.size.height))
        }

        mutating func writeDynamics(_ d: FaceDynamics) {
            var mask: UInt16 = 0
            if d.blinkRate != nil { mask |= 1 << 0 }
            if d.blinkMS != nil { mask |= 1 << 1 }
            if d.yaw != nil { mask |= 1 << 2 }
            if d.pitch != nil { mask |= 1 << 3 }
            if d.roll != nil { mask |= 1 << 4 }
            if d.eyeAsymmetry != nil { mask |= 1 << 5 }
            if d.browAsymmetry != nil { mask |= 1 << 6 }
            if d.lipWidth != nil { mask |= 1 << 7 }
            if d.lipGap != nil { mask |= 1 << 8 }
            if d.pupilShift != nil { mask |= 1 << 9 }
            if let v = d.blinkEligible { mask |= 1 << 10; if v { mask |= 1 << 13 } }
            if let v = d.nodEligible { mask |= 1 << 11; if v { mask |= 1 << 14 } }
            if let v = d.shakeEligible { mask |= 1 << 12; if v { mask |= 1 << 15 } }
            writeU16(mask)
            if let v = d.blinkRate { writeDouble(v) }
            if let v = d.blinkMS { writeDouble(v) }
            if let v = d.yaw { writeDouble(v) }
            if let v = d.pitch { writeDouble(v) }
            if let v = d.roll { writeDouble(v) }
            if let v = d.eyeAsymmetry { writeDouble(v) }
            if let v = d.browAsymmetry { writeDouble(v) }
            if let v = d.lipWidth { writeDouble(v) }
            if let v = d.lipGap { writeDouble(v) }
            if let v = d.pupilShift { writeDouble(v) }
        }
    }

    private struct Reader {
        let base: UnsafePointer<UInt8>
        let count: Int
        var offset = 0

        @inline(__always)
        mutating func readU8() -> UInt8? {
            guard offset &+ 1 <= count else { return nil }
            let v = base[offset]
            offset &+= 1
            return v
        }

        @inline(__always)
        mutating func readU16() -> UInt16? {
            guard offset &+ 2 <= count else { return nil }
            let v = UnsafeRawPointer(base.advanced(by: offset)).loadUnaligned(as: UInt16.self)
            offset &+= 2
            return UInt16(littleEndian: v)
        }

        @inline(__always)
        mutating func readU32() -> UInt32? {
            guard offset &+ 4 <= count else { return nil }
            let v = UnsafeRawPointer(base.advanced(by: offset)).loadUnaligned(as: UInt32.self)
            offset &+= 4
            return UInt32(littleEndian: v)
        }

        @inline(__always)
        mutating func readU64() -> UInt64? {
            guard offset &+ 8 <= count else { return nil }
            let v = UnsafeRawPointer(base.advanced(by: offset)).loadUnaligned(as: UInt64.self)
            offset &+= 8
            return UInt64(littleEndian: v)
        }

        @inline(__always)
        mutating func readI64() -> Int? {
            readU64().map { Int(Int64(bitPattern: $0)) }
        }

        @inline(__always)
        mutating func readDouble() -> Double? {
            readU64().map(Double.init(bitPattern:))
        }

        @inline(__always)
        mutating func readRect() -> CGRect? {
            guard offset &+ 32 <= count else { return nil }
            let p = UnsafeRawPointer(base.advanced(by: offset))
            let x = Double(bitPattern: UInt64(littleEndian: p.loadUnaligned(fromByteOffset: 0, as: UInt64.self)))
            let y = Double(bitPattern: UInt64(littleEndian: p.loadUnaligned(fromByteOffset: 8, as: UInt64.self)))
            let w = Double(bitPattern: UInt64(littleEndian: p.loadUnaligned(fromByteOffset: 16, as: UInt64.self)))
            let h = Double(bitPattern: UInt64(littleEndian: p.loadUnaligned(fromByteOffset: 24, as: UInt64.self)))
            offset &+= 32
            return CGRect(x: x, y: y, width: w, height: h)
        }

        @inline(__always)
        mutating func readDynamics() -> FaceDynamics? {
            guard let mask = readU16() else { return nil }
            var d = FaceDynamics()
            if mask & (1 << 0) != 0 { guard let v = readDouble() else { return nil }; d.blinkRate = v }
            if mask & (1 << 1) != 0 { guard let v = readDouble() else { return nil }; d.blinkMS = v }
            if mask & (1 << 2) != 0 { guard let v = readDouble() else { return nil }; d.yaw = v }
            if mask & (1 << 3) != 0 { guard let v = readDouble() else { return nil }; d.pitch = v }
            if mask & (1 << 4) != 0 { guard let v = readDouble() else { return nil }; d.roll = v }
            if mask & (1 << 5) != 0 { guard let v = readDouble() else { return nil }; d.eyeAsymmetry = v }
            if mask & (1 << 6) != 0 { guard let v = readDouble() else { return nil }; d.browAsymmetry = v }
            if mask & (1 << 7) != 0 { guard let v = readDouble() else { return nil }; d.lipWidth = v }
            if mask & (1 << 8) != 0 { guard let v = readDouble() else { return nil }; d.lipGap = v }
            if mask & (1 << 9) != 0 { guard let v = readDouble() else { return nil }; d.pupilShift = v }
            if mask & (1 << 10) != 0 { d.blinkEligible = (mask & (1 << 13)) != 0 }
            if mask & (1 << 11) != 0 { d.nodEligible = (mask & (1 << 14)) != 0 }
            if mask & (1 << 12) != 0 { d.shakeEligible = (mask & (1 << 15)) != 0 }
            return d
        }
    }

    private static func cueByte(_ cue: SceneContext.Cue) -> UInt8 {
        switch cue {
        case .partial: return 0
        case .framing: return 1
        case .illumination: return 2
        case .background: return 3
        case .camera: return 4
        case .tile: return 5
        case .weak: return 6
        }
    }

    /// Encode `frames` directly into `outScratch` (bytes `0..<encodedLength`), avoiding
    /// per-page output allocations during `RecordedFrameStore.append`.
    static func encode(_ frames: [AnalysisFrame],
                       rawScratch: inout [UInt8],
                       outScratch: inout [UInt8],
                       lz4Scratch: inout [UInt8]) -> Int? {
        var w = Writer(reusing: &rawScratch, minCapacity: max(512, frames.count * 256))
        w.writeU32(UInt32(frames.count))
        for frame in frames {
            w.writeDouble(frame.time)
            var frameFlags: UInt8 = 0
            if frame.sourceEpoch != nil { frameFlags |= 1 << 0 }
            if !frame.poses.isEmpty { frameFlags |= 1 << 1 }
            if frame.zoomRegions != nil { frameFlags |= 1 << 2 }
            w.writeU8(frameFlags)
            if let epoch = frame.sourceEpoch { w.writeU64(epoch) }

            guard frame.faces.count <= Int(UInt16.max) else { _ = w.finish(into: &rawScratch); return nil }
            w.writeU16(UInt16(frame.faces.count))
            for face in frame.faces {
                w.writeI64(face.id)
                w.writeRect(face.box)
                w.writeDouble(face.quality)
                let pairs = face.packedLandmarkPairs
                guard pairs.count <= Int(UInt16.max) else { _ = w.finish(into: &rawScratch); return nil }
                var faceFlags: UInt8 = 0
                if !pairs.isEmpty { faceFlags |= 1 << 0 }
                if face.brow != nil { faceFlags |= 1 << 1 }
                if face.eye != nil { faceFlags |= 1 << 2 }
                if face.mouth != nil { faceFlags |= 1 << 3 }
                if face.dynamics != nil { faceFlags |= 1 << 4 }
                w.writeU8(faceFlags)
                if !pairs.isEmpty {
                    w.writeU16(UInt16(pairs.count))
                    pairs.withUnsafeBytes { raw in w.writeBytes(raw) }
                }
                if let brow = face.brow { w.writeDouble(brow) }
                if let eye = face.eye { w.writeDouble(eye) }
                if let mouth = face.mouth { w.writeDouble(mouth) }
                if let dyn = face.dynamics { w.writeDynamics(dyn) }
            }

            if !frame.poses.isEmpty {
                guard frame.poses.count <= Int(UInt16.max) else { _ = w.finish(into: &rawScratch); return nil }
                w.writeU16(UInt16(frame.poses.count))
                for pose in frame.poses {
                    w.writeDouble(pose.time)
                    var pFlags: UInt8 = 0
                    if pose.track != nil { pFlags |= 1 << 0 }
                    if pose.shoulderTilt != nil { pFlags |= 1 << 1 }
                    if pose.context != nil { pFlags |= 1 << 2 }
                    w.writeU8(pFlags)
                    if let track = pose.track { w.writeI64(track) }
                    if let tilt = pose.shoulderTilt { w.writeDouble(tilt) }
                    var ls: CGPoint?, rs: CGPoint?, le: CGPoint?, re: CGPoint?, lw: CGPoint?, rw: CGPoint?
                    var jMask: UInt8 = 0
                    for (joint, pt) in pose.joints {
                        switch joint {
                        case .leftShoulder: ls = pt; jMask |= 1 << 0
                        case .rightShoulder: rs = pt; jMask |= 1 << 1
                        case .leftElbow: le = pt; jMask |= 1 << 2
                        case .rightElbow: re = pt; jMask |= 1 << 3
                        case .leftWrist: lw = pt; jMask |= 1 << 4
                        case .rightWrist: rw = pt; jMask |= 1 << 5
                        }
                    }
                    w.writeU8(jMask)
                    if let pt = ls { w.writeDouble(Double(pt.x)); w.writeDouble(Double(pt.y)) }
                    if let pt = rs { w.writeDouble(Double(pt.x)); w.writeDouble(Double(pt.y)) }
                    if let pt = le { w.writeDouble(Double(pt.x)); w.writeDouble(Double(pt.y)) }
                    if let pt = re { w.writeDouble(Double(pt.x)); w.writeDouble(Double(pt.y)) }
                    if let pt = lw { w.writeDouble(Double(pt.x)); w.writeDouble(Double(pt.y)) }
                    if let pt = rw { w.writeDouble(Double(pt.x)); w.writeDouble(Double(pt.y)) }
                    if let cues = pose.context {
                        guard cues.count <= Int(UInt8.max) else { _ = w.finish(into: &rawScratch); return nil }
                        w.writeU8(UInt8(cues.count))
                        for c in cues { w.writeU8(cueByte(c)) }
                    }
                }
            }

            if let regions = frame.zoomRegions {
                guard regions.count <= Int(UInt16.max) else { _ = w.finish(into: &rawScratch); return nil }
                w.writeU16(UInt16(regions.count))
                for r in regions {
                    w.writeI64(r.track)
                    w.writeRect(r.box)
                    w.writeDouble(r.measuredAt)
                    if let sep = r.separateDetection {
                        w.writeU8(1)
                        w.writeI64(sep)
                    } else {
                        w.writeU8(0)
                    }
                }
            }
        }

        let rawCount = w.finish(into: &rawScratch)
        guard rawCount <= Int(UInt32.max) else { return nil }
        let neededOut = 5 + rawCount
        if outScratch.count < neededOut {
            outScratch = [UInt8](unsafeUninitializedCapacity: neededOut) { _, c in c = neededOut }
        }
        if rawCount >= 128 {
            let encScratchSize = compression_encode_scratch_buffer_size(COMPRESSION_LZ4_RAW)
            if encScratchSize > 0 && lz4Scratch.count < encScratchSize {
                lz4Scratch = [UInt8](unsafeUninitializedCapacity: encScratchSize) { _, c in c = encScratchSize }
            }
            let maxDst = rawCount - 1
            let compressedSize = outScratch.withUnsafeMutableBytes { dstRaw -> Int in
                rawScratch.withUnsafeBytes { srcRaw -> Int in
                    guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let srcBase = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return 0
                    }
                    if encScratchSize > 0 {
                        return lz4Scratch.withUnsafeMutableBytes { scratchRaw in
                            compression_encode_buffer(dstBase.advanced(by: 5), maxDst,
                                                      srcBase, rawCount,
                                                      scratchRaw.baseAddress, COMPRESSION_LZ4_RAW)
                        }
                    }
                    return compression_encode_buffer(dstBase.advanced(by: 5), maxDst,
                                                     srcBase, rawCount, nil, COMPRESSION_LZ4_RAW)
                }
            }
            if compressedSize > 0 && compressedSize < rawCount {
                outScratch.withUnsafeMutableBytes { dst in
                    dst.storeBytes(of: magicLZ4, toByteOffset: 0, as: UInt8.self)
                    dst.storeBytes(of: UInt32(rawCount).littleEndian, toByteOffset: 1, as: UInt32.self)
                }
                return 5 + compressedSize
            }
        }
        outScratch.withUnsafeMutableBytes { dst in
            dst.storeBytes(of: magicRaw, toByteOffset: 0, as: UInt8.self)
            dst.storeBytes(of: UInt32(rawCount).littleEndian, toByteOffset: 1, as: UInt32.self)
            if rawCount > 0 {
                rawScratch.withUnsafeBytes { src in
                    _ = memcpy(dst.baseAddress!.advanced(by: 5), src.baseAddress!, rawCount)
                }
            }
        }
        return 5 + rawCount
    }

    static func decode(_ bytes: [UInt8], length: Int? = nil, decodeScratch: inout [UInt8]) -> [AnalysisFrame]? {
        let totalLen = length ?? bytes.count
        guard totalLen >= 5, totalLen <= bytes.count else { return nil }
        let magic = bytes[0]
        let rawCount = Int(bytes.withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 1, as: UInt32.self))
        })
        guard rawCount >= 4, rawCount <= 64 * 1024 * 1024 else { return nil }
        if magic == magicRaw {
            guard totalLen == 5 + rawCount else { return nil }
            return bytes.withUnsafeBufferPointer { buf in
                decodePayload(buf.baseAddress!.advanced(by: 5), count: rawCount)
            }
        }
        guard magic == magicLZ4 else { return nil }
        let payloadLen = totalLen - 5
        guard payloadLen > 0 else { return nil }
        if decodeScratch.count < rawCount {
            decodeScratch = [UInt8](unsafeUninitializedCapacity: rawCount) { _, c in c = rawCount }
        }
        let written = decodeScratch.withUnsafeMutableBufferPointer { dst in
            bytes.withUnsafeBufferPointer { src in
                compression_decode_buffer(dst.baseAddress!, rawCount,
                                          src.baseAddress!.advanced(by: 5), payloadLen,
                                          nil, COMPRESSION_LZ4_RAW)
            }
        }
        guard written == rawCount else { return nil }
        return decodeScratch.withUnsafeBufferPointer { buf in
            decodePayload(buf.baseAddress!, count: rawCount)
        }
    }

    private static func decodePayload(_ base: UnsafePointer<UInt8>, count: Int) -> [AnalysisFrame]? {
        var r = Reader(base: base, count: count)
        guard let frameCountU32 = r.readU32() else { return nil }
        let frameCount = Int(frameCountU32)
        guard frameCount >= 0, frameCount <= 65_536 else { return nil }
        var frames: [AnalysisFrame] = []
        frames.reserveCapacity(frameCount)

        for _ in 0..<frameCount {
            guard let time = r.readDouble(), let frameFlags = r.readU8() else { return nil }
            var epoch: UInt64?
            if frameFlags & (1 << 0) != 0 {
                guard let e = r.readU64() else { return nil }
                epoch = e
            }
            guard let faceCountU16 = r.readU16() else { return nil }
            let faceCount = Int(faceCountU16)
            var faces: [FaceSample] = []
            faces.reserveCapacity(faceCount)
            for _ in 0..<faceCount {
                guard let id = r.readI64(), let box = r.readRect(),
                      let quality = r.readDouble(), let faceFlags = r.readU8() else { return nil }
                let packed: FaceSample.PackedLandmarks
                if faceFlags & (1 << 0) != 0 {
                    guard let ptCountU16 = r.readU16() else { return nil }
                    let ptCount = Int(ptCountU16)
                    let byteLen = ptCount * MemoryLayout<SIMD2<UInt16>>.stride
                    guard r.offset + byteLen <= r.count else { return nil }
                    let pairs = [SIMD2<UInt16>](unsafeUninitializedCapacity: ptCount) { buf, outCount in
                        memcpy(buf.baseAddress!, r.base.advanced(by: r.offset), byteLen)
                        outCount = ptCount
                    }
                    r.offset += byteLen
                    packed = FaceSample.PackedLandmarks(pairs: pairs)
                } else {
                    packed = FaceSample.PackedLandmarks(pairs: [])
                }
                var brow: Double?, eye: Double?, mouth: Double?
                var dyn: FaceDynamics?
                if faceFlags & (1 << 1) != 0 { guard let v = r.readDouble() else { return nil }; brow = v }
                if faceFlags & (1 << 2) != 0 { guard let v = r.readDouble() else { return nil }; eye = v }
                if faceFlags & (1 << 3) != 0 { guard let v = r.readDouble() else { return nil }; mouth = v }
                if faceFlags & (1 << 4) != 0 { guard let v = r.readDynamics() else { return nil }; dyn = v }
                faces.append(FaceSample(id: id, box: box, packedPoints: packed, quality: quality,
                                        brow: brow, eye: eye, mouth: mouth, dynamics: dyn))
            }

            var poses: [PostureSample] = []
            if frameFlags & (1 << 1) != 0 {
                guard let poseCountU16 = r.readU16() else { return nil }
                let poseCount = Int(poseCountU16)
                poses.reserveCapacity(poseCount)
                for _ in 0..<poseCount {
                    guard let pTime = r.readDouble(), let pFlags = r.readU8() else { return nil }
                    var track: Int?, tilt: Double?
                    if pFlags & (1 << 0) != 0 { guard let t = r.readI64() else { return nil }; track = t }
                    if pFlags & (1 << 1) != 0 { guard let s = r.readDouble() else { return nil }; tilt = s }
                    guard let jMask = r.readU8() else { return nil }
                    var joints: [PostureSample.Joint: CGPoint] = [:]
                    joints.reserveCapacity(jMask.nonzeroBitCount)
                    for (bit, joint) in jointOrder.enumerated() where jMask & (1 << bit) != 0 {
                        guard let x = r.readDouble(), let y = r.readDouble() else { return nil }
                        joints[joint] = CGPoint(x: x, y: y)
                    }
                    var context: [SceneContext.Cue]?
                    if pFlags & (1 << 2) != 0 {
                        guard let cCount = r.readU8() else { return nil }
                        var list: [SceneContext.Cue] = []
                        list.reserveCapacity(Int(cCount))
                        for _ in 0..<Int(cCount) {
                            guard let idx = r.readU8(), Int(idx) < cueOrder.count else { return nil }
                            list.append(cueOrder[Int(idx)])
                        }
                        context = list
                    }
                    poses.append(PostureSample(restoredTime: pTime, track: track, shoulderTilt: tilt,
                                               joints: joints, context: context))
                }
            }

            var zoomRegions: [ZoomRegion]?
            if frameFlags & (1 << 2) != 0 {
                guard let zCountU16 = r.readU16() else { return nil }
                let zCount = Int(zCountU16)
                var list: [ZoomRegion] = []
                list.reserveCapacity(zCount)
                for _ in 0..<zCount {
                    guard let track = r.readI64(), let box = r.readRect(),
                          let measuredAt = r.readDouble(), let hasSep = r.readU8() else { return nil }
                    var sep: Int?
                    if hasSep != 0 { guard let s = r.readI64() else { return nil }; sep = s }
                    list.append(ZoomRegion(track: track, box: box, measuredAt: measuredAt, separateDetection: sep))
                }
                zoomRegions = list
            }

            frames.append(AnalysisFrame(time: time, faces: faces, poses: poses,
                                        sourceEpoch: epoch, zoomRegions: zoomRegions))
        }
        return r.offset == r.count ? frames : nil
    }
}

/// A single ordered writer (the video reader) and concurrent playback / pose readers.
/// Byte ranges in the anonymous file are reused FIFO. The PTS index survives geometry
/// eviction, so a missing measurement never changes which video frame we step to.
final class RecordedFrameStore: @unchecked Sendable {
    private struct Page {
        let offset: Int
        let size: Int
    }

    private let lock = NSLock()
    private let pageSize: Int
    private let cacheLimit: Int
    private let byteLimit: Int
    private let frameLimit: Int
    private var times = [Double]()
    private var cuts = [Bool]()
    private var pages = [Page]()
    private var firstPage = 0
    private var tail = [AnalysisFrame]()
    private var cache: [Int: [AnalysisFrame]] = [:]
    private var recency = [Int]()
    private var lastExactIndex = -1
    private var writeScratchPool: (raw: [UInt8], out: [UInt8], lz4: [UInt8]) = ([], [], [])
    private var readScratchPool: [(raw: [UInt8], decode: [UInt8])] = []
    private static let maxPooledScratchBytes = 256 * 1024
    private var file: UnsafeMutablePointer<FILE>?
    private var writeOffset = 0
    private var highWater = 0
    private var unavailable = false
    private var truncated = false
    private var closed = false

    init(pageSize: Int = 32, cacheLimit: Int = 16, byteLimit: Int = 512 << 20,
         frameLimit: Int = 2_000_000) {
        self.pageSize = max(1, pageSize)
        self.cacheLimit = max(1, cacheLimit)
        self.byteLimit = max(0, byteLimit)
        self.frameLimit = max(0, frameLimit)
    }

    deinit { close() }

    var count: Int { lock.withLock { times.count } }
    var residentCount: Int { lock.withLock { cache.values.reduce(tail.count) { $0 + $1.count } } }
    var bytes: Int { lock.withLock { highWater } }
    var indexTruncated: Bool { lock.withLock { truncated } }
    var limited: Bool { lock.withLock { unavailable || truncated || firstPage > 0 } }

    func close() {
        lock.withLock {
            closed = true
            if let file { fclose(file) }
            file = nil
            times = []
            cuts = []
            pages = []
            cache = [:]
            recency = []
            lastExactIndex = -1
            writeScratchPool = ([], [], [])
            readScratchPool = []
            tail = []
            highWater = 0
        }
    }

    // tmpfile unlinks the directory entry before returning. Verify that invariant
    // before writing anything. There is no pathname to back up or clean after a crash.
    private func openFile() -> UnsafeMutablePointer<FILE>? {
        guard let output = tmpfile() else { return nil }
        let fd = fileno(output)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_nlink == 0,
              fchmod(fd, S_IRUSR | S_IWUSR) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            fclose(output)
            return nil
        }
        return output
    }

    /// Called under the lock, after serialization on the writer. On I/O failure
    /// retain a bounded in-memory working set and keep indexing real timestamps.
    private func store(_ buffer: [UInt8], count dataCount: Int?) -> Page {
        let absent = Page(offset: 0, size: 0)
        guard let dataCount, dataCount > 0, dataCount <= byteLimit else {
            unavailable = true
            return absent
        }
        if file == nil { file = openFile() }
        guard let file else { unavailable = true; return absent }
        if dataCount > byteLimit - writeOffset {
            // A large page can force a second wrap while a suffix of the
            // previous lap still exists. Retire that suffix first so nothing
            // can hide an overwritten range at offset zero.
            while firstPage < pages.count {
                let old = pages[firstPage]
                if old.size > 0 && old.offset < writeOffset { break }
                firstPage += 1
            }
            writeOffset = 0
        }
        let end = writeOffset + dataCount
        while firstPage < pages.count {
            let old = pages[firstPage]
            if old.size > 0 && (old.offset >= end || old.offset + old.size <= writeOffset) { break }
            firstPage += 1
        }
        let written = buffer.withUnsafeBytes {
            pwrite(fileno(file), $0.baseAddress, dataCount, off_t(writeOffset))
        }
        highWater = max(highWater, writeOffset + max(0, written))
        guard written == dataCount else { unavailable = true; return absent }
        let page = Page(offset: writeOffset, size: dataCount)
        writeOffset = end
        return page
    }

    @inline(__always)
    private func touchRecency(_ page: Int) {
        if recency.last == page { return }
        if let idx = recency.firstIndex(of: page) {
            recency.remove(at: idx)
        }
        recency.append(page)
    }

    private func remember(_ frames: [AnalysisFrame], at page: Int) {
        cache[page] = frames
        touchRecency(page)
        if recency.count > cacheLimit { cache[recency.removeFirst()] = nil }
    }

    /// Must be called under `lock`.
    private func checkoutReadScratch(minRawSize: Int) -> (raw: [UInt8], decode: [UInt8]) {
        var pair: (raw: [UInt8], decode: [UInt8])
        if !readScratchPool.isEmpty {
            pair = readScratchPool.removeLast()
        } else {
            pair = ([], [])
        }
        if pair.raw.count < minRawSize {
            pair.raw = [UInt8](unsafeUninitializedCapacity: minRawSize) { _, c in c = minRawSize }
        }
        return pair
    }

    /// Must be called under `lock`.
    private func returnReadScratch(_ pair: (raw: [UInt8], decode: [UInt8])) {
        guard !closed, readScratchPool.count < 2 else { return }
        let raw = pair.raw.count <= Self.maxPooledScratchBytes ? pair.raw : []
        let dec = pair.decode.count <= Self.maxPooledScratchBytes ? pair.decode : []
        readScratchPool.append((raw, dec))
    }

    func append(_ frames: [AnalysisFrame], cuts cutTimes: [Double] = []) {
        guard !frames.isEmpty else { return }
        let sceneChanges: Set<Double>? = cutTimes.isEmpty ? nil : Set(cutTimes)
        var rawScratch: [UInt8] = []
        var outScratch: [UInt8] = []
        var lz4Scratch: [UInt8] = []
        var hasCheckedOut = false
        var cursor = 0
        let total = frames.count
        while cursor < total {
            let full: [AnalysisFrame]? = lock.withLock {
                guard !closed else { cursor = total; return nil }
                while cursor < total {
                    let frame = frames[cursor]
                    cursor += 1
                    guard frame.time.isFinite && frame.time >= 0 else { continue }
                    guard times.last.map({ frame.time > $0 }) ?? true else { continue }
                    guard times.count < frameLimit else { truncated = true; continue }
                    times.append(frame.time)
                    cuts.append(sceneChanges?.contains(frame.time) ?? false)
                    tail.append(frame)
                    if tail.count == pageSize {
                        if !hasCheckedOut {
                            rawScratch = writeScratchPool.raw
                            outScratch = writeScratchPool.out
                            lz4Scratch = writeScratchPool.lz4
                            writeScratchPool = ([], [], [])
                            hasCheckedOut = true
                        }
                        return tail
                    }
                }
                return nil
            }
            guard let full else { break }
            let encodedCount = FramePageCodec.encode(full, rawScratch: &rawScratch,
                                                     outScratch: &outScratch, lz4Scratch: &lz4Scratch)
            lock.withLock {
                guard !closed else { return }
                remember(full, at: pages.count)
                let page = store(outScratch, count: encodedCount)
                pages.append(page)
                tail = []
                if cursor >= total && hasCheckedOut {
                    writeScratchPool = (
                        rawScratch.count <= Self.maxPooledScratchBytes ? rawScratch : [],
                        outScratch.count <= Self.maxPooledScratchBytes ? outScratch : [],
                        lz4Scratch
                    )
                    rawScratch = []
                    outScratch = []
                    lz4Scratch = []
                    hasCheckedOut = false
                }
            }
        }
        if hasCheckedOut {
            lock.withLock {
                if !closed {
                    writeScratchPool = (
                        rawScratch.count <= Self.maxPooledScratchBytes ? rawScratch : [],
                        outScratch.count <= Self.maxPooledScratchBytes ? outScratch : [],
                        lz4Scratch
                    )
                }
            }
        }
    }

    /// Must be called under `lock`. Performs `pread` for an uncached page into a pooled scratch buffer.
    private func preadPageLocked(_ index: Int) -> (raw: [UInt8], rawLen: Int, decode: [UInt8], expectedPTS: Double)? {
        guard index >= firstPage, pages.indices.contains(index), let file else { return nil }
        let page = pages[index]
        guard page.size > 0 else { return nil }
        let expectedPTS = times[index * pageSize]
        var scratch = checkoutReadScratch(minRawSize: page.size)
        let readCount = scratch.raw.withUnsafeMutableBytes { ptr in
            pread(fileno(file), ptr.baseAddress, page.size, off_t(page.offset))
        }
        if readCount == page.size {
            return (scratch.raw, page.size, scratch.decode, expectedPTS)
        }
        unavailable = true
        returnReadScratch(scratch)
        return nil
    }

    private func decodeAndCache(index: Int, raw: [UInt8], rawLen: Int,
                                decodeScratch: consuming [UInt8],
                                expectedPTS: Double) -> [AnalysisFrame]? {
        var dec = decodeScratch
        guard let frames = FramePageCodec.decode(raw, length: rawLen, decodeScratch: &dec),
              frames.count == pageSize, frames.first?.time == expectedPTS else {
            lock.withLock {
                unavailable = true
                returnReadScratch((raw, dec))
            }
            return nil
        }
        lock.withLock {
            if !closed { remember(frames, at: index) }
            returnReadScratch((raw, dec))
        }
        return frames
    }

    private func read(_ index: Int) -> [AnalysisFrame]? {
        var pending: (raw: [UInt8], rawLen: Int, decode: [UInt8], expectedPTS: Double)?
        let hit: [AnalysisFrame]? = lock.withLock {
            guard !closed else { return nil }
            if index == pages.count { return tail }
            if let frames = cache[index] {
                touchRecency(index)
                return frames
            }
            pending = preadPageLocked(index)
            return nil
        }
        if let hit { return hit }
        guard let p = pending else { return nil }
        return decodeAndCache(index: index, raw: p.raw, rawLen: p.rawLen,
                              decodeScratch: p.decode, expectedPTS: p.expectedPTS)
    }

    @inline(__always)
    private func upperBound(_ time: Double) -> Int {
        var low = 0, high = times.count
        while low < high {
            let middle = low &+ (high &- low) >> 1
            if times[middle] <= time { low = middle &+ 1 } else { high = middle }
        }
        return low
    }

    func pastEnd(at time: Double) -> Int { lock.withLock { upperBound(time) } }

    func timestamp(_ index: Int) -> Double? {
        lock.withLock { times.indices.contains(index) ? times[index] : nil }
    }

    func exact(at time: Double) -> (frame: AnalysisFrame, cut: Bool)? {
        var miss: (pageIndex: Int, slot: Int, cut: Bool,
                   raw: [UInt8], rawLen: Int, decode: [UInt8], expectedPTS: Double)?
        let hit: (frame: AnalysisFrame, cut: Bool)? = lock.withLock {
            guard !closed else { return nil }
            let n = times.count
            guard n > 0 else { return nil }
            let index: Int
            let nextIdx = lastExactIndex &+ 1
            if nextIdx >= 0 && nextIdx < n && times[nextIdx] == time {
                index = nextIdx
            } else if lastExactIndex >= 0 && lastExactIndex < n && times[lastExactIndex] == time {
                index = lastExactIndex
            } else {
                let candidate = upperBound(time) &- 1
                guard candidate >= 0 && candidate < n && times[candidate] == time else { return nil }
                index = candidate
            }
            lastExactIndex = index
            let cut = cuts[index]
            let pageIdx = index / pageSize
            let slot = index % pageSize
            if pageIdx == pages.count {
                guard slot < tail.count else { return nil }
                return (tail[slot], cut)
            }
            if let frames = cache[pageIdx] {
                touchRecency(pageIdx)
                guard slot < frames.count else { return nil }
                return (frames[slot], cut)
            }
            if let p = preadPageLocked(pageIdx) {
                miss = (pageIdx, slot, cut, p.raw, p.rawLen, p.decode, p.expectedPTS)
            }
            return nil
        }
        if let hit { return hit }
        guard let m = miss else { return nil }
        guard let frames = decodeAndCache(index: m.pageIndex, raw: m.raw, rawLen: m.rawLen,
                                          decodeScratch: m.decode, expectedPTS: m.expectedPTS) else {
            return nil
        }
        return (frames[m.slot], m.cut)
    }

    /// Walk backwards and stop at the first unavailable page. Never fill a
    /// missing current sample with a plausible-looking older observation.
    func nearby(at time: Double, seconds: Double = 3, maxFrames: Int = 512, maxAge: Double = 0.35) -> [AnalysisFrame] {
        guard time.isFinite, seconds > 0, maxFrames > 0 else { return [] }
        var chunks: [(frames: [AnalysisFrame], start: Int, end: Int)] = []
        var totalCount = 0
        var remainingEnd = 0
        var lowerBound = 0
        lock.withLock {
            guard !closed else { return }
            let endIdx = upperBound(time)
            guard endIdx > 0, time - times[endIdx &- 1] < maxAge,
                  !truncated || time <= times[endIdx &- 1] || endIdx < times.count else { return }
            lowerBound = max(upperBound(time - seconds), endIdx &- maxFrames)
            guard lowerBound < endIdx else { return }
            let maxPages = ((endIdx &- 1) / pageSize) &- (lowerBound / pageSize) &+ 1
            chunks.reserveCapacity(maxPages)
            var end = endIdx
            while end > lowerBound {
                let page = (end &- 1) / pageSize
                let offset = page &* pageSize
                let start = max(offset, lowerBound)
                let frames: [AnalysisFrame]
                if page == pages.count {
                    frames = tail
                } else if let cached = cache[page] {
                    touchRecency(page)
                    frames = cached
                } else {
                    remainingEnd = end
                    return
                }
                guard end &- offset <= frames.count else { return }
                let lo = start &- offset
                let hi = end &- offset
                chunks.append((frames, lo, hi))
                totalCount &+= (hi &- lo)
                end = start
            }
        }
        var end = remainingEnd
        while end > lowerBound {
            let page = (end &- 1) / pageSize
            let offset = page &* pageSize
            let start = max(offset, lowerBound)
            guard let frames = read(page), end &- offset <= frames.count else { break }
            let lo = start &- offset
            let hi = end &- offset
            chunks.append((frames, lo, hi))
            totalCount &+= (hi &- lo)
            end = start
        }
        guard totalCount > 0 else { return [] }
        if chunks.count == 1 && chunks[0].start == 0 && chunks[0].end == chunks[0].frames.count {
            return chunks[0].frames
        }
        var result: [AnalysisFrame] = []
        result.reserveCapacity(totalCount)
        var ci = chunks.count &- 1
        while ci >= 0 {
            let c = chunks[ci]
            result.append(contentsOf: c.frames[c.start..<c.end])
            ci &-= 1
        }
        return result
    }
}
