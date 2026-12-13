import XCTest
@testable import Telemio

final class VoiceEngineTests: XCTestCase {
    func testArbitraryChunkBoundariesAndOffset() throws {
        let engine = VoiceEngine()
        let audio = (0..<16_000).map { sample in
            Float(0.5 * sin(2 * Double.pi * 220 * Double(sample) / 16_000))
        }
        var points: [VoicePoint] = []
        for i in stride(from: 0, to: audio.count, by: 333) {
            let part = Array(audio[i..<min(i + 333, audio.count)])
            points += engine.push(part, at: 4 + Double(i) / 16_000)
        }
        XCTAssertEqual(points.count, 10)
        for (index, point) in points.enumerated() {
            XCTAssertEqual(point.time, 4 + Double(index + 1) / 10, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(point.pitchHz), 220, accuracy: 0.1)
            XCTAssertEqual(try XCTUnwrap(point.levelDB), -9.031, accuracy: 0.01)
        }
    }

    func testMissingLevelsAndMultipleOutputs() throws {
        let engine = VoiceEngine()
        var audio = [Float](repeating: 0, count: 4800)
        audio[1800] = .infinity
        audio[4300] = 0.1
        let points = engine.push(audio, at: 0)
        XCTAssertEqual(points.count, 3)
        XCTAssertTrue(points.prefix(2).allSatisfy { $0.levelDB == nil })
        XCTAssertNotNil(points.last?.levelDB)
        XCTAssertTrue(points.allSatisfy { $0.pitchHz == nil })
    }

    func testGapDropsPartialWindowAndStaleChunksAreIgnored() throws {
        let engine = VoiceEngine()
        let block = [Float](repeating: 0, count: 800)
        for t in [Double.nan, .infinity, -1, 0, 0, 1.0, 0.05] {
            XCTAssertTrue(engine.push(block, at: t).isEmpty)
        }
        XCTAssertTrue(engine.push([], at: 3).isEmpty)
        let point = try XCTUnwrap(engine.push(block, at: 1.05).first)
        XCTAssertEqual(point.time, 1.1, accuracy: 1e-9)
        XCTAssertNil(point.levelDB)
        XCTAssertNil(point.pitchHz)
    }
}
