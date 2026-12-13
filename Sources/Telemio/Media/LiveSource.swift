import ScreenCaptureKit
import QuartzCore
import AVFoundation

struct CaptureWindow: Identifiable {
    fileprivate let source: SCWindow
    let ownerPID: pid_t
    var id: CGWindowID { source.windowID }
    var frame: CGRect { source.frame }
    var title: String {
        let app = source.owningApplication?.applicationName ?? "Window"
        let name = source.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "\(app) (\(id))" : "\(app) — \(name)"
    }
}

private enum CaptureError: String, LocalizedError {
    case permission = "Allow screen recording in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen the app."
    case microphone = "Microphone input requires macOS 15 or newer and permission in System Settings."
    case closed = "The selected window is no longer available."
    case noVideo = "The selected window sent no usable video. Make sure it is visible and allows screen capture."
    case stopped = "macOS ended screen capture."
    var errorDescription: String? { rawValue }
}

@MainActor
final class LiveSource {
    private var stream: SCStream?
    private var output: WindowOutput?
    private var watcher: Task<Void, Never>?
    private var generation = 0

    func windows() async throws -> [CaptureWindow] {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw CaptureError.permission
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        return content.windows.compactMap { window -> CaptureWindow? in
            guard let owner = window.owningApplication,
                  owner.processID != ProcessInfo.processInfo.processIdentifier,
                  window.windowLayer == 0, !window.frame.isEmpty else { return nil }
            return CaptureWindow(source: window, ownerPID: owner.processID)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func currentFrame(_ window: CaptureWindow) -> CGRect? {
        guard let info = geometry(of: window), info.visible else { return nil }
        return info.frame
    }

    /// Check on presentation as well as ingress. Analysis may finish after the
    /// OS has blanked, resized or suspended a window.
    func canDisplay(_ time: Double) -> Bool {
        guard let output, let now = elapsed(), now - time < 1.5 else { return false }
        return output.video.canDisplay(time)
    }

    // A second browser window can share the selected window's owner PID.
    // Hide instead of painting private readouts over an obscuring window.
    func uncoveredFrame(_ window: CaptureWindow) -> CGRect? {
        guard let rect = currentFrame(window), output?.video.matches(rect.size) == true,
              let stack = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements],
                                                      window.id) as? [[String: Any]] else { return nil }
        return CaptureGeometry.uncovered(rect, stack: stack, ownPID: ProcessInfo.processInfo.processIdentifier)
            ? rect : nil
    }

