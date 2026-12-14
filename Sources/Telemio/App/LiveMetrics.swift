import Foundation

/// Allow-list of aggregate measurements. No source identifiers, labels, text,
/// tracks, clock origins, media or per-sample values cross this boundary.
struct LiveMetrics: Codable, Sendable {
    let schemaVersion: Int
    let kind: String
    let thermal: String
    let elapsedSeconds: Double?
    let capture: Capture?
    let uiAnalysisCount: Int
    let analysisMS: Distribution?
    let recentVideo: VideoCoverage?
    let appAudio: AudioCoverage?
    let microphone: AudioCoverage?
    let replayEnabled: Bool
    let replay: Replay?
    var mailbox: Mailbox?
    var resources: Resources?
    var features: Features?

    struct Mailbox: Codable, Sendable {
        var offered = 0
        var replaced = 0
        var received = 0
        var stale = 0
        var pending = false

        var balanced: Bool { offered == replaced + received + stale + (pending ? 1 : 0) }
    }

    struct Omissions: Codable, Sendable {
        var invalidSamples = 0
        var blankOrSuspended = 0
        var inactiveOrIdle = 0
        var admissionRejected = 0
        var workerInvalidated = 0
        var missingAnalysis = 0
        var timestampGapsOver100MS = 0
    }

    /// Nearest-rank percentiles, matching the live inspector. Counts are
    /// explicit because comparable presentation timestamps can be sparse.
    struct Distribution: Codable, Sendable {
        let count: Int
        let p50: Double
        let p95: Double

        init?(_ samples: [Double]) {
            let sorted = samples.filter { $0.isFinite && $0 >= 0 }.sorted()
            guard !sorted.isEmpty else { return nil }
            count = sorted.count
            p50 = sorted[(count - 1) / 2]
            p95 = sorted[Int(ceil(Double(count) * 0.95)) - 1]
        }
    }

    struct Capture: Codable, Sendable {
        let input: Int
        let busyDrops: Int
        let delivery: Delivery
        let appAudioPackets: AudioPackets?
        let microphonePackets: AudioPackets?
        var displayScale: Double?
    }

    /// Counts nonempty sample buffers at the conversion queue. These are
    /// distinct from the 100 ms analysis windows shown by the inspector.
    struct AudioPackets: Codable, Sendable {
        var offered = 0
        var busyDrops = 0
        var inFlight = 0
        var delivered = 0
        var skipped = 0

        var balanced: Bool {
            (0...8).contains(inFlight) && offered == busyDrops + inFlight + delivered + skipped
        }
    }

    struct Delivery: Codable, Sendable {
        let workerCompletions: Int
        let timedReceipts: Int
        let sinceLastUIReceiptMS: Double?
        let callbackToUIMS: Distribution?
        let framePTSToUIMS: Distribution?
        let rates: Rates?
        var omissions: Omissions?
        var callbackToAnalysisMS: Distribution?
        var analysisToUIMS: Distribution?
        var receiptToOverlayDrawMS: Distribution?
        var callbackToOverlayDrawMS: Distribution?
        var wholeRunPTS: WholeRunPTS?
        var videoInFlight: Int? = nil
        var peakVideoInFlight: Int? = nil
        var pendingTimingDepth: Int? = nil
    }

    struct Rates: Codable, Sendable {
        let seconds: Double
        let inputFPS: Double
        let workerFPS: Double
        let uiFPS: Double
    }

    /// Counts refer to the inspector's recent three seconds of delivered
    /// frames. A detected face with only a bounding box has no landmarks.
    struct VideoCoverage: Codable, Sendable {
        let frames: Int
        let framesWithFaces: Int
        let framesWithLandmarks: Int
        let peakFaces: Int
        let framesWithPoses: Int?
        let previewLagMS: Double?

