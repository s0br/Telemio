import Foundation
import IOKit.ps

/// A 1 ms upper bound for each rank through one second, then a separate
/// overflow bucket. Work and storage are independent of session length.
struct ReceiptHistogram {
    private var bins = Array(repeating: 0, count: 1001)
    private var count = 0
    private var within = 0
    private var overflow = 0

    mutating func observe(_ ms: Double) {
        guard ms.isFinite, ms >= 0 else { return }
        count += 1
        if ms <= 100 { within += 1 }
        if ms > 1000 { overflow += 1 }
        else { bins[Int(ms.rounded(.up))] += 1 }
    }

    func summary() -> LiveMetrics.WholeRunPTS {
        func upper(_ percentile: Int) -> Int? {
            guard count > 0 else { return nil }
            var rank = (count * percentile + 99) / 100
            for (ms, n) in bins.enumerated() {
                rank -= n
                if rank <= 0 { return ms }
            }
            return nil
        }
        return .init(count: count, within100MS: within, over1000MS: overflow,
                     p50UpperMS: upper(50), p95UpperMS: upper(95))
    }
}

extension LiveMetrics {
    struct WholeRunPTS: Codable, Sendable {
        let count: Int
        let within100MS: Int
        let over1000MS: Int
        let p50UpperMS: Int?
        let p95UpperMS: Int?
    }

    /// Values describe this process and its power source only. Names, raw
    /// hardware identifiers, clock origins and input content are excluded.
    struct Resources: Codable, Sendable {
        let osMajor: Int
        let osMinor: Int
        let architecture: String
        let residentBytes: UInt64?
        let peakResidentBytes: Int?
        let power: String
        let lowPowerMode: Bool

        init() {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            osMajor = os.majorVersion
            osMinor = os.minorVersion
            #if arch(arm64)
            architecture = "arm64"
            #else
            architecture = "other"
            #endif
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            var usage = rusage()
            peakResidentBytes = getrusage(RUSAGE_SELF, &usage) == 0 && usage.ru_maxrss > 0 ? usage.ru_maxrss : nil
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            residentBytes = status == KERN_SUCCESS && info.resident_size > 0 ? info.resident_size : nil
            if let sources = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
               let value = IOPSGetProvidingPowerSourceType(sources)?.takeUnretainedValue() {
                switch value as String {
                case kIOPSACPowerValue: power = "AC"
                case kIOPSBatteryPowerValue: power = "battery"
                case "UPS Power": power = "UPS"
                default: power = "unknown"
                }
            } else { power = "unknown" }
        }
    }

    struct Features: Codable, Sendable {
        let hud: Bool
        let overlay: Bool
        let pose: Bool
        let speech: Bool
        let speechHasFinal: Bool
    }
}

#if DEBUG
import AppKit
import CoreVideo

/// Enabled only for an explicitly chosen QA fixture. A tiny center sample
/// distinguishes its white target from black. No pixels leave this function.
final class HardwareFlash: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [(stamp: Double, lit: Bool)] = []
    private var edges: [Double] = []
    private var count = 0

    @MainActor static func permitted(_ window: CaptureWindow) -> HardwareFlash? {
        guard FixtureMetricsProbe.stimulus(window.title) == "flash-click",
              FixtureMetricsProbe.eligible(arguments: Array(CommandLine.arguments.dropFirst()),
                  owner: NSRunningApplication(processIdentifier: window.ownerPID)?.bundleIdentifier,
                  title: window.title) else { return nil }
        return HardwareFlash()
    }

    func observe(_ buffer: CVPixelBuffer, at time: Double) {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w >= 20, h >= 20, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let row = h / 2 * CVPixelBufferGetBytesPerRow(buffer)
        var bright = 0
        for column in [w / 2 - w / 20, w / 2, w / 2 + w / 20] {
            let p = base.advanced(by: row + column * 4).assumingMemoryBound(to: UInt8.self)
            if p[0] > 220 && p[1] > 220 && p[2] > 220 { bright += 1 }
        }
        observe(lit: bright >= 2, at: time)
    }

    func observe(lit: Bool, at time: Double) {
        lock.withLock {
            guard time.isFinite, time >= 0, time > (states.last?.stamp ?? -1) else { return }
            // Never count a partial flash at startup or across a video stall.
            if let prior = states.last, !prior.lit, lit, time - prior.stamp <= 0.2 {
                count += 1
                edges.append(time)
                if edges.count > 24 { edges.removeFirst() }
            }
            states.append((time, lit))
            if states.count > 64 { states.removeFirst() }
        }
    }

    func state(at stamp: Double) -> Bool? {
        lock.withLock { states.last { $0.stamp == stamp }?.lit }
    }

    func recent() -> (count: Int, edges: [Double]) { lock.withLock { (count, edges) } }
}

/// Clock and input checks for the supervised monitor. Only aggregate counters
/// and relative skew are encoded. Keep display coordinates, origins, raw pitch,
/// content, individual event times and identifiers local to this capture.
struct HardwareMonitor {
    struct Channel: Codable, Sendable {
        var windows = 0, audible = 0, pitched = 0, gaps = 0, wrongSource = 0
        var tone200 = 0, tone320 = 0
    }
    struct Sync: Codable, Sendable {
        var flashes = 0, clicks = 0, pairs = 0, within150MS = 0
        var meanSignedMS: Double?
        var absoluteMS: LiveMetrics.WholeRunPTS?
    }
    struct Snapshot: Codable, Sendable {
        var observations = 0, clockSamples = 0, clockRegressions = 0
        var maximumClockDriftMS = 0.0
        var visible = false
        var hiddenSamples = 0, displayMoves = 0, windowMoves = 0, resizes = 0
        var app: Channel?
        var mic: Channel?
        var sync: Sync?
    }

