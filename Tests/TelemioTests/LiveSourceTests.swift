import XCTest
import CoreGraphics
@testable import Telemio

final class LiveSourceTests: XCTestCase {
    private let window = CGSize(width: 800, height: 450)
    private let pixels = CGSize(width: 1600, height: 900)

    func testFrameAgeUsesMatchingCallbackAndIgnoresCoalescedPackets() throws {
        let timing = CaptureTiming()
        timing.input(frame: 0, host: 600)
        timing.input(frame: 0.25, host: 600.25)
        timing.input(frame: nil, host: 600.27)
        let measurement = try XCTUnwrap(timing.receive(0.25, host: 600.3))
        XCTAssertEqual(measurement.ageMS, 50, accuracy: 0.001)
        XCTAssertEqual(measurement.p50, measurement.ageMS)
        XCTAssertNil(measurement.fps)
        XCTAssertNil(timing.receive(0, host: 600.31))
        XCTAssertNil(timing.receive(0.25, host: 600.32))
        XCTAssertNil(timing.receive(0.27, host: 600.33))
    }

    func testRatesSeparateBusyDropsAndUICoalescing() throws {
        let timing = CaptureTiming()
        var last: CaptureTiming.Measurement?
        for i in 0...64 {
            let t = Double(i) / 16
            timing.input(frame: i.isMultiple(of: 2) ? t : nil, host: 5 + t)
            if i.isMultiple(of: 2) { timing.processed(host: 5 + t + 1.0 / 64) }
            if i.isMultiple(of: 4) { last = timing.receive(t, host: 5 + t + 1.0 / 32) }
        }
        let rates = try XCTUnwrap(last?.fps)
        XCTAssertEqual(rates.input, 16)
        XCTAssertEqual(rates.processed, 8)
        XCTAssertEqual(rates.ui, 4)
    }

    func testPercentilesUseLast300ReceiptsAndPendingQueueIsBounded() throws {
        let timing = CaptureTiming()
        for i in 0..<80 { timing.input(frame: Double(i), host: Double(i)) }
        XCTAssertNil(timing.receive(0, host: 80))
        XCTAssertNil(timing.receive(79, host: 78))
        var last: CaptureTiming.Measurement?
        for i in 1...400 {
            let t = 100 + Double(i)
            timing.input(frame: t, host: t)
            last = timing.receive(t, host: t + Double(i) / 1000)
        }
        let measurement = try XCTUnwrap(last)
        XCTAssertEqual(measurement.ageMS, 400, accuracy: 0.001)
        XCTAssertEqual(measurement.p50, 250, accuracy: 0.001)
        XCTAssertEqual(measurement.p95, 385, accuracy: 0.001)
    }

    func testWindowScalingAndLetterboxDetection() {
        XCTAssertEqual(CaptureGeometry.pixels(window, scale: 2), pixels)
        XCTAssertEqual(CaptureGeometry.pixels(window, scale: .nan), window)
        XCTAssertEqual(CaptureGeometry.pixels(CGSize(width: 1920, height: 1080), scale: 2),
                       CGSize(width: 1920, height: 1080))
        XCTAssertEqual(CaptureGeometry.pixels(CGSize(width: 720, height: 1280), scale: 2),
                       CGSize(width: 1080, height: 1920))
        XCTAssertTrue(CaptureGeometry.fills(pixels, content: CGRect(origin: .zero, size: window)))
        XCTAssertTrue(CaptureGeometry.fills(pixels, content: CGRect(x: 0, y: 0, width: 800, height: 449)))
        XCTAssertFalse(CaptureGeometry.fills(pixels, content: CGRect(x: 200, y: 0, width: 400, height: 450)))
        XCTAssertFalse(CaptureGeometry.fills(pixels, content: .zero))
    }

