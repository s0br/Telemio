import CoreGraphics
import XCTest
@testable import Telemio

final class PreviewSyncTests: XCTestCase {
    private func image() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 9, bitsPerComponent: 8,
                                              bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        return try XCTUnwrap(context.makeImage())
    }

    private func packet(_ time: Double, _ x: CGFloat) -> Analyzer.Packet {
        let face = FaceSample(id: 1, box: CGRect(x: x, y: 0.2, width: 0.1, height: 0.2),
                              points: [], quality: 1, brow: 0, eye: 0, mouth: x * 100)
        return .init(frame: .init(time: time, faces: [face]), events: [], suggestion: nil, costMS: 1)
    }

    @MainActor
    func testCoalescedAndSkippedPreviewsNeverUseNewerGeometry() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Test")
        let mailbox = LiveMailbox()
        let first = try image()
        mailbox.send(packet(1, 0.1), aspect: 16/9, preview: first)
        mailbox.send(packet(1.03, 0.5), aspect: 16/9)
        session.receive(try XCTUnwrap(mailbox.take()))
        XCTAssertTrue(session.liveImage === first)
        XCTAssertEqual(session.stageFrame?.time, 1)
        XCTAssertEqual(session.stageFrame?.faces.first?.box.minX, 0.1)
        XCTAssertEqual(session.currentFrame?.time, 1.03)
        XCTAssertEqual(session.currentFrame?.faces.first?.box.minX, 0.5)

        mailbox.send(packet(1.06, 0.8), aspect: 16/9)
        session.receive(try XCTUnwrap(mailbox.take()))
        let displayed = try XCTUnwrap(session.stageFrame)
        let face = try XCTUnwrap(displayed.faces.first)
        let segments = HUDSignal.calibrated(.mouth).segments(session.trace, face: face, now: displayed.time)
        XCTAssertEqual(segments, [[CGPoint(x: 1, y: 10)]])
        XCTAssertEqual(session.currentFrame?.time, 1.06)

        let next = try image()
        mailbox.send(packet(1.1, 0.7), aspect: 16/9, preview: next)
        session.receive(try XCTUnwrap(mailbox.take()))
        XCTAssertTrue(session.liveImage === next)
        XCTAssertEqual(session.stageFrame?.time, 1.1)
        XCTAssertEqual(session.stageFrame?.faces.first?.box.minX, 0.7)
        session.stopLive()
        XCTAssertNil(session.liveImage)
        XCTAssertNil(session.stageFrame)
    }

    @MainActor
    func testFailedConversionSurvivesCoalescingAndLeavesOverlayRunning() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Test")
        let mailbox = LiveMailbox()
        mailbox.send(packet(2, 0.1), aspect: 16/9, preview: try image())
        session.receive(try XCTUnwrap(mailbox.take()))
        mailbox.send(packet(2.1, 0.3), aspect: 16/9, preview: nil)
        mailbox.send(packet(2.13, 0.6), aspect: 16/9)
        session.receive(try XCTUnwrap(mailbox.take()))
        XCTAssertNil(session.liveImage)
        XCTAssertNil(session.stageFrame)
        XCTAssertEqual(session.currentFrame?.time, 2.13)
    }

    @MainActor
    func testResizeInvalidatesEvenWhenNewPacketIsDisplayable() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Test")
        let mailbox = LiveMailbox()
        let gate = CaptureVideoState()
        let size = CGSize(width: 160, height: 90)
        gate.configure(window: size, pixels: size)
        XCTAssertTrue(gate.admit(3, pixels: size, content: nil))
        mailbox.send(packet(3, 0.1), aspect: 16/9, preview: try image())
        gate.configure(window: size, pixels: size)
        XCTAssertTrue(gate.admit(3.04, pixels: size, content: nil))
        mailbox.send(packet(3.04, 0.3), aspect: 16/9)
        session.receive(try XCTUnwrap(mailbox.take()))
        session.discardInvalidPreview(canDisplay: gate.canDisplay)
        XCTAssertNil(session.liveImage)
        XCTAssertNil(session.stageFrame)
        XCTAssertEqual(session.currentFrame?.time, 3.04)

        mailbox.send(packet(3.1, 0.5), aspect: 16/9, preview: try image())
        session.receive(try XCTUnwrap(mailbox.take()))
        mailbox.send(packet(3.15, 0.6), aspect: 1)
        session.receive(try XCTUnwrap(mailbox.take()))
        XCTAssertNil(session.liveImage)
        XCTAssertNil(session.stageFrame)
        XCTAssertEqual(session.currentFrame?.time, 3.15)
    }
}
