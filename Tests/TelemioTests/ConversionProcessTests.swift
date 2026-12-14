import Foundation
import XCTest
@testable import Telemio

final class ConversionProcessTests: XCTestCase {
    private func fixture() throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Direct child only. Inherit ignored TERM across exec, with no orphan shell.
        child.arguments = ["-c", "trap '' TERM; exec /bin/sleep 8"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        return child
    }

    func testNonresponsiveConversionStopsInBoundedTime() async throws {
        let child = try fixture()
        defer { ConversionProcess.stop(child) }
        let start = ContinuousClock.now
        do {
            try await ConversionProcess.wait(child, output: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                             stall: .milliseconds(150))
            XCTFail("expected stalled encoder")
        } catch ConversionProcess.Failure.stalled {}
        XCTAssertFalse(child.isRunning)
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
    }

    func testNoBlockingWaitIfDecoderClosesPipeButDoesNotExit() throws {
        let child = try fixture()
        defer { ConversionProcess.stop(child) }
        XCTAssertThrowsError(try ConversionProcess.finishPipe(child, timeout: .milliseconds(100)))
        ConversionProcess.stop(child, graceMS: 40)
        XCTAssertFalse(child.isRunning)
    }
}