    @MainActor
    func testWindowCursorPickerCoordinateConversionAndZOrderHitTesting() {
        let qPt = WindowCursorPicker.quartzPoint(fromCocoa: CGPoint(x: 420, y: 700), primaryScreenHeight: 1000)
        XCTAssertEqual(qPt.x, 420, accuracy: 0.001)
        XCTAssertEqual(qPt.y, 300, accuracy: 0.001)

        let back = WindowCursorPicker.cocoaRect(fromQuartz: CGRect(x: 100, y: 200, width: 500, height: 300),
                                                primaryScreenHeight: 1000)
        XCTAssertEqual(back, CGRect(x: 100, y: 500, width: 500, height: 300))

        let backWin = WindowCursorPicker.Candidate(id: 10, frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
        let frontWin = WindowCursorPicker.Candidate(id: 20, frame: CGRect(x: 200, y: 150, width: 500, height: 400))
        let sideWin = WindowCursorPicker.Candidate(id: 30, frame: CGRect(x: -800, y: 50, width: 700, height: 500))
        let candidates = [backWin, frontWin, sideWin]

        // Overlapping point picks frontmost Z-order candidate (ignoring unlisted ID 99).
        XCTAssertEqual(
            WindowCursorPicker.hitTest(quartzPoint: CGPoint(x: 350, y: 250),
                                       zOrderedIDs: [99, 20, 10, 30], candidates: candidates),
            20
        )
        // Reversed Z-order picks 10 when 10 is in front of 20.
        XCTAssertEqual(
            WindowCursorPicker.hitTest(quartzPoint: CGPoint(x: 350, y: 250),
                                       zOrderedIDs: [10, 20, 30], candidates: candidates),
            10
        )
        // Secondary display on the left (negative X) hits cleanly.
        XCTAssertEqual(
            WindowCursorPicker.hitTest(quartzPoint: CGPoint(x: -400, y: 200),
                                       zOrderedIDs: [20, 10, 30], candidates: candidates),
            30
        )
        // Point outside all windows returns nil.
        XCTAssertNil(
            WindowCursorPicker.hitTest(quartzPoint: CGPoint(x: 1500, y: 900),
                                       zOrderedIDs: [20, 10, 30], candidates: candidates)
        )

        XCTAssertTrue(CaptureWindow.matchesMeetingKeywords(appName: "Google Chrome", windowTitle: "Meet - Weekly Standup"))
        XCTAssertTrue(CaptureWindow.matchesMeetingKeywords(appName: "zoom.us", windowTitle: "Zoom Meeting"))
        XCTAssertFalse(CaptureWindow.matchesMeetingKeywords(appName: "Finder", windowTitle: "Downloads"))
    }

    func testSuspendAndResumeCannotRedisplayInFlightFrame() {
        let gate = CaptureVideoState()
        gate.configure(window: window, pixels: pixels)
        XCTAssertFalse(gate.canDisplay(0))
        XCTAssertFalse(gate.receivedVideo)
        XCTAssertTrue(gate.admit(0, pixels: pixels, content: nil))
        XCTAssertTrue(gate.receivedVideo)
        XCTAssertTrue(gate.admit(0.05, pixels: pixels, content: nil))
        XCTAssertTrue(gate.canDisplay(0))
        gate.invalidate()
        XCTAssertFalse(gate.canDisplay(0.05))
        XCTAssertFalse(gate.matches(window))
        XCTAssertFalse(gate.admit(0.05, pixels: pixels, content: nil))
        XCTAssertTrue(gate.admit(0.1, pixels: pixels, content: nil))
        XCTAssertFalse(gate.canDisplay(0.05))
        XCTAssertTrue(gate.canDisplay(0.1))
        gate.setVisible(false)
        XCTAssertFalse(gate.admit(0.2, pixels: pixels, content: nil))
        gate.setVisible(true)
        XCTAssertFalse(gate.canDisplay(0.1))
        XCTAssertTrue(gate.admit(0.3, pixels: pixels, content: nil))
        XCTAssertTrue(gate.matches(window))
    }

    func testResizeWaitsForOutputInNewGeometry() {
        let gate = CaptureVideoState()
        gate.configure(window: window, pixels: pixels)
        XCTAssertTrue(gate.admit(0, pixels: pixels, content: nil))
        let newWindow = CGSize(width: 900, height: 900)
        let newPixels = CGSize(width: 1800, height: 1800)
        XCTAssertFalse(gate.matches(newWindow))
        gate.configure(window: newWindow, pixels: newPixels)
        XCTAssertFalse(gate.canDisplay(0))
        XCTAssertFalse(gate.admit(0.1, pixels: pixels, content: nil))
        XCTAssertFalse(gate.admit(0.2, pixels: newPixels, content: CGRect(origin: .zero, size: window)))
        XCTAssertFalse(gate.matches(newWindow))
        XCTAssertTrue(gate.admit(0.3, pixels: newPixels, content: CGRect(origin: .zero, size: newWindow)))
        XCTAssertTrue(gate.matches(newWindow))
        XCTAssertFalse(gate.canDisplay(0))
        XCTAssertTrue(gate.canDisplay(0.3))
    }

    func testStopIsTerminalEvenWithQueuedCallbacks() {
        let gate = CaptureVideoState()
        gate.configure(window: window, pixels: pixels)
        XCTAssertFalse(gate.admit(.nan, pixels: pixels, content: nil))
        XCTAssertFalse(gate.admit(-1, pixels: pixels, content: nil))
        XCTAssertTrue(gate.admit(0, pixels: pixels, content: nil))
        gate.stop()
        gate.setVisible(true)
        gate.configure(window: window, pixels: pixels)
        XCTAssertFalse(gate.active)
        XCTAssertFalse(gate.canDisplay(0))
        XCTAssertFalse(gate.admit(1, pixels: pixels, content: nil))
        XCTAssertFalse(gate.matches(window))
    }

    func testOverlayHidesUnderOtherWindowsIncludingFloatingPanels() {
        let rect = CGRect(origin: .zero, size: window)
        func visible(_ layer: Int, owner: pid_t, bounds: CGRect) -> Bool {
            let row: [String: Any] = [kCGWindowLayer as String: layer, kCGWindowOwnerPID as String: owner,
                                      kCGWindowBounds as String: bounds.dictionaryRepresentation]
            return CaptureGeometry.uncovered(rect, stack: [row], ownPID: 7)
        }
        XCTAssertTrue(visible(3, owner: 7, bounds: rect))
        XCTAssertFalse(visible(0, owner: 7, bounds: rect))
        XCTAssertFalse(visible(0, owner: 8, bounds: rect))
        XCTAssertFalse(visible(3, owner: 8, bounds: rect))
        XCTAssertTrue(visible(0, owner: 8, bounds: rect.offsetBy(dx: 800, dy: 0)))
        XCTAssertFalse(CaptureGeometry.uncovered(rect, stack: [[:]], ownPID: 7))
    }
}
