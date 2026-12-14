import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import ImageIO
import Metal
import simd

/// On-device CoreML + Metal face detection & batched 478-point landmark engine.
///
/// Combines:
/// 1. Zero-copy Metal NV12 (420v/420f) and 32BGRA compute preprocessing supporting
///    all 8 EXIF orientations directly in hardware texture sampling.
/// 2. OpenCV YuNet (MIT, 640x384 FP16) for full-frame multi-face localization.
/// 3. MediaPipe FaceLandmarker V2 (Apache-2.0, batched B=1/2/4/8 FP16) producing
///    478 3D facial + iris landmarks in a single neural network dispatch per frame.
/// 4. 33-point weighted Horn/Kabsch Procrustes 3D alignment against the canonical
///    skull mesh for expression-invariant yaw, pitch, and roll estimation.
///
/// Compiled `.mlmodelc` weights are loaded once per `MLComputeUnits` and shared
/// across concurrent workers; each worker holds only lightweight per-thread Metal
/// buffers (~4.4 MiB). Falls back transparently to Apple Vision if models or Metal
/// are unavailable.
final class CoreMLFaceEngine: @unchecked Sendable {
    static let detectorWidth = 640
    static let detectorHeight = 384
    static let landmarkSize = 256

    // MARK: - Shared Resources (Device, Compiled Metal Shaders, Cached MLModels)

    private final class SharedResources: @unchecked Sendable {
        let device: MTLDevice
        let nv12YuNetPipeline: MTLComputePipelineState
        let nv12CropPipeline: MTLComputePipelineState
        let bgraYuNetPipeline: MTLComputePipelineState
        let bgraCropPipeline: MTLComputePipelineState
        let detectorURL: URL
        let landmarksURL: URL

        private let lock = NSLock()
        private var models: [Int: (detector: MLModel, landmarks: MLModel)] = [:]

        init?() {
            if ProcessInfo.processInfo.environment["TELEMIO_DISABLE_COREML"] == "1" {
                return nil
            }
            guard let urls = CoreMLFaceEngine.locateModels(),
                  let device = MTLCreateSystemDefaultDevice(),
                  let library = try? device.makeLibrary(source: Self.metalSource, options: nil),
                  let f1 = library.makeFunction(name: "nv12_to_yunet_bgr"),
                  let f2 = library.makeFunction(name: "nv12_crop_faces_rgb"),
                  let f3 = library.makeFunction(name: "bgra_to_yunet_bgr"),
                  let f4 = library.makeFunction(name: "bgra_crop_faces_rgb"),
                  let p1 = try? device.makeComputePipelineState(function: f1),
                  let p2 = try? device.makeComputePipelineState(function: f2),
                  let p3 = try? device.makeComputePipelineState(function: f3),
                  let p4 = try? device.makeComputePipelineState(function: f4) else {
                return nil
            }
            self.device = device
            self.nv12YuNetPipeline = p1
            self.nv12CropPipeline = p2
            self.bgraYuNetPipeline = p3
            self.bgraCropPipeline = p4
            self.detectorURL = urls.detector
            self.landmarksURL = urls.landmarks
        }

        func loadModels(computeUnits: MLComputeUnits) throws -> (detector: MLModel, landmarks: MLModel) {
            let key = computeUnits.rawValue
            if let existing = lock.withLock({ models[key] }) {
                return existing
            }
            let cfg = MLModelConfiguration()
            cfg.computeUnits = computeUnits
            let det = try MLModel(contentsOf: detectorURL, configuration: cfg)
            let lm = try MLModel(contentsOf: landmarksURL, configuration: cfg)
            return lock.withLock {
                if let existing = models[key] { return existing }
                let pair = (det, lm)
                models[key] = pair
                return pair
            }
        }

        private static let metalSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct CropParams {
            float cx, cy, side, cosA, sinA;
            uint orientation;
            uint isFullRange;
            uint pad;
        };

        struct YuNetParams {
            uint dstW, dstH;
            uint orientation;
            uint isFullRange;
        };

        // Maps upright normalized coordinates (top-left origin) to raw texture UV,
        // matching SceneCuts.rawPosition across all 8 CGImagePropertyOrientation values.
        inline float2 orientUV(float2 uv, uint orientation) {
            switch (orientation) {
                case 2: return float2(1.0f - uv.x, uv.y);          // upMirrored
                case 3: return float2(1.0f - uv.x, 1.0f - uv.y);   // down
                case 4: return float2(uv.x, 1.0f - uv.y);          // downMirrored
                case 5: return float2(uv.y, uv.x);                 // leftMirrored
                case 6: return float2(uv.y, 1.0f - uv.x);          // right
                case 7: return float2(1.0f - uv.y, 1.0f - uv.x);   // rightMirrored
                case 8: return float2(1.0f - uv.y, uv.x);          // left
                default: return uv;                                // up (1)
            }
        }

        inline float3 sampleNV12_RGB(texture2d<float, access::sample> yTex,
                                     texture2d<float, access::sample> uvTex,
                                     sampler s, float2 uv, uint isFullRange) {
            float y = yTex.sample(s, uv).r;
            float2 cbcr = uvTex.sample(s, uv).rg;
            float yv = isFullRange != 0 ? y : (max(0.0f, y - (16.0f / 255.0f)) * (255.0f / 219.0f));
            float cb = cbcr.x - 0.5f;
            float cr = cbcr.y - 0.5f;
            return float3(clamp(yv + 1.5748f * cr, 0.0f, 1.0f),
                          clamp(yv - 0.1873f * cb - 0.4681f * cr, 0.0f, 1.0f),
                          clamp(yv + 1.8556f * cb, 0.0f, 1.0f));
        }