    // A minimized window still exists. Hide the overlay but keep the capture
    // session available so it can resume when the window is restored.
    private func geometry(of window: CaptureWindow) -> (frame: CGRect, visible: Bool)? {
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.id) as? [[String: Any]],
              let row = info.first,
              row[kCGWindowOwnerPID as String] as? pid_t == window.ownerPID,
              let bounds = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
        return (rect, !rect.isEmpty && row[kCGWindowIsOnscreen as String] as? Bool == true)
    }

    func stats() -> (input: Int, dropped: Int) { output?.clock.stats() ?? (0, 0) }
    func elapsed() -> Double? { output?.clock.projected(at: CACurrentMediaTime()) }

    /// Call once when Session consumes this frame on the main actor. No
    /// SwiftUI rendering or monitor presentation time is included.
    func presentationSummary(at time: Double) -> String {
        output?.timing.receive(time, host: CACurrentMediaTime())?.summary ?? ""
    }

    func start(_ window: CaptureWindow, audio: (([Float], Double) -> Void)? = nil,
               microphone: (([Float], Double) -> Void)? = nil,
               frame: @escaping (CVPixelBuffer, Double) -> Void,
               failure: @escaping (String) -> Void) async throws {
        let token = generation + 1
        await stop()
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        guard CGPreflightScreenCaptureAccess() else { throw CaptureError.permission }
        guard let bounds = currentFrame(window) else { throw CaptureError.closed }
        if microphone != nil {
            guard #available(macOS 15.0, *), AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                throw CaptureError.microphone
            }
        }
        let filter = SCContentFilter(desktopIndependentWindow: window.source)
        let scale = CGFloat(filter.pointPixelScale)
        let sink = WindowOutput(frame: frame, audio: audio, microphone: microphone) { [weak self] message in
            self?.failed(token, message, failure)
        }
        let config = configuration(bounds.size, scale, sink)
        sink.video.configure(window: bounds.size, pixels: CGSize(width: config.width, height: config.height))
        let stream = SCStream(filter: filter, configuration: config, delegate: sink)
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.delivery)
        if sink.audio != nil {
            try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.delivery)
        }
        if #available(macOS 15.0, *), sink.microphone != nil {
            try stream.addStreamOutput(sink, type: .microphone, sampleHandlerQueue: sink.delivery)
        }
        self.stream = stream
        output = sink
        do {
            try await stream.startCapture()
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
        } catch {
            if generation == token { await stop() }
            else { try? await stream.stopCapture() }
            throw error
        }

        watcher = Task { [weak self] in
            var size = bounds.size
            let started = CACurrentMediaTime()
            do {
                while true {
                    try await Task.sleep(for: .milliseconds(200))
                    guard let self, generation == token else { return }
                    guard let next = self.geometry(of: window) else { throw CaptureError.closed }
                    sink.video.setVisible(next.visible)
                    if !sink.video.receivedVideo, CACurrentMediaTime() - started > 12 {
                        throw CaptureError.noVideo
                    }
                    if next.visible && next.frame.size != size {
                        size = next.frame.size
                        let update = configuration(size, scale, sink)
                        sink.video.configure(window: size, pixels: CGSize(width: update.width, height: update.height))
                        try await stream.updateConfiguration(update)
                    }
                }
            } catch {
                if !Task.isCancelled { self?.failed(token, error.localizedDescription, failure) }
            }
        }
    }

    private func configuration(_ size: CGSize, _ scale: CGFloat, _ sink: WindowOutput) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let pixels = CaptureGeometry.pixels(size, scale: scale)
        config.width = Int(pixels.width)
        config.height = Int(pixels.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.capturesAudio = sink.audio != nil
        if config.capturesAudio {
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 1
        }
        if #available(macOS 15.0, *) { config.captureMicrophone = sink.microphone != nil }
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true
        config.preservesAspectRatio = true
        return config
    }

    private func failed(_ token: Int, _ message: String, _ failure: (String) -> Void) {
        guard token == generation else { return }
        failure(message)
        Task { if token == generation { await stop() } }
    }

    func stop() async {
        generation += 1
        watcher?.cancel()
        watcher = nil
        let old = stream
        let sink = output
        stream = nil
        output = nil
        if let old, let sink {
            sink.video.stop()
            try? old.removeStreamOutput(sink, type: .screen)
            if sink.audio != nil { try? old.removeStreamOutput(sink, type: .audio) }
            if #available(macOS 15.0, *), sink.microphone != nil {
                try? old.removeStreamOutput(sink, type: .microphone)
            }
            try? await old.stopCapture()
            await sink.drain()
        }
    }
}

enum CaptureGeometry {
    static func pixels(_ size: CGSize, scale: CGFloat) -> CGSize {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return CGSize(width: 2, height: 2)
        }
        let density = scale.isFinite && scale > 0 ? scale : 1
        let factor = min(density, 1920 / max(size.width, size.height))
        return CGSize(width: max(2, (size.width * factor).rounded()),
                      height: max(2, (size.height * factor).rounded()))
    }

    static func uncovered(_ rect: CGRect, stack: [[String: Any]], ownPID: pid_t) -> Bool {
        for row in stack {
            guard let layer = row[kCGWindowLayer as String] as? Int else { return false }
            // Include other apps' floating panels, e.g. picture in picture,
            // while ignoring our own click-through HUD and system UI layers.
            if layer < 0 || layer >= Int(CGWindowLevelForKey(.mainMenuWindow)) { continue }
            if layer > 0, row[kCGWindowOwnerPID as String] as? pid_t == ownPID { continue }
            if row[kCGWindowAlpha as String] as? Double == 0 { continue }
            guard let value = row[kCGWindowBounds as String] as? NSDictionary,
                  let other = CGRect(dictionaryRepresentation: value) else { return false }
            if !rect.intersection(other).isEmpty { return false }
        }
        return true
    }

    // contentRect uses points. Compare the aspect ratio instead of assuming
    // any particular display density or ScreenCaptureKit downscale factor.
    static func fills(_ pixels: CGSize, content: CGRect?) -> Bool {
        guard let content else { return true }
        guard !content.isEmpty, !content.isInfinite, content.width > 0, content.height > 0 else { return false }
        let projected = pixels.width * content.height / content.width
        return abs(projected - pixels.height) <= max(3, pixels.height * 0.005)
    }
}

