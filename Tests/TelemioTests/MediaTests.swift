import AVFoundation
import XCTest
@testable import Telemio

final class MediaTests: XCTestCase {
    func testRotatedMovieStreamsInPresentationOrder() async throws {
        let url = try makeMovie()
        defer { try? FileManager.default.removeItem(at: url) }
        var times = [Double]()
        try await VideoReader.read(url) { buffer, orientation, time, duration in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_32BGRA)
            XCTAssertEqual(CVPixelBufferGetWidth(buffer), 16)
            XCTAssertEqual(orientation, .right)
            XCTAssertEqual(duration, 0.3, accuracy: 0.001)
            times.append(time)
        }
        XCTAssertEqual(times, [0, 0.1, 0.2])
    }

    func testNativePreferencePreservesOrderingAndNeverRetriesAfterConsumption() async throws {
        let url = try makeMovie()
        defer { try? FileManager.default.removeItem(at: url) }
        var times = [Double]()
        try await VideoReader.read(url, preferNativeVideo: true) { buffer, orientation, time, _ in
            XCTAssertNotNil(PixelBufferSampler(buffer))
            XCTAssertEqual(orientation, .right)
            times.append(time)
        }
        XCTAssertEqual(times, [0, 0.1, 0.2])

        enum ConsumerStop: Error { case stop }
        var frames = 0
        do {
            try await VideoReader.read(url, preferNativeVideo: true) { _, _, _, _ in
                frames += 1
                throw ConsumerStop.stop
            }
            XCTFail("Expected the consumer failure")
        } catch ConsumerStop.stop {}
        XCTAssertEqual(frames, 1)
    }

    func testCancellationFromConsumerStopsReading() async throws {
        let url = try makeMovie()
        defer { try? FileManager.default.removeItem(at: url) }
        let task = Task {
            var frames = 0
            do {
                try await VideoReader.readSamples(url, outputSettings: nil) { _, _, _, _ in
                    frames += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
            return frames
        }
        let count = try await task.value
        XCTAssertEqual(count, 1)
    }

    func testJPEGVideoSamples() async throws {
        let url = try makeMovie()
        defer { try? FileManager.default.removeItem(at: url) }
        // Decode the reader's JPEG samples with ImageIO when IOSurface is unavailable.
        var times = [Double]()
        try await VideoReader.readSamples(url, outputSettings: nil) { sample, orientation, time, duration in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(orientation, .right)
            XCTAssertEqual(duration, 0.3, accuracy: 0.001)
            let block = try XCTUnwrap(sample.dataBuffer)
            var bytes = [UInt8](repeating: 0, count: block.dataLength)
            XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: block.dataLength, destination: &bytes), noErr)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(Data(bytes) as CFData, nil))
            let options = [kCGImageSourceShouldCacheImmediately as String: true] as CFDictionary
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, options))
            XCTAssertEqual(image.width, 16)
            XCTAssertEqual(image.height, 16)
            times.append(time)
        }
        XCTAssertEqual(times, [0, 0.1, 0.2])
    }

    func testCancellationBeforeOpeningAsset() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await VideoReader.read(URL(fileURLWithPath: "/missing.mov")) { _, _, _, _ in
                    XCTFail("Unexpected frame")
                }
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }
        try await task.value
    }

    func testMirroredTransforms() {
        XCTAssertEqual(VideoReader.orientation(for: .init(scaleX: -1, y: 1)), .upMirrored)
        XCTAssertEqual(VideoReader.orientation(for: .init(scaleX: 1, y: -1)), .downMirrored)
        XCTAssertEqual(VideoReader.orientation(for: .init(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)), .leftMirrored)
        XCTAssertEqual(VideoReader.orientation(for: .init(a: 0, b: -1, c: -1, d: 0, tx: 48, ty: 64)), .rightMirrored)
    }

    // Three 16×16 MJPEG frames at 10 fps, rotated 90° clockwise. Embedding this MOV
    // keeps this test independent of encoder availability and system permissions.
    private func makeMovie() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        let encoded = """
        AAAAFGZ0eXBxdCAgAAACAHF0ICAAAAAId2lkZQAAAqJtZGF0/9j/4AAQSkZJRgABAgAAAQABAAD//gAQ
        TGF2YzYzLjI0LjEwMAD/2wBDAAgEBAQEBAUFBQUFBQYGBgYGBgYGBgYGBgYHBwcICAgHBwcGBgcHCAgI
        CAkJCQgICAgJCQoKCgwMCwsODg4RERT/xABLAAEBAAAAAAAAAAAAAAAAAAAACAEBAAAAAAAAAAAAAAAA
        AAAAABABAAAAAAAAAAAAAAAAAAAAABEBAAAAAAAAAAAAAAAAAAAAAP/AABEIABAAEAMBIgACEQADEQD/
        2gAMAwEAAhEDEQA/AJ/AB//Z/9j/4AAQSkZJRgABAgAAAQABAAD//gAQTGF2YzYzLjI0LjEwMAD/2wBD
        AAgEBAQEBAUFBQUFBQYGBgYGBgYGBgYGBgYHBwcICAgHBwcGBgcHCAgICAkJCQgICAgJCQoKCgwMCwsO
        Dg4RERT/xABLAAEBAAAAAAAAAAAAAAAAAAAACAEBAAAAAAAAAAAAAAAAAAAAABABAAAAAAAAAAAAAAAA
        AAAAABEBAAAAAAAAAAAAAAAAAAAAAP/AABEIABAAEAMBIgACEQADEQD/2gAMAwEAAhEDEQA/AJ/AB//Z
        /9j/4AAQSkZJRgABAgAAAQABAAD//gAQTGF2YzYzLjI0LjEwMAD/2wBDAAgEBAQEBAUFBQUFBQYGBgYG
        BgYGBgYGBgYHBwcICAgHBwcGBgcHCAgICAkJCQgICAgJCQoKCgwMCwsODg4RERT/xABLAAEBAAAAAAAA
        AAAAAAAAAAAACAEBAAAAAAAAAAAAAAAAAAAAABABAAAAAAAAAAAAAAAAAAAAABEBAAAAAAAAAAAAAAAA
        AAAAAP/AABEIABAAEAMBIgACEQADEQD/2gAMAwEAAhEDEQA/AJ/AB//ZAAACwm1vb3YAAABsbXZoZAAA
        AAAAAAAAAAAAAAAAKAAAAAwAAAEAAAEAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAA
        AAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAItdHJhawAAAFx0a2hkAAAAAwAA
        AAAAAAAAAAAAAQAAAAAAAAwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAP//AAAAAAAAAAAAAAAA
        AAAAAAAAQAAAAAAQAAAAEAAAAAAAJGVkdHMAAAAcZWxzdAAAAAAAAAABAAAMAAAAAAAAAQAAAAABpW1k
        aWEAAAAgbWRoZAAAAAAAAAAAAAAAAAAAKAAAAAwAf/8AAAAAAC1oZGxyAAAAAG1obHJ2aWRlAAAAAAAA
        AAAAAAAADFZpZGVvSGFuZGxlcgAAAVBtaW5mAAAAFHZtaGQAAAABAAAAAAAAAAAAAAAsaGRscgAAAABk
        aGxydXJsIAAAAAAAAAAAAAAAAAtEYXRhSGFuZGxlcgAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1
        cmwgAAAAAQAAAORzdGJsAAAAgHN0c2QAAAAAAAAAAQAAAHBqcGVnAAAAAAAAAAEAAAAARkZNUAAAAgAA
        AAIAABAAEABIAAAASAAAAAAAAAABE0xhdmM2My4yNC4xMDAgbWpwZWcAAAAAAAAAAAAAAAAAGP//AAAA
        CmZpZWwBAAAAABBwYXNwAAAAAQAAAAEAAAAYc3R0cwAAAAAAAAABAAAAAwAABAAAAAAcc3RzYwAAAAAA
        AAABAAAAAQAAAAMAAAABAAAAFHN0c3oAAAAAAAAA3gAAAAMAAAAUc3RjbwAAAAAAAAABAAAAJAAAACF1
        ZHRhAAAAGalzd3IADVXETGF2ZjYzLjE2LjEwMA==
        """
        let data = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
        try data.write(to: url)
        return url
    }
}