        kernel void nv12_to_yunet_bgr(
            texture2d<float, access::sample> yTex [[texture(0)]],
            texture2d<float, access::sample> uvTex [[texture(1)]],
            device half *outBuf [[buffer(0)]],
            constant YuNetParams &params [[buffer(1)]],
            uint2 gid [[thread_position_in_grid]])
        {
            if (gid.x >= params.dstW || gid.y >= params.dstH) return;
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 uprightUV = (float2(gid) + 0.5f) / float2(params.dstW, params.dstH);
            float2 rawUV = orientUV(uprightUV, params.orientation);
            float3 rgb = sampleNV12_RGB(yTex, uvTex, s, rawUV, params.isFullRange) * 255.0f;
            uint plane = params.dstW * params.dstH;
            uint idx = gid.y * params.dstW + gid.x;
            outBuf[idx] = half(rgb.b);
            outBuf[plane + idx] = half(rgb.g);
            outBuf[2 * plane + idx] = half(rgb.r);
        }

        kernel void bgra_to_yunet_bgr(
            texture2d<float, access::sample> bgraTex [[texture(0)]],
            device half *outBuf [[buffer(0)]],
            constant YuNetParams &params [[buffer(1)]],
            uint2 gid [[thread_position_in_grid]])
        {
            if (gid.x >= params.dstW || gid.y >= params.dstH) return;
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 uprightUV = (float2(gid) + 0.5f) / float2(params.dstW, params.dstH);
            float2 rawUV = orientUV(uprightUV, params.orientation);
            float3 rgb = bgraTex.sample(s, rawUV).rgb * 255.0f;
            uint plane = params.dstW * params.dstH;
            uint idx = gid.y * params.dstW + gid.x;
            outBuf[idx] = half(rgb.b);
            outBuf[plane + idx] = half(rgb.g);
            outBuf[2 * plane + idx] = half(rgb.r);
        }

        kernel void nv12_crop_faces_rgb(
            texture2d<float, access::sample> yTex [[texture(0)]],
            texture2d<float, access::sample> uvTex [[texture(1)]],
            device half *outBuf [[buffer(0)]],
            constant CropParams *crops [[buffer(1)]],
            constant uint &faceCount [[buffer(2)]],
            constant float2 &orientedSize [[buffer(3)]],
            uint3 gid [[thread_position_in_grid]])
        {
            uint b = gid.z;
            if (gid.x >= 256 || gid.y >= 256 || b >= faceCount) return;
            CropParams c = crops[b];
            float nx = (float(gid.x) + 0.5f) / 256.0f - 0.5f;
            float ny = (float(gid.y) + 0.5f) / 256.0f - 0.5f;
            float dx = (nx * c.cosA - ny * c.sinA) * c.side;
            float dy = (nx * c.sinA + ny * c.cosA) * c.side;
            float2 uprightUV = float2(c.cx + dx, c.cy + dy) / orientedSize;
            float3 rgb = float3(0.0f);
            if (uprightUV.x >= 0.0f && uprightUV.x <= 1.0f && uprightUV.y >= 0.0f && uprightUV.y <= 1.0f) {
                constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
                rgb = sampleNV12_RGB(yTex, uvTex, s, orientUV(uprightUV, c.orientation), c.isFullRange);
            }
            uint plane = 256 * 256;
            uint base = b * 3 * plane;
            uint idx = gid.y * 256 + gid.x;
            outBuf[base + idx] = half(rgb.r);
            outBuf[base + plane + idx] = half(rgb.g);
            outBuf[base + 2 * plane + idx] = half(rgb.b);
        }