/// Serializes window changes (main), frame admission (capture queue), and
/// display checks. Only times from the current uninterrupted run are visible.
final class CaptureVideoState {
    private let lock = NSLock()
    private var window = CGSize.zero
    private var pixels = CGSize.zero
    private var visible = false
    private var ended = false
    private var first: Double?
    private var last: Double?

    var active: Bool { lock.withLock { !ended } }
    var receivedVideo: Bool { lock.withLock { last != nil } }

    func configure(window: CGSize, pixels: CGSize) {
        lock.withLock {
            self.window = window
            self.pixels = pixels
            visible = true
            first = nil
        }
    }

    func setVisible(_ value: Bool) {
        lock.withLock {
            visible = value
            if !visible { first = nil }
        }
    }

    func invalidate() { lock.withLock { first = nil } }
    func stop() { lock.withLock { ended = true; first = nil } }

    func admit(_ time: Double, pixels: CGSize, content: CGRect?) -> Bool {
        lock.withLock {
            guard !ended, visible, time.isFinite, time >= 0, time > (last ?? -1) else { return false }
            guard self.pixels == pixels, CaptureGeometry.fills(pixels, content: content) else {
                first = nil
                return false
            }
            first = first ?? time
            last = time
            return true
        }
    }

    func canDisplay(_ time: Double) -> Bool {
        lock.withLock {
            guard !ended, let first, let last else { return false }
            return time >= first && time <= last
        }
    }

    func matches(_ size: CGSize) -> Bool {
        lock.withLock { !ended && window == size && first != nil }
    }
}

private final class WindowOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let delivery = DispatchQueue(label: "Telemio.capture")
    private let worker = DispatchQueue(label: "Telemio.analysis", qos: .userInitiated)
    private let available = DispatchSemaphore(value: 1)
    private let frame: (CVPixelBuffer, Double) -> Void
    private let failure: @MainActor (String) -> Void
    let clock = CaptureClock()
    let video = CaptureVideoState()
    let timing = CaptureTiming()
    let audio: PCMDelivery?
    let microphone: PCMDelivery?

    init(frame: @escaping (CVPixelBuffer, Double) -> Void, audio: (([Float], Double) -> Void)?,
         microphone: (([Float], Double) -> Void)?, failure: @escaping @MainActor (String) -> Void) {
        let state = video
        self.audio = audio.map { PCMDelivery("app", state: state, deliver: $0, failure: failure) }
        self.microphone = microphone.map { PCMDelivery("mic", state: state, deliver: $0, failure: failure) }
        self.frame = frame
        self.failure = failure
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        video.stop()
        Task { @MainActor in failure(error.localizedDescription) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let arrived = CACurrentMediaTime()
        let pts = sample.presentationTimeStamp.seconds
        guard video.active, sample.isValid else { return }
        if type == .audio, let audio {
            guard pts.isFinite, sample.dataReadiness == .ready, sample.numSamples > 0 else { return }
            audio.offer(sample, at: clock.observe(pts))
            return
        }
        if #available(macOS 15.0, *), type == .microphone, let microphone {
            guard pts.isFinite, sample.dataReadiness == .ready, sample.numSamples > 0 else { return }
            microphone.offer(sample, at: clock.observe(pts))
            return
        }
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first, let raw = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return }
        switch status {
        case .blank, .suspended:
            video.invalidate()
            return
        case .stopped:
            video.stop()
            Task { @MainActor in failure(CaptureError.stopped.localizedDescription) }
            return
        case .complete: break
        default: return
        }
        guard pts.isFinite, sample.dataReadiness == .ready, let buffer = sample.imageBuffer else { return }
        let pixels = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let content = info[.contentRect] as? CGRect
            ?? (info[.contentRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        let accepted = available.wait(timeout: .now()) == .success
        let elapsed = max(0, clock.observe(pts, screenAccepted: accepted, host: arrived))
        let admitted = accepted && video.admit(elapsed, pixels: pixels, content: content)
        timing.input(frame: admitted ? elapsed : nil, host: arrived, presentation: pts)
        guard accepted else { return }
        guard admitted else { available.signal(); return }
        worker.async { [self] in
            defer { available.signal() }
            guard video.canDisplay(elapsed) else { return }
            autoreleasepool { frame(buffer, elapsed) }
            timing.processed(host: CACurrentMediaTime())
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            delivery.async { [worker] in worker.async { continuation.resume() } }
        }
        await audio?.drain()
        await microphone?.drain()
    }
}