    private struct ChannelState {
        var counts = Channel()
        var last: VoicePoint?
        var audible = false

        mutating func update(_ trace: VoiceTrace, expected: VoicePoint.Source, pulse: Bool) -> [Double] {
            var onsets: [Double] = []
            // The trace is ordered and bounded. Do not recount the preceding
            // 12 seconds each time the metrics panel is sampled.
            let newest = last?.time ?? -1
            let tail = trace.points.reversed().prefix { $0.time > newest }
            for point in tail.reversed() {
                if point.source != expected { counts.wrongSource += 1 }
                let contiguous = last.map { point.follows($0) } == true
                if last != nil && !contiguous { counts.gaps += 1 }
                let active = point.quiet(below: -42) == false
                if active { counts.audible += 1 }
                if let hz = point.usablePitch {
                    counts.pitched += 1
                    if abs(hz - 200) <= 2 { counts.tone200 += 1 }
                    if abs(hz - 320) <= 4 { counts.tone320 += 1 }
                }
                if pulse && contiguous && !audible && active { onsets.append(point.refinedQuietEnd) }
                audible = active
                last = point
                counts.windows += 1
            }
            return onsets
        }
    }

    private var state = Snapshot()
    private var app = ChannelState(), mic = ChannelState()
    private var screen: CGRect?, rect: CGRect?
    private var initialOffset: Double?, lastCapture: Double?
    private var lastFlash = -1.0
    private var pendingLight: [Double] = [], pendingSound: [Double] = []
    private var errors = ReceiptHistogram()

    @MainActor mutating func snapshot(session: Session, window: CaptureWindow,
                                      elapsed: Double, flash: HardwareFlash?) -> Snapshot {
        let bounds = session.capture.currentFrame(window)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let display = bounds.flatMap { rect in
            NSScreen.screens.first { $0.frame.contains(CGPoint(x: rect.midX, y: top - rect.midY)) }?.frame
        }
        return sample(elapsed: elapsed, capture: session.capture.elapsed(), window: bounds, display: display,
                      application: session.appAudio ? session.voice : nil,
                      microphone: session.micAudio ? session.microphone : nil, flash: flash)
    }

    mutating func sample(elapsed: Double, capture: Double?, window: CGRect?, display: CGRect?,
                         application: VoiceTrace? = nil, microphone: VoiceTrace? = nil,
                         flash: HardwareFlash? = nil) -> Snapshot {
        state.observations += 1
        if let capture, capture.isFinite, elapsed.isFinite, capture >= 0 {
            let delta = capture - elapsed
            if let origin = initialOffset {
                state.maximumClockDriftMS = max(state.maximumClockDriftMS, abs(delta - origin) * 1000)
            } else { initialOffset = delta }
            if let lastCapture, capture < lastCapture { state.clockRegressions += 1 }
            lastCapture = capture
            state.clockSamples += 1
        }
        state.visible = window != nil && display != nil
        if let display, let window {
            if let screen, screen != display { state.displayMoves += 1 }
            if let rect {
                if rect.origin != window.origin { state.windowMoves += 1 }
                if rect.size != window.size { state.resizes += 1 }
            }
            screen = display
            rect = window
        } else { state.hiddenSamples += 1 }
        if let microphone {
            _ = mic.update(microphone, expected: .microphone, pulse: false)
            state.mic = mic.counts
        }
        if let application {
            let sounds = app.update(application, expected: .application, pulse: flash != nil)
            state.app = app.counts
            if let flash { pair(flash.recent(), with: sounds) }
        }
        return state
    }

    private mutating func pair(_ light: (count: Int, edges: [Double]), with sound: [Double]) {
        var sync = state.sync ?? Sync()
        sync.flashes = light.count
        sync.clicks += sound.count
        pendingLight += light.edges.filter { $0 > lastFlash }
        if let newest = light.edges.last { lastFlash = newest }
        pendingSound += sound
        // One pulse per second. A delay beyond 400 ms is a miss. Retain
        // unmatched edges over the 1 Hz reporting boundary, never pair twice.
        while let lit = pendingLight.first, let click = pendingSound.first {
            let delta = (click - lit) * 1000
            if delta < -400 { pendingSound.removeFirst(); continue }
            if delta > 400 { pendingLight.removeFirst(); continue }
            sync.pairs += 1
            if abs(delta) <= 150 { sync.within150MS += 1 }
            let mean = sync.meanSignedMS ?? 0
            sync.meanSignedMS = mean + (delta - mean) / Double(sync.pairs)
            errors.observe(abs(delta))
            pendingLight.removeFirst()
            pendingSound.removeFirst()
        }
        if pendingLight.count > 24 { pendingLight.removeFirst(pendingLight.count - 24) }
        if pendingSound.count > 24 { pendingSound.removeFirst(pendingSound.count - 24) }
        sync.absoluteMS = errors.summary()
        state.sync = sync
    }
}
#endif