        kernel void bgra_crop_faces_rgb(
            texture2d<float, access::sample> bgraTex [[texture(0)]],
            device half *outBuf [[buffer(0)]],
            constant CropParams *crops [[buffer(1)]],
            constant uint &faceCount [[buffer(2)]],
            constant float2 &orientedSize [[buffer(3)]],
            uint3 gid [[thread_position_in_grid]])
        {
            uint b = gid.z;
            if (gid.x >= 256 || gid.y >= 256 || b >= faceCount) return;
            CropParams c = crops[b];
            float nx = (float(gid.x) + 0.5f) / 256.0f - 0.5f;
            float ny = (float(gid.y) + 0.5f) / 256.0f - 0.5f;
            float dx = (nx * c.cosA - ny * c.sinA) * c.side;
            float dy = (nx * c.sinA + ny * c.cosA) * c.side;
            float2 uprightUV = float2(c.cx + dx, c.cy + dy) / orientedSize;
            float3 rgb = float3(0.0f);
            if (uprightUV.x >= 0.0f && uprightUV.x <= 1.0f && uprightUV.y >= 0.0f && uprightUV.y <= 1.0f) {
                constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
                rgb = bgraTex.sample(s, orientUV(uprightUV, c.orientation)).rgb;
            }
            uint plane = 256 * 256;
            uint base = b * 3 * plane;
            uint idx = gid.y * 256 + gid.x;
            outBuf[base + idx] = half(rgb.r);
            outBuf[base + plane + idx] = half(rgb.g);
            outBuf[base + 2 * plane + idx] = half(rgb.b);
        }
        """
    }

    private static let sharedResources: SharedResources? = SharedResources()

    /// True when Metal and both compiled CoreML models are present on disk.
    static var isAvailable: Bool { sharedResources != nil }

    static func locateModels() -> (detector: URL, landmarks: URL)? {
        let fm = FileManager.default
        let detName = "TelemioFaceDetector.mlmodelc"
        let lmName = "TelemioFaceLandmarks.mlmodelc"
        func checkDir(_ dir: URL) -> (URL, URL)? {
            let d = dir.appendingPathComponent(detName)
            let l = dir.appendingPathComponent(lmName)
            var isDirD: ObjCBool = false, isDirL: ObjCBool = false
            if fm.fileExists(atPath: d.path, isDirectory: &isDirD), isDirD.boolValue,
               fm.fileExists(atPath: l.path, isDirectory: &isDirL), isDirL.boolValue {
                return (d, l)
            }
            return nil
        }

        if let envDir = ProcessInfo.processInfo.environment["TELEMIO_MODELS_DIR"], !envDir.isEmpty,
           let found = checkDir(URL(fileURLWithPath: envDir, isDirectory: true)) {
            return found
        }
        if let res = Bundle.main.resourceURL {
            if let found = checkDir(res) { return found }
            if let found = checkDir(res.appendingPathComponent("Models", isDirectory: true)) { return found }
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        if let found = checkDir(cwd.appendingPathComponent("Assets/Models", isDirectory: true)) {
            return found
        }
        // Walk upward from the executable and main bundle (supports `swift test` and `.build/release/Telemio`
        // invoked from arbitrary working directories without embedding local source paths).
        var roots = [Bundle.main.bundleURL]
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            roots.append(URL(fileURLWithPath: arg0).resolvingSymlinksInPath().deletingLastPathComponent())
        }
        for start in roots {
            var cur = start.standardizedFileURL
            for _ in 0..<8 {
                if let found = checkDir(cur.appendingPathComponent("Assets/Models", isDirectory: true)) {
                    return found
                }
                let parent = cur.deletingLastPathComponent()
                if parent.path == cur.path { break }
                cur = parent
            }
        }
        return nil
    }

    static func computeUnits(for preference: FaceDetector.ComputePreference) -> MLComputeUnits {
        switch preference {
        case .neuralEngine: return .cpuAndNeuralEngine
        case .gpu: return .cpuAndGPU
        case .cpu: return .cpuOnly
        case .automatic: return .cpuAndNeuralEngine
        }
    }

    // MARK: - Per-Worker GPU & CoreML Buffers (Confinement: Single Thread / Serial Queue)

    private struct YuNetParams {
        var dstW: UInt32
        var dstH: UInt32
        var orientation: UInt32
        var isFullRange: UInt32
    }

    private struct CropParams {
        var cx: Float
        var cy: Float
        var side: Float
        var cosA: Float
        var sinA: Float
        var orientation: UInt32
        var isFullRange: UInt32
        var pad: UInt32 = 0
    }

    struct RawFace {
        let score: Float
        let x: Float
        let y: Float
        let w: Float
        let h: Float
        let eyeLX: Float
        let eyeLY: Float
        let eyeRX: Float
        let eyeRY: Float
    }

    private struct Anchor {
        let col: Float
        let row: Float
        let stride: Float
    }

    private static let anchors: [Anchor] = {
        var result: [Anchor] = []
        result.reserveCapacity(5040)
        for stride in [8, 16, 32] {
            let rows = detectorHeight / stride
            let cols = detectorWidth / stride
            for r in 0..<rows {
                for c in 0..<cols {
                    result.append(Anchor(col: Float(c), row: Float(r), stride: Float(stride)))
                }
            }
        }
        return result
    }()

    // MediaPipe FaceMesh -> Telemio semantic contours.
    private static let leftEyeIndices = [33, 246, 161, 160, 159, 158, 157, 173, 133, 155, 154, 153, 145, 144, 163, 7]
    private static let rightEyeIndices = [362, 398, 384, 385, 386, 387, 388, 466, 263, 249, 390, 373, 374, 380, 381, 382]
    private static let leftBrowIndices = [70, 63, 105, 66, 107, 55, 65, 52, 53, 46]
    private static let rightBrowIndices = [300, 293, 334, 296, 336, 285, 295, 282, 283, 276]
    private static let innerLipsIndices = [78, 191, 80, 81, 82, 13, 312, 311, 310, 415, 308, 324, 318, 402, 317, 14, 87, 178, 88, 95]
    private static let outerLipsIndices = [61, 185, 40, 39, 37, 0, 267, 269, 270, 409, 291, 375, 321, 405, 314, 17, 84, 181, 91, 146]
    private static let leftPupilIndex = 468
    private static let rightPupilIndex = 473

    // 76-point semantic display constellation (matches Vision's 76-point replay density).
    private static let constellation76: [Int] = [
        // 17 jawline / face contour points
        234, 93, 132, 58, 172, 136, 150, 149, 152, 378, 379, 365, 397, 288, 361, 323, 454,
        // 6 left eyebrow + 6 right eyebrow
        70, 63, 105, 66, 107, 52,
        336, 296, 334, 293, 300, 282,
        // 8 left eye + 8 right eye
        33, 160, 159, 158, 133, 153, 145, 144,
        362, 385, 386, 387, 263, 373, 374, 380,
        // 9 nose bridge & tip
        168, 6, 197, 195, 5, 4, 1, 98, 327,
        // 12 outer lips + 8 inner lips + 2 pupils
        61, 40, 37, 0, 267, 270, 291, 321, 314, 17, 84, 91,
        78, 81, 13, 311, 308, 402, 14, 178,
        468, 473
    ]

    // 33 official MediaPipe FaceGeometry Procrustes canonical rigid skull landmarks:
    // (landmark index, canonical 3D point (+X right, +Y up, +Z toward viewer), Procrustes weight).
    static let canonicalProcrustes: [(index: Int, point: SIMD3<Double>, weight: Double)] = {
        let raw: [(Int, SIMD3<Double>, Double)] = [
            (  4, SIMD3( 0.00000, -0.46317,  7.58658), 0.070910),
            (  6, SIMD3( 0.00000,  2.47325,  5.78863), 0.032100),
            ( 10, SIMD3( 0.00000,  8.26178,  4.48153), 0.008447),
            ( 33, SIMD3(-4.44586,  2.66399,  3.17342), 0.058724),
            ( 54, SIMD3(-6.27933,  6.61543,  1.42585), 0.007667),
            ( 67, SIMD3(-3.52396,  8.00598,  3.72916), 0.009078),
            (117, SIMD3(-5.25866,  0.94581,  2.97431), 0.009792),
            (119, SIMD3(-3.30068,  0.86164,  3.87278), 0.014565),
            (121, SIMD3(-1.82073,  1.46795,  4.22412), 0.018591),
            (127, SIMD3(-7.74309,  2.36500, -2.00517), 0.005198),
            (129, SIMD3(-1.78579, -0.97828,  4.85047), 0.120625),
            (132, SIMD3(-7.27090, -2.89092, -2.25245), 0.005560),
            (133, SIMD3(-1.85643,  2.58524,  3.75790), 0.053286),
            (136, SIMD3(-5.08528, -7.17859,  0.71471), 0.066890),
            (143, SIMD3(-6.40757,  2.23602,  1.56084), 0.014817),
            (147, SIMD3(-6.23488, -1.94443,  1.66354), 0.014263),
            (198, SIMD3(-1.24681,  0.23030,  5.68104), 0.025462),
            (205, SIMD3(-3.83293, -1.53733,  4.13773), 0.047252),
            (263, SIMD3( 4.44586,  2.66399,  3.17342), 0.058724),
            (284, SIMD3( 6.27933,  6.61543,  1.42585), 0.007667),
            (297, SIMD3( 3.52396,  8.00598,  3.72916), 0.009078),
            (346, SIMD3( 5.25866,  0.94581,  2.97431), 0.009792),
            (348, SIMD3( 3.30068,  0.86164,  3.87278), 0.014565),
            (350, SIMD3( 1.82073,  1.46795,  4.22412), 0.018591),
            (356, SIMD3( 7.74309,  2.36500, -2.00517), 0.005198),
            (358, SIMD3( 1.78579, -0.97828,  4.85047), 0.120625),
            (361, SIMD3( 7.27090, -2.89092, -2.25245), 0.005560),
            (362, SIMD3( 1.85643,  2.58524,  3.75790), 0.053286),
            (365, SIMD3( 5.08528, -7.17859,  0.71471), 0.066890),
            (372, SIMD3( 6.40757,  2.23602,  1.56084), 0.014817),
            (376, SIMD3( 6.23488, -1.94443,  1.66354), 0.014263),
            (420, SIMD3( 1.24681,  0.23030,  5.68104), 0.025462),
            (425, SIMD3( 3.83293, -1.53733,  4.13773), 0.047252),
        ]
        let weightSum = raw.reduce(0.0) { $0 + $1.2 }
        let mean = raw.reduce(SIMD3<Double>.zero) { $0 + $1.1 * $1.2 } / weightSum
        return raw.map { ($0.0, $0.1 - mean, $0.2 / weightSum) }
    }()

    private let resources: SharedResources
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache
    private let detectorModel: MLModel
    private let landmarksModel: MLModel
    private let yunetBuffer: MTLBuffer
    private let yunetArray: MLMultiArray
    private let facesBuffer: MTLBuffer
    private let cropParamsBuffer: MTLBuffer
    private let faceArrays: [Int: MLMultiArray]
    private var uploadTexture: MTLTexture?
    private var uploadSize: (width: Int, height: Int) = (0, 0)
    private var cropPointsScratch: [(Float, Float, Float)] = []

    let computeUnits: MLComputeUnits

    init?(computeUnits: MLComputeUnits = .cpuAndNeuralEngine) {
        guard let shared = Self.sharedResources,
              let queue = shared.device.makeCommandQueue(),
              let models = try? shared.loadModels(computeUnits: computeUnits) else {
            return nil
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, shared.device, nil, &cache) == kCVReturnSuccess,
              let cache else {
            return nil
        }
        let yBytes = (3 * Self.detectorHeight * Self.detectorWidth * MemoryLayout<Float16>.stride + 4095) & ~4095
        let fBytes = (8 * 3 * Self.landmarkSize * Self.landmarkSize * MemoryLayout<Float16>.stride + 4095) & ~4095
        let pBytes = MemoryLayout<CropParams>.stride * 8
        guard let yBuf = shared.device.makeBuffer(length: yBytes, options: .storageModeShared),
              let fBuf = shared.device.makeBuffer(length: fBytes, options: .storageModeShared),
              let pBuf = shared.device.makeBuffer(length: pBytes, options: .storageModeShared) else {
            return nil
        }
        do {
            let yArr = try MLMultiArray(
                dataPointer: yBuf.contents(),
                shape: [1, 3, NSNumber(value: Self.detectorHeight), NSNumber(value: Self.detectorWidth)],
                dataType: .float16,
                strides: [
                    NSNumber(value: 3 * Self.detectorHeight * Self.detectorWidth),
                    NSNumber(value: Self.detectorHeight * Self.detectorWidth),
                    NSNumber(value: Self.detectorWidth),
                    1
                ],
                deallocator: nil
            )
            var arrays: [Int: MLMultiArray] = [:]
            let plane = Self.landmarkSize * Self.landmarkSize
            for batch in [1, 2, 4, 8] {
                arrays[batch] = try MLMultiArray(
                    dataPointer: fBuf.contents(),
                    shape: [NSNumber(value: batch), 3, NSNumber(value: Self.landmarkSize), NSNumber(value: Self.landmarkSize)],
                    dataType: .float16,
                    strides: [
                        NSNumber(value: 3 * plane),
                        NSNumber(value: plane),
                        NSNumber(value: Self.landmarkSize),
                        1
                    ],
                    deallocator: nil
                )
            }
            self.resources = shared
            self.commandQueue = queue
            self.textureCache = cache
            self.detectorModel = models.detector
            self.landmarksModel = models.landmarks
            self.yunetBuffer = yBuf
            self.yunetArray = yArr
            self.facesBuffer = fBuf
            self.cropParamsBuffer = pBuf
            self.faceArrays = arrays
            self.computeUnits = computeUnits
            self.cropPointsScratch.reserveCapacity(478)
        } catch {
            return nil
        }
    }

    // MARK: - Public Detection API

    func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> [Detection] {
        let orientedSize = FaceDetector.orientedSize(of: buffer, orientation: orientation)
        guard orientedSize.width >= 2, orientedSize.height >= 2 else { return [] }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        if format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            let yW = CVPixelBufferGetWidthOfPlane(buffer, 0)
            let yH = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let uvW = CVPixelBufferGetWidthOfPlane(buffer, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(buffer, 1)
            var yRef: CVMetalTexture?, uvRef: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, .r8Unorm, yW, yH, 0, &yRef) == kCVReturnSuccess,
                  CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, .rg8Unorm, uvW, uvH, 1, &uvRef) == kCVReturnSuccess,
                  let yTex = yRef.flatMap(CVMetalTextureGetTexture),
                  let uvTex = uvRef.flatMap(CVMetalTextureGetTexture) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let isFullRange: UInt32 = (format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1 : 0
            return try runPipeline(source: .nv12(yTex, uvTex, isFullRange: isFullRange),
                                   orientedSize: orientedSize,
                                   orientation: orientation)
        } else if format == kCVPixelFormatType_32BGRA {
            let w = CVPixelBufferGetWidth(buffer)
            let h = CVPixelBufferGetHeight(buffer)
            var bgraRef: CVMetalTexture?
            if CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, .bgra8Unorm, w, h, 0, &bgraRef) == kCVReturnSuccess,
               let tex = bgraRef.flatMap(CVMetalTextureGetTexture) {
                return try runPipeline(source: .bgra(tex), orientedSize: orientedSize, orientation: orientation)
            }
            // Non-IOSurface CPU-backed BGRA buffer fallback (e.g., restricted test hosts).
            guard let uploaded = uploadBGRA(buffer: buffer, width: w, height: h) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try runPipeline(source: .bgra(uploaded), orientedSize: orientedSize, orientation: orientation)
        }
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func detect(_ image: CGImage) throws -> [Detection] {
        let w = image.width, h = image.height
        guard w >= 2, h >= 2, let tex = uploadBGRA(image: image, width: w, height: h) else {
            return []
        }
        return try runPipeline(source: .bgra(tex), orientedSize: CGSize(width: w, height: h), orientation: .up)
    }

    // MARK: - Core Pipeline

    private enum MetalSource {
        case nv12(MTLTexture, MTLTexture, isFullRange: UInt32)
        case bgra(MTLTexture)
    }

    private func runPipeline(source: MetalSource, orientedSize: CGSize,
                             orientation: CGImagePropertyOrientation) throws -> [Detection] {
        // Stage 1: Zero-copy Metal NV12/BGRA -> 640x384 BGR FP16 tensor (with orientation applied).
        guard let cmd1 = commandQueue.makeCommandBuffer(),
              let enc1 = cmd1.makeComputeCommandEncoder() else {
            throw CocoaError(.coderInvalidValue)
        }
        var yParams = YuNetParams(dstW: UInt32(Self.detectorWidth),
                                  dstH: UInt32(Self.detectorHeight),
                                  orientation: orientation.rawValue,
                                  isFullRange: 0)
        switch source {
        case .nv12(let yTex, let uvTex, let isFullRange):
            yParams.isFullRange = isFullRange
            enc1.setComputePipelineState(resources.nv12YuNetPipeline)
            enc1.setTexture(yTex, index: 0)
            enc1.setTexture(uvTex, index: 1)
        case .bgra(let tex):
            enc1.setComputePipelineState(resources.bgraYuNetPipeline)
            enc1.setTexture(tex, index: 0)
        }
        enc1.setBuffer(yunetBuffer, offset: 0, index: 0)
        enc1.setBytes(&yParams, length: MemoryLayout<YuNetParams>.stride, index: 1)
        enc1.dispatchThreads(MTLSize(width: Self.detectorWidth, height: Self.detectorHeight, depth: 1),
                             threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc1.endEncoding()
        cmd1.commit()
        cmd1.waitUntilCompleted()

        let detOut = try detectorModel.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": yunetArray]))
        guard let scArr = detOut.featureValue(for: "scores")?.multiArrayValue,
              let bbArr = detOut.featureValue(for: "bboxes")?.multiArrayValue,
              let kpArr = detOut.featureValue(for: "keypoints")?.multiArrayValue else {
            return []
        }
        let rawFaces = Self.decodeYuNet(scores: scArr, bboxes: bbArr, keypoints: kpArr, threshold: 0.42)
        guard !rawFaces.isEmpty else { return [] }

        // Stage 2: Batched Metal aligned 256x256 RGB crops + FaceLandmarks V2 (B = 1, 2, 4, or 8).
        let wf = Float(orientedSize.width)
        let hf = Float(orientedSize.height)
        var detections: [Detection] = []
        detections.reserveCapacity(rawFaces.count)

        let cropPtr = cropParamsBuffer.contents().assumingMemoryBound(to: CropParams.self)
        var offset = 0
        while offset < rawFaces.count {
            let chunk = min(8, rawFaces.count - offset)
            let batchSize = chunk <= 1 ? 1 : (chunk <= 2 ? 2 : (chunk <= 4 ? 4 : 8))
            var cropMeta: [(cx: Float, cy: Float, side: Float, angle: Float)] = []
            cropMeta.reserveCapacity(chunk)

            let fullFlag: UInt32
            if case .nv12(_, _, let fr) = source { fullFlag = fr } else { fullFlag = 0 }

            for i in 0..<chunk {
                let f = rawFaces[offset + i]
                let bw = f.w * wf
                let bh = f.h * hf
                // YuNet boxes span forehead-to-chin (~1.25x taller than BlazeFace square boxes);
                // 1.25x max(bw, bh) centered slightly lower (+4% bh) matches FaceLandmarks V2's training framing.
                let cx = (f.x + f.w * 0.5) * wf
                let cy = (f.y + f.h * 0.54) * hf
                let side = max(8.0, max(bw, bh) * 1.25)
                let eyeDX = (f.eyeRX - f.eyeLX) * wf
                let eyeDY = (f.eyeRY - f.eyeLY) * hf
                let angle: Float = (eyeDX > 2.0) ? atan2(eyeDY, eyeDX) : 0.0
                cropPtr[i] = CropParams(cx: cx, cy: cy, side: side, cosA: cos(angle), sinA: sin(angle),
                                        orientation: orientation.rawValue, isFullRange: fullFlag)
                cropMeta.append((cx, cy, side, angle))
            }

            guard let cmd2 = commandQueue.makeCommandBuffer(),
                  let enc2 = cmd2.makeComputeCommandEncoder() else {
                throw CocoaError(.coderInvalidValue)
            }
            switch source {
            case .nv12(let yTex, let uvTex, _):
                enc2.setComputePipelineState(resources.nv12CropPipeline)
                enc2.setTexture(yTex, index: 0)
                enc2.setTexture(uvTex, index: 1)
            case .bgra(let tex):
                enc2.setComputePipelineState(resources.bgraCropPipeline)
                enc2.setTexture(tex, index: 0)
            }
            enc2.setBuffer(facesBuffer, offset: 0, index: 0)
            enc2.setBuffer(cropParamsBuffer, offset: 0, index: 1)
            var faceCountU32 = UInt32(chunk)
            var sizeVec = SIMD2<Float>(wf, hf)
            enc2.setBytes(&faceCountU32, length: MemoryLayout<UInt32>.stride, index: 2)
            enc2.setBytes(&sizeVec, length: MemoryLayout<SIMD2<Float>>.stride, index: 3)
            enc2.dispatchThreads(MTLSize(width: Self.landmarkSize, height: Self.landmarkSize, depth: chunk),
                                 threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            enc2.endEncoding()
            cmd2.commit()
            cmd2.waitUntilCompleted()

            guard let inputArr = faceArrays[batchSize] else { break }
            let lmOut = try landmarksModel.prediction(from: MLDictionaryFeatureProvider(dictionary: ["faces": inputArr]))
            guard let confArr = lmOut.featureValue(for: "confidence")?.multiArrayValue,
                  let lmArr = lmOut.featureValue(for: "landmarks")?.multiArrayValue else {
                offset += chunk
                continue
            }

            // Respect actual MLMultiArray strides — ANE pads inner dimensions to 64-byte alignment (32 FP16s).
            let confPtr = confArr.dataPointer.assumingMemoryBound(to: Float16.self)
            let lmPtr = lmArr.dataPointer.assumingMemoryBound(to: Float16.self)
            let confStride = confArr.strides[0].intValue
            let lmStride = lmArr.strides[0].intValue

            for i in 0..<chunk {
                let f = rawFaces[offset + i]
                let logit = Double(confPtr[i * confStride])
                guard logit.isFinite, logit > 0.0 else { continue }

                let box = CGRect(x: Double(f.x), y: Double(f.y), width: Double(f.w), height: Double(f.h))
                    .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                guard !box.isEmpty else { continue }

                let meta = cropMeta[i]
                let cosA = cos(meta.angle)
                let sinA = sin(meta.angle)
                let row = i * lmStride

                cropPointsScratch.removeAll(keepingCapacity: true)
                for k in 0..<478 {
                    let base = row + k * 3
                    cropPointsScratch.append((Float(lmPtr[base]), Float(lmPtr[base + 1]), Float(lmPtr[base + 2])))
                }

                // Bottom-left pixel coordinates matching Vision's pointsInImage(imageSize:) convention
                // expected by FaceMeasurements (cornerLift, pupilOffset, TiltWindow.EyeLine).
                @inline(__always)
                func bottomLeftPixel(_ idx: Int) -> CGPoint {
                    let pt = cropPointsScratch[idx]
                    let nx = pt.0 / Float(Self.landmarkSize) - 0.5
                    let ny = pt.1 / Float(Self.landmarkSize) - 0.5
                    let px = meta.cx + (nx * cosA - ny * sinA) * meta.side
                    let pyTop = meta.cy + (nx * sinA + ny * cosA) * meta.side
                    return CGPoint(x: Double(px), y: Double(hf - pyTop))
                }

                // Top-left normalized coordinates [0..1] for Detection.points (HUD & replay cache).
                var displayPoints: [CGPoint] = []
                displayPoints.reserveCapacity(Self.constellation76.count)
                for idx in Self.constellation76 {
                    let pt = cropPointsScratch[idx]
                    let nx = pt.0 / Float(Self.landmarkSize) - 0.5
                    let ny = pt.1 / Float(Self.landmarkSize) - 0.5
                    let ux = Double(meta.cx + (nx * cosA - ny * sinA) * meta.side) / Double(wf)
                    let uy = Double(meta.cy + (nx * sinA + ny * cosA) * meta.side) / Double(hf)
                    if (0...1).contains(ux), (0...1).contains(uy) {
                        displayPoints.append(CGPoint(x: ux, y: uy))
                    }
                }

                let leftEye = Self.leftEyeIndices.map(bottomLeftPixel)
                let rightEye = Self.rightEyeIndices.map(bottomLeftPixel)
                let leftBrow = Self.leftBrowIndices.map(bottomLeftPixel)
                let rightBrow = Self.rightBrowIndices.map(bottomLeftPixel)
                let innerLips = Self.innerLipsIndices.map(bottomLeftPixel)
                let outerLips = Self.outerLipsIndices.map(bottomLeftPixel)
                let leftPupil = bottomLeftPixel(Self.leftPupilIndex)
                let rightPupil = bottomLeftPixel(Self.rightPupilIndex)

                var metrics = FaceMeasurements(
                    leftEye: leftEye, rightEye: rightEye,
                    leftBrow: leftBrow, rightBrow: rightBrow,
                    innerLips: innerLips, outerLips: outerLips,
                    leftPupil: leftPupil, rightPupil: rightPupil
                )

                let pose = Self.estimateHeadPose(cropPoints: cropPointsScratch, cropAngleRad: Double(meta.angle))
                metrics.geometry.yaw = pose.yawDeg
                metrics.geometry.pitch = pose.pitchDeg
                metrics.geometry.roll = pose.rollDeg

                // Sigmoid of the face-presence logit smoothly maps crisp faces -> ~1.0
                // and marginal/occluded faces -> < 0.5 (which naturally gates geometry to nil).
                let presence = 1.0 / (1.0 + exp(-logit))
                let quality = metrics.quality(confidence: presence,
                                              yaw: pose.yawDeg * .pi / 180.0,
                                              pitch: pose.pitchDeg * .pi / 180.0)
                let reliable = quality >= 0.5
                detections.append(Detection(
                    box: box,
                    points: displayPoints,
                    quality: quality,
                    brow: metrics.brow,
                    eye: metrics.eye,
                    mouth: metrics.mouth,
                    geometry: reliable ? metrics.geometry : nil,
                    coarseTilt: reliable ? TiltWindow.EyeLine(left: leftEye, right: rightEye,
                                                              faceWidth: box.width * orientedSize.width) : nil
                ))
            }
            offset += chunk
        }
        return detections
    }

    // MARK: - Stride-Safe YuNet Decoding & NMS

    static func decodeYuNet(scores: MLMultiArray, bboxes: MLMultiArray,
                            keypoints: MLMultiArray, threshold: Float) -> [RawFace] {
        let sp = scores.dataPointer.assumingMemoryBound(to: Float16.self)
        let bp = bboxes.dataPointer.assumingMemoryBound(to: Float16.self)
        let kp = keypoints.dataPointer.assumingMemoryBound(to: Float16.self)
        let sStride = scores.strides[1].intValue
        let bStride = bboxes.strides[1].intValue
        let kStride = keypoints.strides[1].intValue
        let invW = 1.0 / Float(detectorWidth)
        let invH = 1.0 / Float(detectorHeight)

        var candidates: [RawFace] = []
        for i in 0..<anchors.count {
            let s = Float(sp[i * sStride])
            if s < threshold || !s.isFinite { continue }
            let a = anchors[i]
            let bi = i * bStride
            let ki = i * kStride
            let cx = (a.col + Float(bp[bi])) * a.stride
            let cy = (a.row + Float(bp[bi + 1])) * a.stride
            let bw = exp(Float(bp[bi + 2])) * a.stride
            let bh = exp(Float(bp[bi + 3])) * a.stride
            guard bw.isFinite, bh.isFinite, bw > 2, bh > 2 else { continue }
            candidates.append(RawFace(
                score: s,
                x: (cx - bw * 0.5) * invW,
                y: (cy - bh * 0.5) * invH,
                w: bw * invW,
                h: bh * invH,
                eyeLX: (a.col + Float(kp[ki])) * a.stride * invW,
                eyeLY: (a.row + Float(kp[ki + 1])) * a.stride * invH,
                eyeRX: (a.col + Float(kp[ki + 2])) * a.stride * invW,
                eyeRY: (a.row + Float(kp[ki + 3])) * a.stride * invH
            ))
        }
        guard !candidates.isEmpty else { return [] }
        candidates.sort { $0.score > $1.score }

        var kept: [RawFace] = []
        kept.reserveCapacity(min(candidates.count, 32))
        for c in candidates {
            var suppressed = false
            for k in kept {
                let ix = max(0, min(c.x + c.w, k.x + k.w) - max(c.x, k.x))
                let iy = max(0, min(c.y + c.h, k.y + k.h) - max(c.y, k.y))
                let inter = ix * iy
                let union = c.w * c.h + k.w * k.h - inter
                if union > 0 && inter / union > 0.30 {
                    suppressed = true
                    break
                }
            }
            if !suppressed {
                kept.append(c)
                if kept.count >= 64 { break }
            }
        }
        return kept
    }

    // MARK: - 33-Point Weighted Horn/Kabsch 3D Head Pose Solver

    /// Estimates expression-invariant 3D head pose (yaw, pitch, roll in degrees) using
    /// Horn's closed-form quaternion Procrustes alignment on 33 rigid skull landmarks.
    /// Sign conventions match Apple Vision (`VNDetectFaceRectanglesRequestRevision3`):
    /// +yaw = turned toward viewer's right, +pitch = chin down, +roll = CCW tilt.
    static func estimateHeadPose(cropPoints: [(Float, Float, Float)],
                                 cropAngleRad: Double) -> (yawDeg: Double, pitchDeg: Double, rollDeg: Double) {
        let cosA = cos(cropAngleRad)
        let sinA = sin(cropAngleRad)

        var qMean = SIMD3<Double>.zero
        var qPoints = [SIMD3<Double>]()
        qPoints.reserveCapacity(canonicalProcrustes.count)
        for entry in canonicalProcrustes {
            let pt = cropPoints[entry.index]
            let cx = Double(pt.0), cy = Double(pt.1), cz = Double(pt.2)
            // Un-rotate crop coordinates back into upright image space (+X right, +Y up, +Z toward viewer).
            let ix = cosA * cx - sinA * cy
            let iy = sinA * cx + cosA * cy
            let q = SIMD3<Double>(ix, -iy, -cz)
            qPoints.append(q)
            qMean += q * entry.weight
        }

        // Weighted cross-covariance S_ab = sum_i w_i * p_{i,a} * (q_{i,b} - qMean_b).
        var h0 = SIMD3<Double>.zero
        var h1 = SIMD3<Double>.zero
        var h2 = SIMD3<Double>.zero
        for i in canonicalProcrustes.indices {
            let p = canonicalProcrustes[i].point
            let w = canonicalProcrustes[i].weight
            let q = qPoints[i] - qMean
            h0 += p * (w * q.x)
            h1 += p * (w * q.y)
            h2 += p * (w * q.z)
        }

        let R = hornRotation(sxx: h0.x, sxy: h1.x, sxz: h2.x,
                             syx: h0.y, syy: h1.y, syz: h2.y,
                             szx: h0.z, szy: h1.z, szz: h2.z)
        let right = R.columns.0
        let up = R.columns.1
        let fwd = R.columns.2
        let yaw = atan2(fwd.x, fwd.z) * 180.0 / .pi
        let pitch = -asin(max(-1.0, min(1.0, fwd.y))) * 180.0 / .pi
        let roll = atan2(right.y, up.y) * 180.0 / .pi
        return (yaw, pitch, roll)
    }

    /// Exact proper 3D rotation maximizing tr(R * S) via the dominant eigenvector
    /// of Horn's 4x4 symmetric matrix solved with cyclic Jacobi rotations.
    private static func hornRotation(sxx: Double, sxy: Double, sxz: Double,
                                     syx: Double, syy: Double, syz: Double,
                                     szx: Double, szy: Double, szz: Double) -> simd_double3x3 {
        let n: (SIMD4<Double>, SIMD4<Double>, SIMD4<Double>, SIMD4<Double>) = (
            SIMD4(sxx + syy + szz, syz - szy,       szx - sxz,       sxy - syx),
            SIMD4(syz - szy,       sxx - syy - szz, sxy + syx,       szx + sxz),
            SIMD4(szx - sxz,       sxy + syx,      -sxx + syy - szz, syz + szy),
            SIMD4(sxy - syx,       szx + sxz,       syz + szy,      -sxx - syy + szz)
        )
        var a = [
            [n.0.x, n.0.y, n.0.z, n.0.w],
            [n.1.x, n.1.y, n.1.z, n.1.w],
            [n.2.x, n.2.y, n.2.z, n.2.w],
            [n.3.x, n.3.y, n.3.z, n.3.w]
        ]
        var v = [
            [1.0, 0.0, 0.0, 0.0],
            [0.0, 1.0, 0.0, 0.0],
            [0.0, 0.0, 1.0, 0.0],
            [0.0, 0.0, 0.0, 1.0]
        ]
        for _ in 0..<12 {
            var maxOff = 0.0
            for p in 0..<4 {
                for q in (p + 1)..<4 {
                    let apq = a[p][q]
                    let absAPQ = abs(apq)
                    if absAPQ > maxOff { maxOff = absAPQ }
                    if absAPQ < 1e-14 { continue }
                    let tau = (a[q][q] - a[p][p]) / (2.0 * apq)
                    let t = tau >= 0 ? 1.0 / (tau + sqrt(1.0 + tau * tau)) : -1.0 / (-tau + sqrt(1.0 + tau * tau))
                    let c = 1.0 / sqrt(1.0 + t * t)
                    let s = t * c
                    a[p][p] -= t * apq
                    a[q][q] += t * apq
                    a[p][q] = 0.0
                    a[q][p] = 0.0
                    for r in 0..<4 where r != p && r != q {
                        let arp = a[r][p], arq = a[r][q]
                        let nrp = c * arp - s * arq
                        let nrq = s * arp + c * arq
                        a[r][p] = nrp; a[p][r] = nrp
                        a[r][q] = nrq; a[q][r] = nrq
                    }
                    for r in 0..<4 {
                        let vrp = v[r][p], vrq = v[r][q]
                        v[r][p] = c * vrp - s * vrq
                        v[r][q] = s * vrp + c * vrq
                    }
                }
            }
            if maxOff < 1e-13 { break }
        }
        var best = 0
        for i in 1..<4 where a[i][i] > a[best][best] { best = i }
        let quat = simd_quatd(ix: v[1][best], iy: v[2][best], iz: v[3][best], r: v[0][best]).normalized
        return simd_double3x3(quat)
    }

    // MARK: - CPU-Backed BGRA & CGImage Texture Upload Helpers

    private func ensureUploadTexture(width: Int, height: Int) -> MTLTexture? {
        if let existing = uploadTexture, uploadSize.width == width, uploadSize.height == height {
            return existing
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                            width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = resources.device.makeTexture(descriptor: desc) else { return nil }
        uploadTexture = tex
        uploadSize = (width, height)
        return tex
    }

    private func uploadBGRA(buffer: CVPixelBuffer, width: Int, height: Int) -> MTLTexture? {
        guard let tex = ensureUploadTexture(width: width, height: height),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                    withBytes: base, bytesPerRow: stride)
        return tex
    }

    private func uploadBGRA(image: CGImage, width: Int, height: Int) -> MTLTexture? {
        guard let tex = ensureUploadTexture(width: width, height: height) else { return nil }
        let bytesPerRow = ((width * 4 + 63) / 64) * 64
        var storage = [UInt8](repeating: 0, count: bytesPerRow * height)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ok = storage.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: bitmapInfo) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: base, bytesPerRow: bytesPerRow)
            return true
        }
        return ok ? tex : nil
    }
}