/// Use the media timestamp only as a frame ID. The monotonic clock at callback
/// entry and UI receipt measures queueing, analysis, preview and mailbox delay.
/// A new instance belongs to each WindowOutput. No media is retained.
final class CaptureTiming {
    struct Measurement {
        let sourceAgeMS: Double?
        let sourceMedianMS: Double?
        let sourceP95MS: Double?
        let ageMS: Double
        let p50: Double
        let p95: Double
        let fps: (input: Double, processed: Double, ui: Double)?

        var summary: String {
            var label = String(format: "Capture callback → UI  %.0f ms · p50 %.0f · p95 %.0f", ageMS, p50, p95)
            if let sourceAgeMS, let sourceMedianMS, let sourceP95MS {
                label += String(format: "\nFrame PTS → UI  %.0f ms · p50 %.0f · p95 %.0f", sourceAgeMS, sourceMedianMS, sourceP95MS)
            }
            if let fps {
                label += String(format: "\nFPS  %.1f input · %.1f processed · %.1f UI", fps.input, fps.processed, fps.ui)
            }
            let thermal: String
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: thermal = "Nominal"
            case .fair: thermal = "Fair"
            case .serious: thermal = "Serious"
            case .critical: thermal = "Critical"
            @unknown default: thermal = "Unknown"
            }
            return label + "\nThermal state  " + thermal
        }
    }

    private let lock = NSLock()
    private var first: Double?
    private var pending: [(frame: Double, host: Double, pts: Double?)] = []
    private var sourceAges: [Double] = []
    private var ages: [Double] = []
    private var inputs: [Double] = [], completions: [Double] = [], receipts: [Double] = []

    // The configured input limit is 30 fps, so 128 times cover a 3 s window.
    private static func append(_ host: Double, to list: inout [Double]) {
        list.append(host)
        if list.count > 128 { list.removeFirst() }
    }

    func input(frame: Double?, host: Double, presentation: Double? = nil) {
        lock.withLock {
            first = first ?? host
            Self.append(host, to: &inputs)
            guard let frame else { return } // Count busy drops only at input.
            // Treat unrelated timebases and future timestamps as unavailable.
            let sameClock = presentation.flatMap { $0.isFinite && (0...10).contains(host - $0) ? $0 : nil }
            pending.append((frame, host, sameClock))
            if pending.count > 64 { pending.removeFirst() }
        }
    }

    func processed(host: Double) {
        lock.withLock { Self.append(host, to: &completions) }
    }

    func receive(_ time: Double, host: Double) -> Measurement? {
        let values: (ages: [Double], source: [Double], fps: (Double, Double, Double)?)? = lock.withLock {
            guard let first, let index = pending.firstIndex(where: { $0.frame == time }) else { return nil }
            let age = (host - pending[index].host) * 1000
            guard age.isFinite, age >= 0 else { return nil }
            let source: [Double]
            if let pts = pending[index].pts {
                sourceAges.append((host - pts) * 1000)
                if sourceAges.count > 300 { sourceAges.removeFirst() }
                source = sourceAges
            } else { source = [] }
            pending.removeFirst(index + 1) // Older frames were coalesced.
            ages.append(age)
            if ages.count > 300 { ages.removeFirst() }
            Self.append(host, to: &receipts)
            let span = min(host - first, 3)
            guard span >= 1 else { return (ages, source, nil) }
            func rate(_ times: [Double]) -> Double {
                Double(times.lazy.filter { $0 > host - span && $0 <= host }.count) / span
            }
            return (ages, source, (rate(inputs), rate(completions), rate(receipts)))
        }
        guard let values, let latest = values.ages.last else { return nil }
        // Sort on the calling UI thread after releasing the capture lock.
        let sorted = values.ages.sorted()
        let source = values.source.sorted()
        return Measurement(sourceAgeMS: values.source.last,
                           sourceMedianMS: source.isEmpty ? nil : source[(source.count - 1) / 2],
                           sourceP95MS: source.isEmpty ? nil : source[Int(ceil(Double(source.count) * 0.95)) - 1],
                           ageMS: latest, p50: sorted[(sorted.count - 1) / 2],
                           p95: sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1], fps: values.fps)
    }
}

