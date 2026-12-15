import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import XCTest
@testable import Telemio

final class BackendOptimizationTests: XCTestCase {
    private func makeBGRA(width: Int, height: Int, fill: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &pb
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let line = base.advanced(by: y * row)
            for x in 0..<width {
                let (b, g, r) = fill(x, y)
                let o = x * 4
                line[o] = b; line[o + 1] = g; line[o + 2] = r; line[o + 3] = 255
            }
        }
        return buffer
    }

    private func makeNV12(width: Int, height: Int, luma: (Int, Int) -> UInt8, chroma: (Int, Int) -> (UInt8, UInt8)) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let yBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for y in 0..<height {
            let line = yBase.advanced(by: y * yRow)
            for x in 0..<width { line[x] = luma(x, y) }
        }
        let uvBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        let uvRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for y in 0..<(height / 2) {
            let line = uvBase.advanced(by: y * uvRow)
            for x in 0..<(width / 2) {
                let (cb, cr) = chroma(x, y)
                line[x * 2] = cb
                line[x * 2 + 1] = cr
            }
        }
        return buffer
    }

    func testPixelBufferSamplerNV12AndBGRARotatedZoomAndSceneRing() throws {
        let bgra = try makeBGRA(width: 96, height: 96) { x, y in
            (UInt8((x * 2) & 0xFF), UInt8((y * 2) & 0xFF), UInt8(((x + y) * 2) & 0xFF))
        }
        let nv12 = try makeNV12(width: 96, height: 96,
                                luma: { x, y in UInt8(32 + ((x + y) & 0x7F)) },
                                chroma: { x, y in (UInt8(110 + (x & 31)), UInt8(140 - (y & 31))) })
        let box = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        for buffer in [bgra, nv12] {
            for orientation: CGImagePropertyOrientation in [.up, .right] {
                var outer = [Int16](repeating: 0, count: 80 * 3)
                var center = [Int16](repeating: 0, count: 64 * 3)
                var ring: [SIMD3<UInt8>] = []
                let (std, sameChanged, diffChanged) = try XCTUnwrap(PixelBufferSampler.withLocked(buffer) { sampler -> (Double, Bool, Bool) in
                    let s = outer.withUnsafeMutableBufferPointer { ob in
                        center.withUnsafeMutableBufferPointer { cb in
                            sampler.sampleZoomPatch(box: box, orientation: orientation,
                                                    outerPtr: ob.baseAddress!, centerPtr: cb.baseAddress!)
                        }
                    }
                    sampler.sampleSceneRing(box: box, orientation: orientation, into: &ring)
                    let same = sampler.sceneRingChanged(box: box, orientation: orientation, prior: ring)
                    let inverted = ring.map { SIMD3<UInt8>(255 &- $0.x, 255 &- $0.y, 255 &- $0.z) }
                    let diff = sampler.sceneRingChanged(box: box, orientation: orientation, prior: inverted)
                    return (s, same, diff)
                })
                XCTAssertGreaterThan(std, 0)
                XCTAssertEqual(ring.count, 108)
                XCTAssertFalse(sameChanged)
                XCTAssertTrue(diffChanged)
            }
        }
    }

    func testLivePCMConverterInt16AndInt32Layouts() throws {
        func run(commonFormat: AVAudioCommonFormat, channels: AVAudioChannelCount, interleaved: Bool,
                 fill: (AVAudioPCMBuffer) -> Void) throws -> [Float] {
            let fmt: AVAudioFormat
            if channels <= 2 {
                fmt = try XCTUnwrap(AVAudioFormat(commonFormat: commonFormat, sampleRate: 48_000,
                                                  channels: channels, interleaved: interleaved))
            } else {
                let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels))
                fmt = AVAudioFormat(commonFormat: commonFormat, sampleRate: 48_000,
                                    interleaved: interleaved, channelLayout: layout)
            }
            let frames: AVAudioFrameCount = 4800
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames))
            buf.frameLength = frames
            fill(buf)
            let conv = LivePCMConverter()
            var out: [Float] = []
            if let chunk = try conv.convert(buf, at: 0) { out.append(contentsOf: chunk.samples) }
            if let tail = conv.flush() { out.append(contentsOf: tail.samples) }
            return out
        }

        // Non-interleaved 2ch & 3ch Int16
        let i16NonInt2 = try run(commonFormat: .pcmFormatInt16, channels: 2, interleaved: false) { buf in
            for i in 0..<Int(buf.frameLength) {
                let v = Int16(sin(Double(i) * 0.03) * 16_000)
                buf.int16ChannelData![0][i] = v
                buf.int16ChannelData![1][i] = v
            }
        }
        XCTAssertGreaterThan(i16NonInt2.count, 1500)

        let i16NonInt3 = try run(commonFormat: .pcmFormatInt16, channels: 3, interleaved: false) { buf in
            for i in 0..<Int(buf.frameLength) {
                buf.int16ChannelData![0][i] = 12_000
                buf.int16ChannelData![1][i] = 12_000
                buf.int16ChannelData![2][i] = 12_000
            }
        }
        XCTAssertGreaterThan(i16NonInt3.count, 1500)

        // Interleaved 3ch Int16 (exercises >2ch interleaved fallback)
        let i16Int3 = try run(commonFormat: .pcmFormatInt16, channels: 3, interleaved: true) { buf in
            let p = buf.int16ChannelData![0]
            for i in 0..<Int(buf.frameLength) {
                p[i * 3] = 8_000; p[i * 3 + 1] = 8_000; p[i * 3 + 2] = 8_000
            }
        }
        XCTAssertGreaterThan(i16Int3.count, 1500)

        // Int32: interleaved 2ch, non-interleaved 2ch, interleaved 3ch
        let i32Int2 = try run(commonFormat: .pcmFormatInt32, channels: 2, interleaved: true) { buf in
            let p = buf.int32ChannelData![0]
            for i in 0..<Int(buf.frameLength) {
                let v = Int32(sin(Double(i) * 0.03) * 500_000_000)
                p[i * 2] = v; p[i * 2 + 1] = v
            }
        }
        XCTAssertGreaterThan(i32Int2.count, 1500)

        let i32NonInt2 = try run(commonFormat: .pcmFormatInt32, channels: 2, interleaved: false) { buf in
            for i in 0..<Int(buf.frameLength) {
                buf.int32ChannelData![0][i] = 400_000_000
                buf.int32ChannelData![1][i] = 400_000_000
            }
        }
        XCTAssertGreaterThan(i32NonInt2.count, 1500)

        let i32Int3 = try run(commonFormat: .pcmFormatInt32, channels: 3, interleaved: true) { buf in
            let p = buf.int32ChannelData![0]
            for i in 0..<Int(buf.frameLength) {
                p[i * 3] = 300_000_000; p[i * 3 + 1] = 300_000_000; p[i * 3 + 2] = 300_000_000
            }
        }
        XCTAssertGreaterThan(i32Int3.count, 1500)
    }

    func testSceneContextPreSampledLumaMasksMatchesInspect() throws {
        let dark = try makeNV12(width: 160, height: 120, luma: { _, _ in 40 }, chroma: { _, _ in (128, 128) })
        let patterned = try makeNV12(width: 160, height: 120,
                                     luma: { x, y in ((x / 8 + y / 8) % 2 == 0) ? 220 : 30 },
                                     chroma: { _, _ in (128, 128) })
        let face1 = FaceSample(id: 1, box: CGRect(x: 0.35, y: 0.30, width: 0.22, height: 0.28),
                               points: [], quality: 0.9, brow: nil, eye: nil, mouth: nil)
        let face2 = FaceSample(id: 1, box: CGRect(x: 0.37, y: 0.30, width: 0.22, height: 0.28),
                               points: [], quality: 0.9, brow: nil, eye: nil, mouth: nil)
        let faceTile = FaceSample(id: 1, box: CGRect(x: 0.005, y: 0.005, width: 0.22, height: 0.28),
                                  points: [], quality: 0.3, brow: nil, eye: nil, mouth: nil)
        let joints: [PostureSample.Joint: CGPoint] = [
            .leftShoulder: CGPoint(x: 0.32, y: 0.70),
            .rightShoulder: CGPoint(x: 0.60, y: 0.70)
        ]
        let pose1 = try XCTUnwrap(PostureSample(time: 0.0, track: 1, joints: joints, size: CGSize(width: 160, height: 120)))
        let pose2 = try XCTUnwrap(PostureSample(time: 0.2, track: 1, joints: joints, size: CGSize(width: 160, height: 120)))
        let partialPose = PostureSample(restoredTime: 0.4, track: 1, shoulderTilt: nil, joints: [:], context: nil)

        let ctxA = SceneContext()
        let masks1 = SceneContext.sampleLumaMasks(dark, orientation: .up, faces: [face1], poses: [pose1])
        let masks2 = SceneContext.sampleLumaMasks(patterned, orientation: .up, faces: [face2], poses: [pose2])
        let masks3 = SceneContext.sampleLumaMasks(patterned, orientation: .up, faces: [faceTile], poses: [partialPose])
        let out1 = ctxA.assess(at: 0.0, faces: [face1], poses: [pose1], masks: masks1)
        let out2 = ctxA.assess(at: 0.2, faces: [face2], poses: [pose2], masks: masks2)
        let out3 = ctxA.assess(at: 0.4, faces: [faceTile], poses: [partialPose], masks: masks3)

        let ctxB = SceneContext()
        let ref1 = ctxB.inspect(dark, orientation: .up, at: 0.0, faces: [face1], poses: [pose1])
        let ref2 = ctxB.inspect(patterned, orientation: .up, at: 0.2, faces: [face2], poses: [pose2])
        let ref3 = ctxB.inspect(patterned, orientation: .up, at: 0.4, faces: [faceTile], poses: [partialPose])
        XCTAssertEqual(out1.first?.context, ref1.first?.context)
        XCTAssertEqual(out2.first?.context, ref2.first?.context)
        XCTAssertEqual(out3.first?.context, ref3.first?.context)
        XCTAssertTrue(out3.first?.context?.contains(.weak) == true)
        XCTAssertTrue(out3.first?.context?.contains(.framing) == true)
        XCTAssertTrue(out3.first?.context?.contains(.partial) == true)
        XCTAssertTrue(out3.first?.context?.contains(.tile) == true)
    }

    func testLiveImageScalerBilinearScalarTailParallelAndDecimate() throws {
        let src = try makeBGRA(width: 800, height: 500) { x, y in
            (UInt8(x & 0xFF), UInt8(y & 0xFF), 128)
        }
        // Odd width hits bilinear scalar tail + row padding; also tests 1:1, 2x, and parallel >=250k px
        let odd = try XCTUnwrap(LiveImageScaler.scaledBGRA(from: src, targetWidth: 63, targetHeight: 41))
        XCTAssertEqual(odd.width, 63)
        XCTAssertEqual(odd.height, 41)
        XCTAssertNotNil(odd.makeCGImage())

        let large = try XCTUnwrap(LiveImageScaler.scaledBGRA(from: src, targetWidth: 641, targetHeight: 400))
        XCTAssertEqual(large.width, 641)
        XCTAssertEqual(large.height, 400)

        let half = try XCTUnwrap(LiveImageScaler.scaledBGRA(from: src, targetWidth: 400, targetHeight: 250))
        XCTAssertEqual(half.width, 400)

        let same = try XCTUnwrap(LiveImageScaler.scaledBGRA(from: src, targetWidth: 800, targetHeight: 500))
        XCTAssertEqual(same.width, 800)
    }

    func testTranscriptParserAndCoachingUnicodeFallbacks() throws {
        let vtt = "\u{feff}WEBVTT\n\nNOTE ignored comment\n\n" +
            "00:01,250 --> 00:03,500\n<v Zoë><i>Hello</i> <> world <unclosed\n\n" +
            "00:00:05.000 --> 00:00:08.500\nCafé: How much does pricing cost per seat?\n\n" +
            "00:00:09.000 --> 00:00:10.000 --> 00:00:11.000\nInvalid multiple arrows\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("opt_test_\(UUID().uuidString).vtt")
        try vtt.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let parsed = try TranscriptParser.parse(url)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].speaker, "Zoë")
        XCTAssertEqual(parsed[0].text, "Hello <> world <unclosed")
        XCTAssertEqual(parsed[1].speaker, "Café")

        // Exercise Unicode fallback paths in ConversationCoach & ConversationNudge
        let unicodeLines = [
            TranscriptLine(start: 1, end: 4, speaker: "Zoë", text: "How much does pricing cost per seat for café teams?"),
            TranscriptLine(start: 5, end: 8, speaker: "Léo", text: "Let’s move on to the rollout timeline next."),
            TranscriptLine(start: 10, end: 13, speaker: "Zoë", text: "That’s over our budget for the résumé pilot.")
        ]
        let coachTurns = ConversationCoach.turns(unicodeLines)
        XCTAssertGreaterThanOrEqual(coachTurns.count, 2)
        let nudge = ConversationNudge.choose(lines: Array(unicodeLines.prefix(2)),
                                             sellers: ["Léo"], buyers: ["Zoë"], at: 9.0)
        XCTAssertEqual(nudge?.kind, .unanswered)

        // Regression test: alphanumeric tokens like "SOC2" preserve letter-only subject matching ("soc" -> .security)
        let socLines = [
            TranscriptLine(start: 1, end: 3, speaker: "Buyer", text: "We need SOC2 before launch."),
            TranscriptLine(start: 4, end: 6, speaker: "Seller", text: "Our SOC2 audit is complete and ready to share.")
        ]
        let cues = SalesIntelligence.analyze(socLines, sellers: ["Seller"], buyers: ["Buyer"], through: 7.0)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues.first?.kind, .blocker)
        XCTAssertEqual(cues.first?.status, .addressed)
        XCTAssertEqual(cues.first?.question, "What evidence would your security team need from us?")
        let cache = SalesIntelligence.LineCache()
        let cached = SalesIntelligence.analyzeCached(socLines, sellers: ["Seller"], buyers: ["Buyer"], through: 7.0, cache: cache)
        XCTAssertEqual(cached, cues)

        // Regression test: amount-only budget statements still emit "Buyer stated a budget" milestone
        for phrase in ["We have $5000 available.", "We allocated $5000 to spend."] {
            let bLines = [TranscriptLine(start: 1, end: 3, speaker: "Buyer", text: phrase)]
            let snap = MeetingCoach.snapshot(lines: bLines, at: 4.0, goal: "Qualify budget", mySpeaker: "Seller", sellers: ["Seller"], buyers: ["Buyer"])
            XCTAssertTrue(snap.milestones.contains(where: { $0.label == "Buyer stated a budget" }), "Missing budget milestone for: \(phrase)")
        }
        XCTAssertEqual(SalesAction.correctedDate("Make   that Friday", replacing: "Thursday"), "Friday")
    }
}
