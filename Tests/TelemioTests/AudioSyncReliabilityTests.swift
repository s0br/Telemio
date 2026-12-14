import AVFoundation
import XCTest
@testable import Telemio

final class AudioSyncReliabilityTests: XCTestCase {
    private func makeBurstSamples(
        rate: Int,
        durationSeconds: Double,
        bursts: [(start: Double, end: Double)],
        carrierHz: Double = 200.0,
        amplitude: Double = 0.45
    ) -> [Float] {
        let total = Int((durationSeconds * Double(rate)).rounded())
        var out = [Float](repeating: 0, count: total)
        let omega = 2.0 * Double.pi * carrierHz / Double(rate)
        for burst in bursts {
            let lo = max(0, min(total, Int((burst.start * Double(rate)).rounded())))
            let hi = max(lo, min(total, Int((burst.end * Double(rate)).rounded())))
            for i in lo..<hi {
                out[i] = Float(amplitude * sin(omega * Double(i)))
            }
        }
        return out
    }

    private func writeWAV(
        mono: [Float],
        rate: Double,
        channels: Int = 1,
        invertRight: Bool = false
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("telemio-sync-\(UUID().uuidString).wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate,
                                                 channels: AVAudioChannelCount(channels)))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format,
                                                    frameCapacity: AVAudioFrameCount(mono.count)))
        buffer.frameLength = buffer.frameCapacity
        let ptrs = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<mono.count {
            let sample = mono[i]
            for c in 0..<channels {
                ptrs[c][i] = (invertRight && c == 1) ? -sample : sample
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        try file.write(from: buffer)
        return url
    }

    private func runFFmpeg(_ args: [String]) throws {
        guard let ffmpeg = FFmpegAudio.installed else {
            throw XCTSkip("Optional local FFmpeg is required for codec fixture generation.")
        }
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-nostdin", "-y", "-v", "error"] + args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "ffmpeg failed: \(args.joined(separator: " "))")
    }

    private func makeEncodedFixture(
        wav: URL,
        durationSeconds: Double,
        fps: Int = 25,
        codec: String,
        ext: String,
        audioOffset: Double = 0,
        videoOffset: Double = 0
    ) throws -> URL {
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("telemio-fixture-\(UUID().uuidString).\(ext)")
        var args: [String] = []
        if videoOffset > 0 { args += ["-itsoffset", String(format: "%.6f", videoOffset)] }
        args += ["-f", "lavfi", "-i", "color=c=black:size=128x72:rate=\(fps):duration=\(String(format: "%.6f", durationSeconds))"]
        if audioOffset > 0 { args += ["-itsoffset", String(format: "%.6f", audioOffset)] }
        args += ["-i", wav.path, "-map", "0:v", "-map", "1:a"]
        if ext == "mp4" {
            args += ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-bf", "0"]
        } else {
            args += ["-c:v", "mjpeg"]
        }
        args += ["-c:a", codec]
        if codec == "aac" { args += ["-b:a", "160k"] }
        args.append(out.path)
        try runFFmpeg(args)
        return out
    }

    private func scanPoints(_ url: URL, trackIndex: Int = 0) async throws -> [VoicePoint] {
        var points: [VoicePoint] = []
        try await VoiceScan.run(url, trackIndex: trackIndex) { points.append(contentsOf: $0) }
        return points
    }

    // MARK: - 1. Exact 512,000 samples -> 320 windows ending at 32.0 s (determinism)

    func testExact512000SamplesAAC48kProduces320DeterministicWindowsEndingAt32s() async throws {
        let mono48k = makeBurstSamples(rate: 48_000, durationSeconds: 32.0, bursts: [(0.0, 32.0)], carrierHz: 200.0)
        XCTAssertEqual(mono48k.count, 1_536_000)
        let wav = try writeWAV(mono: mono48k, rate: 48_000, channels: 2)
        defer { try? FileManager.default.removeItem(at: wav) }
        let mp4 = try makeEncodedFixture(wav: wav, durationSeconds: 32.0, fps: 25, codec: "aac", ext: "mp4")
        defer { try? FileManager.default.removeItem(at: mp4) }

        var reference: [VoicePoint]?
        for run in 0..<10 {
            var totalSamples = 0
            var points: [VoicePoint] = []
            let engine = VoiceEngine()
            let audit = AudioAudit()
            try await AudioReader.read(mp4, audit: audit) { pcm, start in
                totalSamples += pcm.count
                points.append(contentsOf: engine.push(pcm, at: start))
            }
            XCTAssertEqual(audit.sampleCount, totalSamples)
            XCTAssertEqual(audit.sourceSampleCount16k, totalSamples)
            XCTAssertEqual(audit.sourceClockBreaks, 0)
            XCTAssertEqual(audit.paddedOrDuplicatedSamples, 0)
            XCTAssertEqual(audit.missingSamples, 0)
            XCTAssertTrue(audit.fields(for: points).contains("windowClockBreaks=0"))
            XCTAssertEqual(totalSamples, 512_000, "run \(run) sample count mismatch")
            XCTAssertEqual(points.count, 320, "run \(run) window count mismatch")
            XCTAssertEqual(try XCTUnwrap(points.first?.time), 0.1, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(points.last?.time), 32.0, accuracy: 1e-6)
            let pitches = points.compactMap(\.usablePitch)
            XCTAssertGreaterThanOrEqual(pitches.count, 315)
            let meanHz = pitches.reduce(0, +) / Double(pitches.count)
            XCTAssertEqual(meanHz, 200.0, accuracy: 2.0)
            if let reference {
                XCTAssertEqual(points, reference, "run \(run) diverged from bit-exact reference")
            } else {
                reference = points
            }
        }
    }

    func testAudioAuditCountsOverlapsGapsAndUnsupportedTailEvenAtExpectedLength() {
        let stream = AudioAudit()
        stream.observeInput(count: 48, rate: 48_000, at: 0)
        stream.observeOutput(Array(repeating: 0, count: 8), at: 0)
        stream.observeOutput(Array(repeating: 0, count: 4), at: 6.0 / 16_000)
        stream.observeOutput([0, 0, 0, .nan], at: 13.0 / 16_000)
        XCTAssertEqual(stream.sampleCount, 16)
        XCTAssertEqual(stream.sourceSampleCount16k, 16)
        XCTAssertEqual(stream.paddedOrDuplicatedSamples, 3)
        XCTAssertEqual(stream.missingSamples, 3)
        XCTAssertEqual(stream.nonFiniteSamples, 1)
        stream.observeInput(count: 48, rate: 48_000, at: 0.002)
        XCTAssertEqual(stream.sourceClockBreaks, 1)
    }

    func testAudioAuditTracksSilenceFractionalInputAndWindowClocks() {
        let stream = AudioAudit()
        stream.observeInput(count: 100, rate: 44_100, at: 0)
        stream.resetBeforeRetry()
        for i in 0..<3 {
            stream.observeInput(count: 2940, rate: 44_100, at: Double(i) / 15)
        }
        stream.observeOutput(Array(repeating: 0, count: 1600), at: 0)
        stream.observeOutput(Array(repeating: 0, count: 1600), at: 0.1)
        XCTAssertEqual(stream.sampleCount, 3200)
        XCTAssertEqual(stream.sourceSampleCount16k, 3200)
        XCTAssertEqual(stream.sourceClockBreaks, 0)
        XCTAssertEqual(stream.paddedOrDuplicatedSamples, 0)
        let points = [0.1, 0.199].map { VoicePoint(time: $0, pitchHz: nil, levelDB: nil) }
        XCTAssertTrue(stream.fields(for: points).contains("windowClockBreaks=1"))
    }

    // MARK: - 2. Sub-100ms flash-and-click A/V alignment (< 5 ms across 25/30 fps, PCM/AAC/Opus)

    func testSub100msBurstOnsetsAndPauseBoundariesAcross25fpsAnd30fpsCodecs() async throws {
        let bursts25: [(Double, Double)] = [
            (0.04, 0.44), (1.24, 1.64), (2.48, 2.88), (3.72, 4.12), (4.96, 5.36), (6.16, 6.56)
        ]
        let pauses25: [(Double, Double)] = [
            (0.44, 1.24), (1.64, 2.48), (2.88, 3.72), (4.12, 4.96), (5.36, 6.16)
        ]
        let mono16 = makeBurstSamples(rate: 16_000, durationSeconds: 7.0, bursts: bursts25, carrierHz: 200.0)
        let mono48 = makeBurstSamples(rate: 48_000, durationSeconds: 7.0, bursts: bursts25, carrierHz: 200.0)
        let wav16 = try writeWAV(mono: mono16, rate: 16_000, channels: 1)
        let wav48 = try writeWAV(mono: mono48, rate: 48_000, channels: 2)
        defer {
            try? FileManager.default.removeItem(at: wav16)
            try? FileManager.default.removeItem(at: wav48)
        }

        let movPCM16 = try makeEncodedFixture(wav: wav16, durationSeconds: 7.0, fps: 25, codec: "pcm_s16le", ext: "mov")
        let movPCM48 = try makeEncodedFixture(wav: wav48, durationSeconds: 7.0, fps: 25, codec: "pcm_s16le", ext: "mov")
        let mp4AAC = try makeEncodedFixture(wav: wav48, durationSeconds: 7.0, fps: 25, codec: "aac", ext: "mp4")
        defer {
            try? FileManager.default.removeItem(at: movPCM16)
            try? FileManager.default.removeItem(at: movPCM48)
            try? FileManager.default.removeItem(at: mp4AAC)
        }

        // Also test Opus -> MP4 through WebMImport when libopus is available.
        let webm = FileManager.default.temporaryDirectory
            .appendingPathComponent("telemio-opus-\(UUID().uuidString).webm")
        let opusMP4 = FileManager.default.temporaryDirectory
            .appendingPathComponent("telemio-opus-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: webm)
            try? FileManager.default.removeItem(at: opusMP4)
        }
        var fixtures: [(String, URL, [(Double, Double)], Int, Double)] = [
            ("25fps_pcm16k", movPCM16, pauses25, 70, 5.0),
            ("25fps_pcm48k", movPCM48, pauses25, 70, 5.0),
            ("25fps_aac48k", mp4AAC, pauses25, 70, 5.0)
        ]
        if let ffmpeg = FFmpegAudio.installed {
            let p = Process()
            p.executableURL = ffmpeg
            p.arguments = ["-nostdin", "-y", "-v", "error",
                           "-f", "lavfi", "-i", "color=c=black:size=128x72:rate=25:duration=7.0",
                           "-i", wav48.path, "-map", "0:v", "-map", "1:a",
                           "-c:v", "libvpx", "-b:v", "200k", "-c:a", "libopus", "-b:a", "128k", webm.path]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus == 0 {
                try await WebMImport.convert(webm, to: opusMP4)
                fixtures.append(("25fps_opus_mp4", opusMP4, pauses25, 70, 12.0))
            }
        }

        // 30 fps non-100ms-aligned fixture
        let bursts30: [(Double, Double)] = [
            (2.0 / 30.0, 14.0 / 30.0), (38.0 / 30.0, 50.0 / 30.0),
            (76.0 / 30.0, 88.0 / 30.0), (113.0 / 30.0, 125.0 / 30.0),
            (151.0 / 30.0, 163.0 / 30.0), (188.0 / 30.0, 200.0 / 30.0)
        ]
        let pauses30: [(Double, Double)] = [
            (14.0 / 30.0, 38.0 / 30.0), (50.0 / 30.0, 76.0 / 30.0),
            (88.0 / 30.0, 113.0 / 30.0), (125.0 / 30.0, 151.0 / 30.0),
            (163.0 / 30.0, 188.0 / 30.0)
        ]
        let mono30 = makeBurstSamples(rate: 48_000, durationSeconds: 7.0, bursts: bursts30, carrierHz: 260.0)
        let wav30 = try writeWAV(mono: mono30, rate: 48_000, channels: 2)
        defer { try? FileManager.default.removeItem(at: wav30) }
        let mp4_30 = try makeEncodedFixture(wav: wav30, durationSeconds: 7.0, fps: 30, codec: "aac", ext: "mp4")
        defer { try? FileManager.default.removeItem(at: mp4_30) }
        fixtures.append(("30fps_aac48k", mp4_30, pauses30, 70, 5.0))

        for (label, url, expectedPauses, expectedWindows, maxStartToleranceMS) in fixtures {
            let points = try await scanPoints(url)
            XCTAssertEqual(points.count, expectedWindows, "\(label) exact window count")
            XCTAssertEqual(try XCTUnwrap(points.last?.time), Double(expectedWindows) / 10.0, accuracy: 0.001, label)

            let engine = CorrelationEngine(lines: [], events: [], voice: points, milestones: [],
                                           through: try XCTUnwrap(points.last?.time))
            let quietCues = engine.cues.filter { $0.kind == .quiet }
            XCTAssertEqual(quietCues.count, expectedPauses.count, "\(label) quiet cue count")
            for (cue, expected) in zip(quietCues, expectedPauses) {
                let startErrMS = abs(cue.start - expected.0) * 1000.0
                let onsetErrMS = abs(cue.end - expected.1) * 1000.0
                XCTAssertLessThanOrEqual(onsetErrMS, 3.0, "\(label) onset err \(onsetErrMS) ms")
                XCTAssertLessThanOrEqual(startErrMS, maxStartToleranceMS, "\(label) pause-start err \(startErrMS) ms")
            }

            let report = AcousticReport.build(points: points, lines: [], through: try XCTUnwrap(points.last?.time))
            XCTAssertEqual(report.pauses.count, expectedPauses.count, "\(label) report pause count")
            for (pause, expected) in zip(report.pauses, expectedPauses) {
                XCTAssertLessThanOrEqual(abs(pause.upperBound - expected.1) * 1000.0, 3.0, "\(label) report onset")
                XCTAssertLessThanOrEqual(abs(pause.lowerBound - expected.0) * 1000.0, maxStartToleranceMS, "\(label) report start")
            }
        }
    }

    // MARK: - 3. Partial tails (no padding or sample duplication)

    func testPartialTailsNeverPadOrInventWindows() async throws {
        for (samples16k, expectedWindows, expectedEnd) in [(32_640, 20, 2.0), (64_800, 40, 4.0)] {
            let duration = Double(samples16k) / 16_000.0
            let pcm16 = makeBurstSamples(rate: 16_000, durationSeconds: duration, bursts: [(0, duration)])
            XCTAssertEqual(pcm16.count, samples16k)
            let wav16 = try writeWAV(mono: pcm16, rate: 16_000, channels: 1)
            defer { try? FileManager.default.removeItem(at: wav16) }
            let pts16 = try await scanPoints(wav16)
            XCTAssertEqual(pts16.count, expectedWindows)
            XCTAssertEqual(try XCTUnwrap(pts16.last?.time), expectedEnd, accuracy: 1e-6)

            let pcm48 = makeBurstSamples(rate: 48_000, durationSeconds: duration, bursts: [(0, duration)])
            XCTAssertEqual(pcm48.count, samples16k * 3)
            let wav48 = try writeWAV(mono: pcm48, rate: 48_000, channels: 2)
            defer { try? FileManager.default.removeItem(at: wav48) }
            let pts48 = try await scanPoints(wav48)
            XCTAssertEqual(pts48.count, expectedWindows)
            XCTAssertEqual(try XCTUnwrap(pts48.last?.time), expectedEnd, accuracy: 1e-6)
        }
    }

    // MARK: - 4. Stereo cancellation, silence, clipping, and late compressed audio edit list

    func testStereoCancellationSilenceAndClippingInvariants() async throws {
        // 1.0 s anti-phase stereo followed by 2.0 s in-phase 200 Hz stereo at 48 kHz.
        let rate = 48_000
        let total = 3 * rate
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)))
        buffer.frameLength = buffer.frameCapacity
        let data = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<total {
            let s = Float(0.4 * sin(2.0 * Double.pi * 200.0 * Double(i) / Double(rate)))
            data[0][i] = s
            data[1][i] = i < rate ? -s : s
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("telemio-cancel-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(rate), AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            try file.write(from: buffer)
        }

        let points = try await scanPoints(url)
        XCTAssertEqual(points.count, 30)
        XCTAssertGreaterThanOrEqual(points.filter { $0.flags.contains(.digitalSilence) }.count, 9)
        XCTAssertTrue(points.prefix(9).allSatisfy { $0.pitchHz == nil })
        let pitched = points.suffix(20).compactMap(\.usablePitch)
        XCTAssertGreaterThanOrEqual(pitched.count, 18)
        for hz in pitched { XCTAssertEqual(hz, 200.0, accuracy: 2.0) }

        // Pure digital silence -> zero pitched windows.
        let silent = try writeWAV(mono: [Float](repeating: 0, count: 48_000), rate: 16_000, channels: 1)
        defer { try? FileManager.default.removeItem(at: silent) }
        let silentPts = try await scanPoints(silent)
        XCTAssertEqual(silentPts.count, 30)
        XCTAssertTrue(silentPts.allSatisfy { $0.flags.contains(.digitalSilence) && $0.pitchHz == nil })

        // Clipped 200 Hz tone -> clipped flag set, no invalid windows, no usablePitch.
        let clippedSamples = (0..<48_000).map { i -> Float in
            let s = 1.5 * sin(2.0 * Double.pi * 200.0 * Double(i) / 16_000.0)
            return Float(max(-1.0, min(1.0, s)))
        }
        let clipped = try writeWAV(mono: clippedSamples, rate: 16_000, channels: 1)
        defer { try? FileManager.default.removeItem(at: clipped) }
        let clippedPts = try await scanPoints(clipped)
        XCTAssertEqual(clippedPts.count, 30)
        XCTAssertGreaterThanOrEqual(clippedPts.filter { $0.flags.contains(.clipped) }.count, 25)
        XCTAssertEqual(clippedPts.filter { $0.flags.contains(.invalid) }.count, 0)
        XCTAssertTrue(clippedPts.allSatisfy { $0.usablePitch == nil })
    }

    func testLateCompressedAACPreservesEditListWithoutInventingLeadingSilence() async throws {
        let tone48 = makeBurstSamples(rate: 48_000, durationSeconds: 1.5, bursts: [(0, 1.5)], carrierHz: 200.0)
        let wav = try writeWAV(mono: tone48, rate: 48_000, channels: 1)
        defer { try? FileManager.default.removeItem(at: wav) }
        let mp4 = try makeEncodedFixture(wav: wav, durationSeconds: 2.0, fps: 25, codec: "aac", ext: "mp4", audioOffset: 0.5)
        defer { try? FileManager.default.removeItem(at: mp4) }

        let points = try await scanPoints(mp4)
        let firstEnd = try XCTUnwrap(points.first?.time)
        // Must start near 0.5 + 0.1 = 0.6 s (within one AAC priming frame), never at 0.1 s.
        XCTAssertEqual(firstEnd, 0.6, accuracy: 0.03)
        XCTAssertGreaterThanOrEqual(points.compactMap(\.usablePitch).count, 13)
    }

    // MARK: - 5. Live app + microphone converter alignment, chunk invariance, anti-aliasing, restart

    func testLiveAppAndMicrophonePathsAlignSub100msTonesIndependently() throws {
        let burstsApp: [(Double, Double)] = [(0.04, 0.44), (1.24, 1.64), (2.48, 2.88)]
        let burstsMic: [(Double, Double)] = [(0.06, 0.46), (1.28, 1.68), (2.52, 2.92)]
        let appPCM = makeBurstSamples(rate: 48_000, durationSeconds: 3.2, bursts: burstsApp, carrierHz: 200.0)
        let micPCM = makeBurstSamples(rate: 44_100, durationSeconds: 3.2, bursts: burstsMic, carrierHz: 280.0)

        let appConverter = LivePCMConverter()
        let micConverter = LivePCMConverter()
        let appInbox = LiveVoiceInbox()
        let micInbox = LiveVoiceInbox()

        let appFmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        for off in stride(from: 0, to: appPCM.count, by: 480) {
            let n = min(480, appPCM.count - off)
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: appFmt, frameCapacity: AVAudioFrameCount(n)))
            buf.frameLength = AVAudioFrameCount(n)
            let ptr = try XCTUnwrap(buf.floatChannelData?[0])
            for i in 0..<n { ptr[i] = appPCM[off + i] }
            if let chunk = try appConverter.convert(buf, at: Double(off) / 48_000.0) {
                appInbox.feed(chunk.samples, at: chunk.time)
            }
        }
        if let tail = appConverter.flush() { appInbox.feed(tail.samples, at: tail.time) }

        let micFmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        for off in stride(from: 0, to: micPCM.count, by: 441) {
            let n = min(441, micPCM.count - off)
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: micFmt, frameCapacity: AVAudioFrameCount(n)))
            buf.frameLength = AVAudioFrameCount(n)
            let ptrs = try XCTUnwrap(buf.floatChannelData)
            for i in 0..<n {
                ptrs[0][i] = micPCM[off + i]
                ptrs[1][i] = micPCM[off + i]
            }
            if let chunk = try micConverter.convert(buf, at: Double(off) / 44_100.0) {
                micInbox.feed(chunk.samples, at: chunk.time)
            }
        }
        if let tail = micConverter.flush() { micInbox.feed(tail.samples, at: tail.time) }

        let appPoints = appInbox.close()
        let micPoints = micInbox.close()
        XCTAssertEqual(appPoints.count, 32)
        XCTAssertEqual(micPoints.count, 32)

        let engine = CorrelationEngine(lines: [], events: [], voice: appPoints, milestones: [],
                                       through: 3.2, live: true, microphone: micPoints)
        let appPauses = engine.cues.filter { $0.kind == .quiet && $0.audio == .app }
        let micPauses = engine.cues.filter { $0.kind == .quiet && $0.audio == .microphone }
        XCTAssertEqual(appPauses.count, 2)
        XCTAssertEqual(micPauses.count, 2)

        XCTAssertEqual(appPauses[0].start, 0.44, accuracy: 0.003)
        XCTAssertEqual(appPauses[0].end, 1.24, accuracy: 0.003)
        XCTAssertEqual(appPauses[1].start, 1.64, accuracy: 0.003)
        XCTAssertEqual(appPauses[1].end, 2.48, accuracy: 0.003)

        XCTAssertEqual(micPauses[0].start, 0.46, accuracy: 0.003)
        XCTAssertEqual(micPauses[0].end, 1.28, accuracy: 0.003)
        XCTAssertEqual(micPauses[1].start, 1.68, accuracy: 0.003)
        XCTAssertEqual(micPauses[1].end, 2.52, accuracy: 0.003)
    }

    func testResamplerChunkInvarianceAntiAliasingAndDiscontinuityReset() throws {
        let rate = 48_000.0
        let total = 48_000
        let fmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let tone200 = (0..<total).map { Float(0.4 * sin(2.0 * Double.pi * 200.0 * Double($0) / rate)) }

        var ref: [Float]?
        for chunk in [333, 480, 1024, 4096] {
            let conv = LivePCMConverter()
            var out: [Float] = []
            for off in stride(from: 0, to: total, by: chunk) {
                let n = min(chunk, total - off)
                let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)))
                buf.frameLength = AVAudioFrameCount(n)
                let ptr = try XCTUnwrap(buf.floatChannelData?[0])
                for i in 0..<n { ptr[i] = tone200[off + i] }
                if let c = try conv.convert(buf, at: Double(off) / rate) { out.append(contentsOf: c.samples) }
            }
            if let t = conv.flush() { out.append(contentsOf: t.samples) }
            XCTAssertEqual(out.count, 16_000)
            if let ref { XCTAssertEqual(out, ref) } else { ref = out }
        }

        // Anti-aliasing: 15,800 Hz sine at 48 kHz must not alias into 200 Hz pitch!
        let alias = (0..<total).map { Float(0.5 * sin(2.0 * Double.pi * 15_800.0 * Double($0) / rate)) }
        let conv = LivePCMConverter()
        var aliasOut: [Float] = []
        for off in stride(from: 0, to: total, by: 4096) {
            let n = min(4096, total - off)
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)))
            buf.frameLength = AVAudioFrameCount(n)
            let ptr = try XCTUnwrap(buf.floatChannelData?[0])
            for i in 0..<n { ptr[i] = alias[off + i] }
            if let c = try conv.convert(buf, at: Double(off) / rate) { aliasOut.append(contentsOf: c.samples) }
        }
        if let t = conv.flush() { aliasOut.append(contentsOf: t.samples) }
        let aliasPoints = VoiceEngine().push(aliasOut, at: 0)
        XCTAssertEqual(aliasPoints.count, 10)
        XCTAssertTrue(aliasPoints.allSatisfy { $0.pitchHz == nil })

        // Restart / discontinuity: gap from 1.0 s to 3.0 s discards filter tail and preserves gap.
        let restartConv = LivePCMConverter()
        let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4800))
        block.frameLength = 4800
        let bPtr = try XCTUnwrap(block.floatChannelData?[0])
        for i in 0..<4800 { bPtr[i] = tone200[i] }
        let voice = VoiceEngine()
        var pts: [VoicePoint] = []
        for i in 0..<10 {
            if let c = try restartConv.convert(block, at: Double(i) * 0.1) { pts += voice.push(c.samples, at: c.time) }
        }
        if let tail = restartConv.flush() { pts += voice.push(tail.samples, at: tail.time) }
        XCTAssertEqual(pts.count, 10)
        XCTAssertEqual(try XCTUnwrap(pts.last?.time), 1.0, accuracy: 1e-6)
        for i in 0..<10 {
            if let c = try restartConv.convert(block, at: 3.0 + Double(i) * 0.1) { pts += voice.push(c.samples, at: c.time) }
        }
        if let tail = restartConv.flush() { pts += voice.push(tail.samples, at: tail.time) }
        XCTAssertEqual(pts.count, 20)
        XCTAssertEqual(pts[10].time, 3.1, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(pts.last?.time), 4.0, accuracy: 1e-6)
    }

    // MARK: - 6. Live callback jitter resilience, real dropout flush, live format switch, raw PCM edit list

    private func makeLiveSampleBuffer(
        samples: [Float],
        rate: Double,
        channels: Int,
        ptsSeconds: Double
    ) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                 sampleRate: rate,
                                                 channels: AVAudioChannelCount(channels),
                                                 interleaved: true))
        var description: CMAudioFormatDescription?
        let descStatus = CMAudioFormatDescriptionCreate(
            allocator: nil,
            asbd: format.streamDescription,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        )
        XCTAssertEqual(descStatus, noErr)
        let frameCount = samples.count
        var interleaved = [Float](repeating: 0, count: frameCount * channels)
        if channels == 1 {
            interleaved = samples
        } else {
            for i in 0..<frameCount {
                let s = samples[i]
                for c in 0..<channels { interleaved[i * channels + c] = s }
            }
        }
        let byteLength = interleaved.count * MemoryLayout<Float>.stride
        var block: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: byteLength,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLength,
            flags: 0,
            blockBufferOut: &block
        )
        XCTAssertEqual(allocStatus, noErr)
        let data = try XCTUnwrap(block)
        let replaceStatus = interleaved.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: data,
                                          offsetIntoDestination: 0, dataLength: byteLength)
        }
        XCTAssertEqual(replaceStatus, noErr)
        var sample: CMSampleBuffer?
        let createStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil,
            dataBuffer: data,
            formatDescription: try XCTUnwrap(description),
            sampleCount: frameCount,
            presentationTimeStamp: CMTime(seconds: ptsSeconds, preferredTimescale: 1_000_000),
            packetDescriptions: nil,
            sampleBufferOut: &sample
        )
        XCTAssertEqual(createStatus, noErr)
        return try XCTUnwrap(sample)
    }

    func testLive48kAudioWithCallbackJitterProducesFullWindowCountWithoutResets() async throws {
        let rate = 48_000
        let packetFrames = 960 // 20 ms SCStream-like cadence
        let durationSeconds = 30.0
        let totalFrames = Int(durationSeconds * Double(rate)) // 1,440,000 -> 480,000 @ 16 kHz = 300 windows
        let signal = makeBurstSamples(rate: rate, durationSeconds: durationSeconds,
                                      bursts: [(0, durationSeconds)], carrierHz: 200.0)

        let state = CaptureVideoState()
        let lock = NSLock()
        let voice = VoiceEngine()
        var points: [VoicePoint] = []
        var totalDeliveredSamples = 0
        let delivery = PCMDelivery("jitter-test", state: state) { pcm, start in
            let emitted = voice.push(pcm, at: start)
            lock.withLock {
                totalDeliveredSamples += pcm.count
                points.append(contentsOf: emitted)
            }
        }

        // Deterministic PRNG producing callback PTS jitter in [-2.5 ms, +2.5 ms].
        var rng: UInt64 = 0x5EED_CAFE_1234_5678
        var packetIndex = 0
        for off in stride(from: 0, to: totalFrames, by: packetFrames) {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let unit = Double((rng >> 33) & 0xFFFF_FFFF) / Double(0xFFFF_FFFF)
            let jitter = packetIndex == 0 ? 0.0 : (unit * 2.0 - 1.0) * 0.0025
            let nominalPTS = Double(off) / Double(rate)
            let packet = Array(signal[off..<(off + packetFrames)])
            let sb = try makeLiveSampleBuffer(samples: packet, rate: Double(rate),
                                              channels: 1, ptsSeconds: nominalPTS + jitter)
            delivery.offer(sb, at: nominalPTS + jitter)
            // Drain periodically so AudioPacketGate (depth 8) never drops in this synthetic burst loop.
            packetIndex += 1
            if packetIndex.isMultiple(of: 4) { await delivery.drain() }
        }
        await delivery.drain()

        XCTAssertLessThanOrEqual(totalDeliveredSamples, 480_000, "Must never invent or pad samples")
        XCTAssertGreaterThanOrEqual(totalDeliveredSamples, 479_960, "Jitter must not drop samples")
        XCTAssertTrue((298...300).contains(points.count), "Expected 298..300 windows, got \(points.count)")
        XCTAssertEqual(points.filter { $0.flags.contains(.invalid) }.count, 0)
        let pitches = points.compactMap(\.usablePitch)
        XCTAssertGreaterThanOrEqual(pitches.count, 295)
        let meanHz = pitches.reduce(0, +) / Double(pitches.count)
        XCTAssertEqual(meanHz, 200.0, accuracy: 2.0)
        for pair in zip(points, points.dropFirst()) {
            XCTAssertGreaterThan(pair.1.time, pair.0.time)
        }
    }

    func testLive150msDropoutGapFlushesPriorSegmentAndNeverBridgesSilence() async throws {
        let rate = 48_000
        let packetFrames = 960 // 20 ms
        let segmentFrames = rate // 1.0 s = 50 packets
        let tone1 = makeBurstSamples(rate: rate, durationSeconds: 1.0, bursts: [(0, 1.0)], carrierHz: 200.0)
        let tone2 = makeBurstSamples(rate: rate, durationSeconds: 1.0, bursts: [(0, 1.0)], carrierHz: 200.0)

        let state = CaptureVideoState()
        let lock = NSLock()
        let voice = VoiceEngine()
        var points: [VoicePoint] = []
        let delivery = PCMDelivery("gap-test", state: state) { pcm, start in
            let emitted = voice.push(pcm, at: start)
            lock.withLock { points.append(contentsOf: emitted) }
        }

        // Segment 1: [0.0, 1.0)
        for i in 0..<(segmentFrames / packetFrames) {
            let off = i * packetFrames
            let pts = Double(off) / Double(rate)
            let sb = try makeLiveSampleBuffer(samples: Array(tone1[off..<(off + packetFrames)]),
                                              rate: Double(rate), channels: 1, ptsSeconds: pts)
            delivery.offer(sb, at: pts)
            if (i + 1).isMultiple(of: 4) { await delivery.drain() }
        }
        await delivery.drain()

        // Real 150 ms dropout gap: [1.0, 1.15) omitted; Segment 2 starts at 1.15 s.
        for i in 0..<(segmentFrames / packetFrames) {
            let off = i * packetFrames
            let pts = 1.15 + Double(off) / Double(rate)
            let sb = try makeLiveSampleBuffer(samples: Array(tone2[off..<(off + packetFrames)]),
                                              rate: Double(rate), channels: 1, ptsSeconds: pts)
            delivery.offer(sb, at: pts)
            if (i + 1).isMultiple(of: 4) { await delivery.drain() }
        }
        await delivery.drain()

        // Prior segment must have flushed on gap so all 10 windows [0.1 ... 1.0] completed.
        let beforeGap = points.filter { $0.time <= 1.0 + 1e-6 }
        let insideGap = points.filter { $0.time > 1.0 + 1e-6 && $0.time < 1.24 }
        let afterGap = points.filter { $0.time >= 1.24 }
        XCTAssertEqual(beforeGap.count, 10, "Pre-gap flush must preserve final 100 ms window")
        XCTAssertEqual(try XCTUnwrap(beforeGap.last?.time), 1.0, accuracy: 0.001)
        XCTAssertTrue(insideGap.isEmpty, "Dropout gap must never be bridged with invented silence")
        XCTAssertTrue((9...10).contains(afterGap.count), "Post-gap segment count: \(afterGap.count)")
        XCTAssertEqual(try XCTUnwrap(afterGap.first?.time), 1.25, accuracy: 0.001)
    }

    func testLiveFormatChangeFlushesPriorSegmentAndResumesCleanly() async throws {
        let tone48 = makeBurstSamples(rate: 48_000, durationSeconds: 1.0, bursts: [(0, 1.0)], carrierHz: 200.0)
        let tone44 = makeBurstSamples(rate: 44_100, durationSeconds: 1.0, bursts: [(0, 1.0)], carrierHz: 260.0)

        let state = CaptureVideoState()
        let lock = NSLock()
        let voice = VoiceEngine()
        var points: [VoicePoint] = []
        let delivery = PCMDelivery("format-switch-test", state: state) { pcm, start in
            let emitted = voice.push(pcm, at: start)
            lock.withLock { points.append(contentsOf: emitted) }
        }

        // Segment 1: 48 kHz stereo [0.0, 1.0)
        for i in 0..<50 {
            let off = i * 960
            let pts = Double(off) / 48_000.0
            let sb = try makeLiveSampleBuffer(samples: Array(tone48[off..<(off + 960)]),
                                              rate: 48_000.0, channels: 2, ptsSeconds: pts)
            delivery.offer(sb, at: pts)
            if (i + 1).isMultiple(of: 4) { await delivery.drain() }
        }
        await delivery.drain()

        // Segment 2: live switch to 44.1 kHz mono [1.0, 2.0)
        for i in 0..<100 {
            let off = i * 441
            let pts = 1.0 + Double(off) / 44_100.0
            let sb = try makeLiveSampleBuffer(samples: Array(tone44[off..<(off + 441)]),
                                              rate: 44_100.0, channels: 1, ptsSeconds: pts)
            delivery.offer(sb, at: pts)
            if (i + 1).isMultiple(of: 4) { await delivery.drain() }
        }
        await delivery.drain()

        let seg1 = points.filter { $0.time <= 1.0 + 1e-6 }
        let seg2 = points.filter { $0.time > 1.0 + 1e-6 }
        XCTAssertEqual(seg1.count, 10, "Format change must flush prior 48 kHz segment cleanly")
        XCTAssertEqual(try XCTUnwrap(seg1.last?.time), 1.0, accuracy: 0.001)
        XCTAssertTrue((9...10).contains(seg2.count), "Post-switch 44.1 kHz segment count: \(seg2.count)")
        XCTAssertEqual(try XCTUnwrap(seg2.first?.time), 1.1, accuracy: 0.001)
        let hz1 = seg1.compactMap(\.usablePitch)
        let hz2 = seg2.compactMap(\.usablePitch)
        XCTAssertEqual(hz1.reduce(0, +) / Double(hz1.count), 200.0, accuracy: 2.0)
        XCTAssertEqual(hz2.reduce(0, +) / Double(hz2.count), 260.0, accuracy: 2.0)
    }

    func testRecordedRawPCMWithEmptyEditListClipsEmptySegment() async throws {
        // Direct unit check on clipFrameRanges for raw PCM buffer spanning an empty edit gap [1.0, 2.0).
        let clipped = AudioReader.clipFrameRanges(pts: 0.8, count: 4096, rate: 16_000, to: [0.0..<1.0, 2.0..<3.0])
        XCTAssertEqual(clipped, [0..<3200])
        XCTAssertTrue(AudioReader.clipFrameRanges(pts: 1.1, count: 1600, rate: 16_000, to: [0.0..<1.0, 2.0..<3.0]).isEmpty)

        // End-to-end recorded PCM .mov with a 0.5 s leading empty edit segment.
        let tone16 = makeBurstSamples(rate: 16_000, durationSeconds: 1.0, bursts: [(0, 1.0)], carrierHz: 200.0)
        let wav = try writeWAV(mono: tone16, rate: 16_000, channels: 1)
        defer { try? FileManager.default.removeItem(at: wav) }
        let mov = try makeEncodedFixture(wav: wav, durationSeconds: 2.0, fps: 25,
                                         codec: "pcm_s16le", ext: "mov", audioOffset: 0.5)
        defer { try? FileManager.default.removeItem(at: mov) }

        let tracks = try await AVURLAsset(url: mov).loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let segments = try await track.load(.segments)
        XCTAssertTrue(segments.contains(where: \.isEmpty), "Fixture must contain an empty edit segment")

        var totalSamples = 0
        let engine = VoiceEngine()
        var points: [VoicePoint] = []
        try await AudioReader.read(mov) { pcm, start in
            totalSamples += pcm.count
            points.append(contentsOf: engine.push(pcm, at: start))
        }
        XCTAssertEqual(totalSamples, 16_000)
        XCTAssertEqual(points.count, 10)
        XCTAssertEqual(try XCTUnwrap(points.first?.time), 0.6, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(points.last?.time), 1.5, accuracy: 0.001)
        let pitches = points.compactMap(\.usablePitch)
        XCTAssertGreaterThanOrEqual(pitches.count, 9)
        XCTAssertEqual(pitches.reduce(0, +) / Double(pitches.count), 200.0, accuracy: 2.0)
    }
}