        init?(_ trace: [AnalysisFrame], at now: Double, posture: Bool, previewTime: Double?) {
            let recent = trace.filter { $0.time > now - 3 && $0.time <= now }
            guard let newest = recent.last else { return nil }
            frames = recent.count
            framesWithFaces = recent.filter { !$0.faces.isEmpty }.count
            framesWithLandmarks = recent.filter { $0.faces.contains(where: \.hasLandmarks) }.count
            peakFaces = recent.map { $0.faces.count }.max() ?? 0
            framesWithPoses = posture ? recent.filter { !$0.poses.isEmpty }.count : nil
            previewLagMS = previewTime.flatMap {
                $0.isFinite && $0 >= 0 && $0 <= newest.time ? (newest.time - $0) * 1_000 : nil
            }
        }
    }

    /// Counts in the inspector's trailing 12 seconds. A disabled input
    /// is omitted. An enabled input with no delivered windows has count 0.
    struct AudioCoverage: Codable, Sendable {
        let windows: Int
        let withPitch: Int
        let withLevel: Int

        init(_ trace: VoiceTrace, at time: Double) {
            let points = trace.recent(at: time, span: 12)
            windows = points.count
            withPitch = points.filter { $0.pitchHz?.isFinite == true }.count
            withLevel = points.filter { $0.levelDB?.isFinite == true }.count
        }
    }

    struct Replay: Codable, Sendable {
        let retainedFrames: Int
        let mediaSpanSeconds: Double
        let dropped: Int

        init(_ window: RollingReplay.Window) {
            retainedFrames = window.count
            mediaSpanSeconds = window.range.upperBound - window.range.lowerBound
            dropped = window.dropped
        }
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

extension Session {
    /// Polling this on the main actor does not take a mailbox entry or
    /// register a UI receipt. Stop freezes one value before clearing media.
    func liveMetricsSnapshot() -> LiveMetrics? {
        guard mode == .live else { return nil }
        if liveEnded { return finalLiveMetrics }
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        let elapsed = capture.elapsed()
        let now = elapsed ?? time
        let current = currentFrame.map { capture.canDisplay($0.time) } == true
        return LiveMetrics(
            schemaVersion: 1, kind: "live", thermal: thermal, elapsedSeconds: elapsed,
            capture: capture.metrics(), uiAnalysisCount: performance.shown,
            analysisMS: .init(performance.samples),
            recentVideo: current ? .init(trace, at: now, posture: postureEnabled,
                                         previewTime: livePreview?.frame.time) : nil,
            appAudio: appAudio ? .init(voice, at: now) : nil,
            microphone: micAudio ? .init(microphone, at: now) : nil,
            replayEnabled: rollingReplay != nil,
            replay: rollingReplay?.window().map(LiveMetrics.Replay.init),
            mailbox: liveMailboxStats, resources: elapsed == nil ? nil : .init(),
            features: .init(hud: showHUD, overlay: liveOverlayEnabled, pose: postureEnabled,
                            speech: transcribeApp, speechHasFinal: speechHasFinal))
    }
}

#if DEBUG
import AppKit

/// This probe cannot request a permission or choose a source. It starts only
/// once normal interactive capture has succeeded for the test app's own window.
@MainActor
final class FixtureMetricsProbe {
    private var monitor = HardwareMonitor()
    var flash: HardwareFlash?
    struct Sample: Codable, Sendable {
        let schemaVersion: Int
        let kind: String
        let second: Int
        let elapsedSeconds: Double
        let metrics: LiveMetrics
        let runID: UUID
        let stimulus: String?
        var health: HardwareMonitor.Snapshot? = nil
    }

    struct End: Codable {
        let schemaVersion: Int
        let kind: String
        let runID: UUID
        let reason: String
    }

    static func stimulus(_ title: String) -> String? {
        let fields = title.components(separatedBy: " — ")
        guard fields.count >= 3, fields.last == "Telemio QA Fixture" else { return nil }
        let value = fields[fields.count - 2]
        let allowed = ["movie-audio", "movie-muted", "flash-click"] + (1...16).map { "tiles-\($0)" }
        return allowed.contains(value) ? value : nil
    }

