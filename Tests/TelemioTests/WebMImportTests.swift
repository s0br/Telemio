import AVFoundation
import XCTest
@testable import Telemio

final class WebMImportTests: XCTestCase {
    private let fm = FileManager.default
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var source: URL { directory.appendingPathComponent("- sample #1 [α] '100%'.WebM") }
    private var output: URL { directory.appendingPathComponent("Converted [α] '100%'.mp4") }

    override func setUpWithError() throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: directory) }

    private func fixture(audio: Bool) throws {
        guard let ffmpeg = FFmpegAudio.installed else { throw XCTSkip("Optional FFmpeg unavailable") }
        let process = Process()
        process.executableURL = ffmpeg
        var args = ["-nostdin", "-n", "-loglevel", "error"]
        if audio { args += ["-itsoffset", "0.5"] }
        args += ["-f", "lavfi", "-i", "color=c=black:size=96x64:rate=10:duration=1"]
        if audio { args += ["-f", "lavfi", "-i", "sine=frequency=180:sample_rate=48000:duration=1.6"] }
        args += ["-map", "0:v", "-vf", #"select=eq(n\,0)+eq(n\,1)+eq(n\,4)+eq(n\,8)"#,
                 "-fps_mode", "passthrough", "-c:v", "libaom-av1", "-cpu-used", "8", "-crf", "35"]
        if audio { args += ["-map", "1:a", "-c:a", "libopus"] }
        process.arguments = args + [source.path]
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 { throw XCTSkip("AV1/Opus fixture encoder unavailable") }
    }

    private func expectFailure(_ input: URL, _ destination: URL, _ expected: WebMImport.Failure) async throws {
        do {
            try await WebMImport.convert(input, to: destination)
            XCTFail("Expected the import to fail")
        } catch let error as WebMImport.Failure {
            XCTAssertEqual(error, expected)
        }
    }

    func testAV1OpusVFRFrameTimesAndAudioLeadSurviveConversion() async throws {
        try fixture(audio: true)
        let original = try Data(contentsOf: source)
        try await WebMImport.convert(source, to: output)
        XCTAssertEqual(try Data(contentsOf: source), original)
        var times: [Int] = []
        try FFmpegVideo.decode(output) { _, t in times.append(Int((t * 1000).rounded())) }
        XCTAssertEqual(times, [500, 600, 900, 1300])
        let asset = AVURLAsset(url: output)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        let video = try XCTUnwrap(videos.first), audio = try XCTUnwrap(audios.first)
        let videoFormats = try await video.load(.formatDescriptions)
        let audioFormats = try await audio.load(.formatDescriptions)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(videoFormats.first)), kCMVideoCodecType_H264)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(audioFormats.first)), kAudioFormatMPEG4AAC)
        var first: Double?
        try await AudioReader.read(output) { _, start in if first == nil { first = start } }
        XCTAssertEqual(try XCTUnwrap(first), 0, accuracy: 0.025)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path).count, 2)
    }

    func testSilentWebMDoesNotGrowAnAudioTrack() async throws {
        try fixture(audio: false)
        try await WebMImport.convert(source, to: output)
        let audios = try await AVURLAsset(url: output).loadTracks(withMediaType: .audio)
        XCTAssertTrue(audios.isEmpty)
        var times: [Int] = []
        try FFmpegVideo.decode(output) { _, t in times.append(Int((t * 1000).rounded())) }
        XCTAssertEqual(times, [0, 100, 400, 800])
    }

    func testRefusesRemoteWrongTypeExistingAndBrokenInputs() async throws {
        try Data("invalid".utf8).write(to: source)
        try await expectFailure(try XCTUnwrap(URL(string: "https://example.org/video.webm")), output, .input)
        try await expectFailure(source, try XCTUnwrap(URL(string: "https://example.org/new.mp4")), .destination)
        try await expectFailure(source, source, .destination)
        if FFmpegAudio.installed != nil {
            try await expectFailure(source, output, .conversion)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path), [source.lastPathComponent])
        }
        let existing = Data("original".utf8)
        try existing.write(to: output)
        try await expectFailure(source, output, .exists)
        XCTAssertEqual(try Data(contentsOf: output), existing)
    }

    func testNoClobberEvenWithDanglingOutputSymlink() async throws {
        try fixture(audio: false)
        let absent = directory.appendingPathComponent("absent.mp4")
        try fm.createSymbolicLink(at: output, withDestinationURL: absent)
        try await expectFailure(source, output, .exists)
        XCTAssertFalse(fm.fileExists(atPath: absent.path))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: output.path), absent.path)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path).count, 2)
    }

    func testCancellationCleansStagingAndLeavesSourceUntouched() async throws {
        try fixture(audio: true)
        let original = try Data(contentsOf: source)
        let job = Task { try await WebMImport.convert(source, to: output) }
        for _ in 0..<500 {
            let files = try fm.contentsOfDirectory(atPath: directory.path)
            if files.contains(where: { $0.hasPrefix(".Telemio-import-") }) { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        job.cancel()
        do { try await job.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path), [source.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
}
