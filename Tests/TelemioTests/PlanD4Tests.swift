#if DEBUG
import AppKit
import XCTest
@testable import Telemio

final class PlanD4Tests: XCTestCase {
    @MainActor func testBrokenChecksAndMissingDesktopOutcomesCannotPass() async throws {
        let run = try WorkflowJourney()
        defer { run.clean() }
        try run.check("first", true)
        XCTAssertThrowsError(try run.check("deliberateFailure", false)) { error in
            XCTAssertEqual((error as? WorkflowJourney.Failure)?.stage, "deliberateFailure")
        }
        XCTAssertEqual(run.checks, ["first"])
        XCTAssertThrowsError(try run.validate(desktop: false))
        XCTAssertThrowsError(try run.validate(desktop: true))
        XCTAssertThrowsError(try ScenarioAssertions.require(false))
        XCTAssertThrowsError(try ScenarioAssertions.checkSeek(request: -1, playhead: -1, frame: -1))
        XCTAssertThrowsError(try ScenarioAssertions.checkSeek(request: 5, playhead: 5, frame: 5))
        XCTAssertThrowsError(try ScenarioAssertions.checkSeek(request: 2, playhead: .infinity, frame: 2))
    }

    @MainActor func testBlankClippedUnchangedAndUndecodableSnapshotsFail() throws {
        let dark = [Int](repeating: 5, count: 32)
        let light = [Int](repeating: 175, count: 32)
        XCTAssertThrowsError(try ScenarioAssertions.checkPixels([], previous: nil))
        XCTAssertThrowsError(try ScenarioAssertions.checkPixels(dark, previous: nil))
        XCTAssertThrowsError(try ScenarioAssertions.checkPixels(dark + light, previous: dark + light))
        XCTAssertThrowsError(try ScenarioAssertions.checkPixels(dark + light, previous: light))
        XCTAssertNoThrow(try ScenarioAssertions.checkPixels(dark + light, previous: light + dark))
        XCTAssertThrowsError(try ScenarioAssertions.snapshot(Data([0, 1, 2]), minWidth: 1, minHeight: 1))
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64,
                                            bitsPerComponent: 8, bytesPerRow: 4*96,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let ptr = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
        for i in 0..<96*64 {
            let value: UInt8 = i % 96 < 48 ? 0 : 220
            ptr[i*4] = value
            ptr[i*4+1] = value
            ptr[i*4+2] = value
            ptr[i*4+3] = 255
        }
        let image = try XCTUnwrap(bitmap.makeImage())
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let valid = try ScenarioAssertions.snapshot(png, minWidth: 96, minHeight: 64)
        XCTAssertEqual(valid.count, 96*64)
        XCTAssertThrowsError(try ScenarioAssertions.snapshot(png, minWidth: 97, minHeight: 64))
        XCTAssertThrowsError(try ScenarioAssertions.snapshot(png, minWidth: 96, minHeight: 64, previous: valid))
    }

    @MainActor func testCancelledWaitCannotBeMistakenForTimeoutOrSuccess() async throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        let task = Task { @MainActor in
            try await ScenarioAssertions.until(s, timeoutMS: 1000) { true }
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("A cancelled journey cannot pass")
        } catch is CancellationError {}
        try await ScenarioAssertions.until(s) { s.mode == .idle }
    }

    @MainActor func testFixtureDriverRunsTheActualChangedWorkflowAndChecksFailureBranches() async throws {
        guard FFmpegAudio.installed != nil else { throw XCTSkip("FFmpeg required to generate the local fixture") }
        let run = try WorkflowJourney()
        defer { run.clean() }
        try await run.model()
        try run.validate(desktop: false)
        XCTAssertThrowsError(try run.validate(desktop: true))
        XCTAssertTrue(run.checks.contains("staleExport"))
        XCTAssertTrue(run.checks.contains("reactionRestored"))
        XCTAssertTrue(run.checks.contains("anchorCleared"))
        XCTAssertFalse(run.checks.contains("reactions.snapshot"))
    }
    private func grid(_ n: Int) -> [FaceSample] {
        (0..<n).map { i in
            let x = Double(i % 4) / 4 + 0.02, y = Double(i / 4) / 4 + 0.02
            return FaceSample(id: 700_000 + i, box: CGRect(x: x, y: y, width: 0.17, height: 0.15),
                              points: [.zero], quality: 0.85, brow: nil, eye: nil, mouth: nil)
        }
    }

    private final class Wakeups: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0
        func increment() { lock.withLock { total += 1 } }
        var count: Int { lock.withLock { total } }
    }

    func testExactCaptureWorkerMailboxAndReceiptCountersUnderCoalescing() throws {
        for n in [1, 5, 7, 16] {
            let faces = grid(n)
            let clock = CaptureClock()
            let timing = CaptureTiming()
            let wakeups = Wakeups()
            let mailbox = LiveMailbox { wakeups.increment() }
            // Inject 300 ingress callbacks per workload. The busy worker
            // cannot accept every fourth. The UI drains every fifth.
            for i in 1...300 {
                let admitted = !i.isMultiple(of: 4)
                let pts = 120 + Double(i) / 30
                let stamp = clock.observe(pts, screenAccepted: admitted, host: pts + 0.005)
                timing.input(frame: admitted ? stamp : nil, host: pts + 0.005, presentation: pts)
                if admitted {
                    let frame = AnalysisFrame(time: stamp, faces: faces, sourceEpoch: 1)
                    timing.analyzed(frame: stamp, host: pts + 0.012)
                    timing.processed(host: pts + 0.013)
                    mailbox.send(.init(frame: frame, events: [], suggestion: nil, costMS: 7), aspect: 1)
                }
                if i.isMultiple(of: 5) {
                    let stale = i.isMultiple(of: 50)
                    let latest = mailbox.take(accepting: { _ in !stale })
                    if stale { XCTAssertNil(latest); continue }
                    let entry = try XCTUnwrap(latest)
                    XCTAssertEqual(entry.packet.frame.faces.map(\.id), faces.map(\.id))
                    let expected = Double(i - (admitted ? 1 : 2)) / 30
                    XCTAssertEqual(entry.packet.frame.time, expected, accuracy: 1e-8)
                    XCTAssertNotNil(timing.receive(entry.packet.frame.time, host: pts + 0.02))
                }
            }
            let counts = mailbox.stats()
            let receipts = timing.snapshot(at: 131)
            XCTAssertEqual(clock.stats().input, 300)
            XCTAssertEqual(clock.stats().dropped, 75)
            XCTAssertEqual(receipts.workerCompletions, 225)
            XCTAssertEqual(wakeups.count, 60)
            XCTAssertEqual(counts.offered, 225)
            XCTAssertEqual(counts.replaced, 165)
            XCTAssertEqual(counts.stale, 6)
            XCTAssertEqual(counts.received, 54)
            XCTAssertTrue(counts.balanced)
            XCTAssertEqual(receipts.timedReceipts, counts.received)
            XCTAssertEqual(receipts.wholeRunPTS?.count, counts.received)
            XCTAssertEqual(receipts.wholeRunPTS?.within100MS, counts.received)
            XCTAssertFalse(counts.pending)
        }
    }
}
#endif