/// ScreenCaptureKit supplies host-clock presentation timestamps. Count complete
/// video frames at ingress, even when analysis is busy. Audio advances elapsed
/// time during a still screen but never increments the video counters.
final class CaptureClock {
    private let lock = NSLock()
    private var origin: Double?
    private var latest: Double?
    private var observedAt = 0.0
    private var input = 0
    private var dropped = 0

    func observe(_ pts: Double, screenAccepted: Bool? = nil, host: Double = CACurrentMediaTime()) -> Double {
        lock.withLock {
            let first = origin ?? pts
            origin = first
            let time = pts - first
            if latest == nil || time > (latest ?? 0) {
                latest = max(0, time)
                observedAt = host
            }
            if let screenAccepted {
                input += 1
                if !screenAccepted { dropped += 1 }
            }
            return time
        }
    }

    func stats() -> (input: Int, dropped: Int) { lock.withLock { (input, dropped) } }
    func elapsed() -> Double? { lock.withLock { latest } }

    /// Idle windows can send no new images for seconds. Quotes and manual
    /// bookmarks still need a running clock. Fresh media reanchors the estimate.
    func projected(at host: Double) -> Double? {
        lock.withLock { latest.map { $0 + max(0, host - observedAt) } }
    }
}

/// Snapshot ingress is serial and short. Conversion and consumption are serial
/// per input, on separate queues. Never let a slow analysis retain an unbounded
/// number of SCStream samples or stall the HUD.
private final class PCMDelivery {
    private let worker: DispatchQueue
    private let state: CaptureVideoState
    private let available = DispatchSemaphore(value: 8)
    private let converter = LivePCMConverter()
    private let deliver: ([Float], Double) -> Void
    private let failure: @MainActor (String) -> Void
    private var failed = false

    init(_ name: String, state: CaptureVideoState, deliver: @escaping ([Float], Double) -> Void,
         failure: @escaping @MainActor (String) -> Void) {
        self.state = state
        self.worker = DispatchQueue(label: "Telemio.audio." + name, qos: .userInitiated)
        self.deliver = deliver
        self.failure = failure
    }

    func offer(_ sample: CMSampleBuffer, at time: Double) {
        guard sample.numSamples > 0, available.wait(timeout: .now()) == .success else { return }
        worker.async { [self] in
            defer { available.signal() }
            guard !failed, state.active else { return }
            do {
                if let chunk = try autoreleasepool(invoking: { try converter.convert(sample, at: time) }),
                   state.active {
                    deliver(chunk.samples, chunk.time)
                }
            } catch {
                failed = true
                Task { @MainActor [failure] in failure("The selected audio input could not be converted.") }
            }
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in worker.async { continuation.resume() } }
    }
}