    static func permits(_ window: CaptureWindow) -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.contains("--qa-live-metrics") else { return true }
        return eligible(arguments: args, owner: NSRunningApplication(processIdentifier: window.ownerPID)?.bundleIdentifier,
                        title: window.title) && stimulus(window.title) != nil
    }

    static func eligible(arguments: [String], owner: String?, title: String) -> Bool {
        arguments == ["--qa-live-metrics"] && owner == "dev.telemio.fixture-window"
            && title.hasSuffix("— Telemio QA Fixture")
    }

    static func start(window: CaptureWindow, now: Double) -> FixtureMetricsProbe? {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args == ["--qa-live-metrics"],
              eligible(arguments: args,
                       owner: NSRunningApplication(processIdentifier: window.ownerPID)?.bundleIdentifier,
                       title: window.title) else { return nil }
        return FixtureMetricsProbe(started: now, stimulus: stimulus(window.title))
    }

    let runID = UUID()
    private let stimulus: String?
    private let started: Double
    private var last = 0
    private static let output = DispatchQueue(label: "Telemio.fixture.metrics", qos: .utility)
    private static let slot = DispatchSemaphore(value: 1)

    init(started: Double, stimulus: String? = nil) {
        self.started = started
        self.stimulus = stimulus
    }

    private static let endSlot = DispatchSemaphore(value: 1)

    func ended(interrupted: Bool) {
        let endSlot = Self.endSlot
        guard endSlot.wait(timeout: .now()) == .success else { return }
        let event = End(schemaVersion: 1, kind: "liveEnd", runID: runID,
                        reason: interrupted ? "interrupted" : "operator")
        Self.output.async {
            defer { endSlot.signal() }
            guard var data = try? JSONEncoder().encode(event) else { return }
            data.append(0x0A)
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
    }

    /// One sample per elapsed second, for up to an hour. A delayed UI never
    /// fabricates backfilled samples. Missing indices signal a gap to the reader.
    func sample(at host: Double, read: () -> LiveMetrics?) -> Sample? {
        let elapsed = host - started
        guard elapsed.isFinite, elapsed >= 1, elapsed < 3601, Int(elapsed) > last else { return nil }
        last = Int(elapsed)
        guard let metrics = read() else { return nil }
        return Sample(schemaVersion: 1, kind: "liveSample", second: last,
                      elapsedSeconds: elapsed, metrics: metrics, runID: runID, stimulus: stimulus)
    }

    func poll(at host: Double, session: Session, window: CaptureWindow) {
        guard var sample = sample(at: host, read: session.liveMetricsSnapshot),
              Self.slot.wait(timeout: .now()) == .success else { return }
        // Keep aggregation on the main actor, JSON and potentially blocked
        // writes off it. Never queue more than a single anonymous sample.
        sample.health = monitor.snapshot(session: session, window: window, elapsed: sample.elapsedSeconds, flash: flash)
        let slot = Self.slot
        Self.output.async { [sample] in
            defer { slot.signal() }
            guard var data = try? JSONEncoder().encode(sample) else { return }
            data.append(0x0A)
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
    }
}
#endif

import SwiftUI

/// Actual AppKit draw of a transparent companion view in the HUD window.
/// A hidden panel or coalesced frame contributes no synthetic measurement.
struct OverlayDrawProbe: NSViewRepresentable {
    let timing: CaptureTiming?
    let stamp: Double?
    final class Probe: NSView {
        weak var timing: CaptureTiming?
        var stamp: Double?
        override func draw(_ dirtyRect: NSRect) {
            guard let stamp, window?.isVisible == true else { return }
            timing?.drawn(frame: stamp, host: CACurrentMediaTime())
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        guard view.stamp != stamp || view.timing !== timing else { return }
        view.stamp = stamp
        view.timing = timing
        view.needsDisplay = true
    }
}
