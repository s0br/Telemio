import ScreenCaptureKit
import QuartzCore
import AVFoundation
import AppKit

struct CaptureWindow: Identifiable {
    fileprivate let source: SCWindow
    let ownerPID: pid_t
    let appName: String
    let windowTitle: String
    let appIcon: NSImage?
    var id: CGWindowID { source.windowID }
    var frame: CGRect { source.frame }
    var sizeLabel: String { "\(Int(frame.width.rounded()))×\(Int(frame.height.rounded()))" }
    var isLikelyMeeting: Bool {
        Self.matchesMeetingKeywords(appName: appName, windowTitle: windowTitle)
    }
    var title: String {
        windowTitle.isEmpty ? "\(appName) (\(id))" : "\(appName) — \(windowTitle)"
    }

    static func matchesMeetingKeywords(appName: String, windowTitle: String) -> Bool {
        let combined = (appName + " " + windowTitle).lowercased()
        let keywords = ["meet", "zoom", "teams", "webex", "facetime", "huddle", "discord", "whereby", "skype", "call"]
        return keywords.contains { combined.contains($0) }
    }

    init(source: SCWindow, ownerPID: pid_t, appIcon: NSImage? = nil) {
        self.source = source
        self.ownerPID = ownerPID
        self.appName = source.owningApplication?.applicationName ?? "Window"
        self.windowTitle = source.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.appIcon = appIcon
    }
}

enum LiveInput { case app, mic, speech }

/// Clock-based screen eligibility. The window may stop producing frames while
/// hidden. Resume requires a frame from the new geometry or visibility epoch.
struct CaptureWatch {
    enum Action: Equatable { case keep, hidden, reconfigure, closed, lostPermission, timeout }

    private var size: CGSize
    private var scale: CGFloat
    private var screen: CGRect?
    private var visibleSince: Double?
    private var wasVisible = true
    static let staleSeconds = 1.5

    init(size: CGSize, scale: CGFloat, now: Double, screen: CGRect? = nil) {
        self.screen = screen
        self.size = size
        self.scale = scale
        self.visibleSince = now
    }

    mutating func observe(size: CGSize?, scale: CGFloat, visible: Bool, authorized: Bool,
                          received: Bool, now: Double, screen: CGRect? = nil) -> Action {
        guard authorized else { return .lostPermission }
        guard let size else { return .closed }
        guard visible else {
            visibleSince = nil
            wasVisible = false
            return .hidden
        }
        if !wasVisible || self.size != size || self.scale != scale || self.screen != screen {
            self.screen = screen
            self.size = size
            self.scale = scale
            visibleSince = now
            wasVisible = true
            return .reconfigure
        }
        // A late blank or suspension gets a new recovery deadline. Do not
        // measure the outage from the time a long-running call started.
        if received { visibleSince = nil }
        else if let visibleSince {
            if now - visibleSince >= 12 { return .timeout }
        } else { visibleSince = now }
        return .keep
    }

    static func fresh(_ time: Double, now: Double) -> Bool {
        time.isFinite && now.isFinite && time >= 0 && now >= time && now - time < staleSeconds
    }
}

private enum CaptureError: String, LocalizedError {
    case permission = "Allow screen recording in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen the app. If Telemio is already enabled from an older build, remove it (−) and re-add it."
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
    private var configuredScale: Double?
    private var configuredScreen: CGRect?
    private var draining: Task<Void, Never>?
    private var sleepObserver: NSObjectProtocol?
    private var shareableAuthorized = false
    var overlayTiming: CaptureTiming? { output?.timing }

    private static let ignoredBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.WindowManager",
        "com.apple.Spotlight",
        "com.apple.SystemUIServer"
    ]

    private func display(for rect: CGRect) -> NSScreen? {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let center = CGPoint(x: rect.midX, y: top - rect.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) })
    }

    func windows() async throws -> [CaptureWindow] {
        // Query ScreenCaptureKit directly as the authoritative macOS 14+ permission check,
        // avoiding false negatives when CGPreflightScreenCaptureAccess lags behind TCC updates.
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            shareableAuthorized = true
        } catch {
            shareableAuthorized = false
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
            }
            throw CaptureError.permission
        }
        var iconCache: [pid_t: NSImage] = [:]
        return content.windows.compactMap { window -> CaptureWindow? in
            guard let owner = window.owningApplication,
                  owner.processID != ProcessInfo.processInfo.processIdentifier,
                  window.windowLayer == 0,
                  window.frame.width >= 120, window.frame.height >= 90,
                  !Self.ignoredBundleIDs.contains(owner.bundleIdentifier) else { return nil }
            let icon = iconCache[owner.processID] ?? {
                let resolved = NSRunningApplication(processIdentifier: owner.processID)?.icon
                if let resolved { iconCache[owner.processID] = resolved }
                return resolved
            }()
            let item = CaptureWindow(source: window, ownerPID: owner.processID, appIcon: icon)
            #if DEBUG
            guard FixtureMetricsProbe.permits(item) else { return nil }
            #endif
            return item
        }.sorted { lhs, rhs in
            if lhs.isLikelyMeeting != rhs.isLikelyMeeting { return lhs.isLikelyMeeting }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    /// Captures an in-memory visual thumbnail of a window for the picker UI.
    /// Never written to disk; caller clears thumbnails when the picker closes.
    func thumbnail(for window: CaptureWindow, maxWidth: Int = 360, maxHeight: Int = 225) async -> CGImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window.source)
        let cfg = SCStreamConfiguration()
        let w = max(1, window.frame.width)
        let h = max(1, window.frame.height)
        let scale = min(Double(maxWidth) / Double(w), Double(maxHeight) / Double(h), 1.0)
        cfg.width = max(64, Int((Double(w) * scale).rounded()))
        cfg.height = max(40, Int((Double(h) * scale).rounded()))
        cfg.scalesToFit = true
        cfg.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    func currentFrame(_ window: CaptureWindow) -> CGRect? {
        guard let info = geometry(of: window), info.visible else { return nil }
        return info.frame
    }

    /// Check on presentation as well as ingress. Analysis may finish after the
    /// OS has blanked, resized or suspended a window.
    func canDisplay(_ time: Double) -> Bool {
        guard let now = elapsed(), CaptureWatch.fresh(time, now: now) else { return false }
        return inCurrentGeometry(time)
    }

    func inCurrentGeometry(_ time: Double) -> Bool { output?.video.canDisplay(time) == true }

    // A second browser window can share the selected window's owner PID.
    // Hide instead of painting private readouts over an obscuring window.
    func uncoveredFrame(_ window: CaptureWindow) -> CGRect? {
        guard let rect = currentFrame(window), output?.video.matches(rect.size) == true,
              display(for: rect)?.frame == configuredScreen,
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

    func metrics() -> LiveMetrics.Capture? {
        guard let output else { return nil }
        let delivery = output.timing.snapshot(at: CACurrentMediaTime())
        let stats = output.clock.stats()
        return .init(input: stats.input, busyDrops: stats.dropped, delivery: delivery,
                     appAudioPackets: output.audio?.packets.snapshot(),
                     microphonePackets: output.microphone?.packets.snapshot(), displayScale: configuredScale)
    }

    /// Call once when Session consumes this frame on the main actor. No
    /// SwiftUI rendering or monitor presentation time is included.
    func presentationSummary(at time: Double) -> String {
        output?.timing.receive(time, host: CACurrentMediaTime())?.summary ?? ""
    }

    func start(_ window: CaptureWindow, audio: (([Float], Double) -> Void)? = nil,
               microphone: (([Float], Double) -> Void)? = nil,
               optionalFailure: @escaping @MainActor (LiveInput, String) -> Void,
               frame: @escaping (CVPixelBuffer, Double, () -> Void) -> Void,
               failure: @escaping (String) -> Void) async throws {
        try await startStream(window, audio: audio, microphone: microphone, optionalFailure: optionalFailure,
                              failure: failure) { audioInput, micInput, onFailure in
            WindowOutput(frame: frame, audio: audioInput, microphone: micInput, failure: onFailure)
        }
    }

    func startPipelined(_ window: CaptureWindow, maxInFlight: Int = 2,
                        audio: (([Float], Double) -> Void)? = nil,
                        microphone: (([Float], Double) -> Void)? = nil,
                        optionalFailure: @escaping @MainActor (LiveInput, String) -> Void,
                        prepare: @escaping (CVPixelBuffer, Double) throws -> DetectorOutput,
                        commit: @escaping (CVPixelBuffer, Double, Result<DetectorOutput, Error>, () -> Void) -> Void,
                        failure: @escaping (String) -> Void) async throws {
        try await startStream(window, audio: audio, microphone: microphone, optionalFailure: optionalFailure,
                              failure: failure) { audioInput, micInput, onFailure in
            WindowOutput(maxInFlight: maxInFlight, prepare: prepare, commit: commit,
                         audio: audioInput, microphone: micInput, failure: onFailure)
        }
    }

    private func startStream(_ window: CaptureWindow, audio: (([Float], Double) -> Void)?,
                             microphone: (([Float], Double) -> Void)?,
                             optionalFailure: @escaping @MainActor (LiveInput, String) -> Void,
                             failure: @escaping (String) -> Void,
                             makeOutput: ((([Float], Double) -> Void)?, (([Float], Double) -> Void)?, @escaping @MainActor (String) -> Void) -> WindowOutput) async throws {
        try Task.checkCancellation()
        stop()
        let token = generation
        await draining?.value
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        guard CGPreflightScreenCaptureAccess() || shareableAuthorized else { throw CaptureError.permission }
        guard let bounds = currentFrame(window) else { throw CaptureError.closed }
        var mic = microphone
        if microphone != nil {
            if #available(macOS 15.0, *), AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                // Authorization was granted for this request.
            } else {
                mic = nil
                optionalFailure(.mic, CaptureError.microphone.rawValue)
            }
        }
        let filter = SCContentFilter(desktopIndependentWindow: window.source)
        let scale = CGFloat(filter.pointPixelScale)
        configuredScale = Double(scale)
        configuredScreen = display(for: bounds)?.frame
        let sink = makeOutput(audio, mic) { [weak self] message in
            self?.failed(token, message, failure)
        }
        // If an optional output cannot attach, rebuild the unstarted
        // stream with just the remaining enabled inputs. Each retry removes
        // one output, so at most three streams are constructed.
        let stream: SCStream
        while true {
            let config = configuration(bounds.size, scale, sink)
            sink.video.configure(window: bounds.size, pixels: CGSize(width: config.width, height: config.height))
            let candidate = SCStream(filter: filter, configuration: config, delegate: sink)
            try candidate.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.delivery)
            if let app = sink.audio, app.enabled {
                do { try candidate.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.delivery) }
                catch {
                    try? candidate.removeStreamOutput(sink, type: .screen)
                    app.disable()
                    optionalFailure(.app, "App audio could not start.")
                    continue
                }
            }
            if #available(macOS 15.0, *), let microphone = sink.microphone, microphone.enabled {
                do { try candidate.addStreamOutput(sink, type: .microphone, sampleHandlerQueue: sink.delivery) }
                catch {
                    try? candidate.removeStreamOutput(sink, type: .screen)
                    if sink.audio?.enabled == true { try? candidate.removeStreamOutput(sink, type: .audio) }
                    microphone.disable()
                    optionalFailure(.mic, "Microphone input could not start.")
                    continue
                }
            }
            stream = candidate
            break
        }
        let startedMic = sink.microphone?.enabled == true
        let startedApp = sink.audio?.enabled == true
        self.stream = stream
        output = sink
        // Sleep invalidates the permission context and media clock. Resume
        // only through a new user selection, never an automatic restart.
        let onSleep = sleepHandler(failure)
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { onSleep() }
        }
        do {
            try await stream.startCapture()
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
        } catch {
            if generation == token { stop() }
            else { try? await stream.stopCapture() }
            throw error
        }

        let initialScreen = configuredScreen
        watcher = Task { [weak self] in
            var watch = CaptureWatch(size: bounds.size, scale: scale, now: CACurrentMediaTime(), screen: initialScreen)
            var hidden = false
            var activeMic = startedMic
            var activeApp = startedApp
            var permissionCheck = CACurrentMediaTime()
            do {
                while true {
                    try await Task.sleep(for: .milliseconds(200))
                    guard let self, generation == token else { return }
                    let now = CACurrentMediaTime()
                    let check = now >= permissionCheck
                    if check { permissionCheck = now + 1 }
                    let next = self.geometry(of: window)
                    let screen = next.flatMap { self.display(for: $0.frame) }
                    let density = screen?.backingScaleFactor ?? scale
                    let action = watch.observe(size: next?.frame.size, scale: density,
                                               visible: next?.visible == true,
                                               authorized: !check || CGPreflightScreenCaptureAccess() || (self.shareableAuthorized && sink.video.receivedVideo),
                                               received: sink.video.receivedVideo, now: now, screen: screen?.frame)
                    switch action {
                    case .closed: throw CaptureError.closed
                    case .lostPermission: throw CaptureError.permission
                    case .timeout: throw CaptureError.noVideo
                    case .hidden: sink.video.setVisible(false)
                    case .reconfigure, .keep: break
                    }
                    if check, activeMic, AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                        sink.microphone?.disable()
                    }
                    let lostMic = activeMic && sink.microphone?.enabled != true
                    let lostApp = activeApp && sink.audio?.enabled != true
                    let pauseAudio = !hidden && action == .hidden && (activeMic || activeApp)
                    hidden = action == .hidden
                    guard action == .reconfigure || lostMic || lostApp || pauseAudio else { continue }
                    if #available(macOS 15.0, *), lostMic {
                        try? stream.removeStreamOutput(sink, type: .microphone)
                        activeMic = false
                    }
                    if lostApp {
                        try? stream.removeStreamOutput(sink, type: .audio)
                        activeApp = false
                    }
                    let size = next.flatMap { $0.visible ? $0.frame.size : nil } ?? bounds.size
                    let update = configuration(size, density, sink, visible: !hidden)
                    if action == .reconfigure {
                        sink.video.configure(window: size, pixels: CGSize(width: update.width, height: update.height))
                    }
                    try await stream.updateConfiguration(update)
                    guard generation == token, !Task.isCancelled else { return }
                    configuredScale = Double(density)
                    configuredScreen = screen?.frame
                    if lostMic { optionalFailure(.mic, "Microphone input became unavailable.") }
                    if lostApp { optionalFailure(.app, "App audio became unavailable.") }
                }
            } catch {
                if !Task.isCancelled { self?.failed(token, error.localizedDescription, failure) }
            }
        }
    }

    func configuration(_ size: CGSize, _ scale: CGFloat, _ sink: WindowOutput,
                       visible: Bool = true) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let pixels = CaptureGeometry.pixels(size, scale: scale)
        config.width = Int(pixels.width)
        config.height = Int(pixels.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.capturesAudio = visible && sink.audio?.enabled == true
        if config.capturesAudio {
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 1
        }
        if #available(macOS 15.0, *) { config.captureMicrophone = visible && sink.microphone?.enabled == true }
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true
        config.preservesAspectRatio = true
        return config
    }

    /// A notification queued by a detached stream must not stop its successor.
    func sleepHandler(_ failure: @escaping (String) -> Void) -> @MainActor () -> Void {
        let token = generation
        return { [weak self] in
            self?.failed(token, "Mac went to sleep. Choose a window again after waking.", failure)
        }
    }

    private func failed(_ token: Int, _ message: String, _ failure: (String) -> Void) {
        guard token == generation else { return }
        failure(message)
        if token == generation { stop() }
    }

    // Detach synchronously. A delayed stop from a previous capture must
    // never tear down a newer stream. A new start awaits this drain.
    func stop() {
        generation += 1
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        sleepObserver = nil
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
            draining = Task {
                try? await old.stopCapture()
                await sink.drain()
            }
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
    private var receivedInEpoch = false
    private var audioSuspended = false
    private var audioGeneration: UInt64 = 0
    var audioEpoch: UInt64? {
        lock.withLock { ended || audioSuspended ? nil : audioGeneration }
    }

    // Called under lock. Invalidate both queued inputs before changing
    // stream configuration and wait for real pixels before resuming.
    private func suspendMedia() {
        if !audioSuspended { audioGeneration &+= 1 }
        audioSuspended = true
        first = nil
        receivedInEpoch = false
    }

    var receivedVideo: Bool { lock.withLock { receivedInEpoch } }

    func configure(window: CGSize, pixels: CGSize) {
        lock.withLock {
            guard !ended else { return }
            self.window = window
            self.pixels = pixels
            receivedInEpoch = false
            visible = true
            first = nil
        }
    }

    func setVisible(_ value: Bool) {
        lock.withLock {
            guard !ended else { return }
            visible = value
            if !visible { suspendMedia() }
        }
    }

    func invalidate() { lock.withLock { suspendMedia() } }
    @discardableResult
    func stop() -> Bool {
        lock.withLock {
            guard !ended else { return false }
            ended = true
            suspendMedia()
            return true
        }
    }

    func admit(_ time: Double, pixels: CGSize, content: CGRect?) -> Bool {
        lock.withLock {
            guard !ended, visible, time.isFinite, time >= 0, time > (last ?? -1) else { return false }
            guard self.pixels == pixels, CaptureGeometry.fills(pixels, content: content) else {
                receivedInEpoch = false
                first = nil
                return false
            }
            first = first ?? time
            audioSuspended = false
            receivedInEpoch = true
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

final class WindowOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private struct Pipeline {
        let prepare: (CVPixelBuffer, Double) throws -> DetectorOutput
        let commit: (CVPixelBuffer, Double, Result<DetectorOutput, Error>, () -> Void) -> Void
    }

    private struct PreparedFrame {
        let buffer: CVPixelBuffer
        let elapsed: Double
        let outcome: Result<DetectorOutput, Error>?
    }

    let delivery = DispatchQueue(label: "Telemio.capture")
    private let prepareQueue = DispatchQueue(label: "Telemio.detect", qos: .userInitiated, attributes: .concurrent)
    private let worker = DispatchQueue(label: "Telemio.analysis", qos: .userInitiated)
    private let inFlightGroup = DispatchGroup()
    private let seqLock = NSLock()
    private var nextAssignSeq: UInt64 = 0
    private var nextCommitSeq: UInt64 = 0
    private var reorderBuffer: [UInt64: PreparedFrame] = [:]
    private let maxInFlight: Int
    private let available: DispatchSemaphore
    private let frame: ((CVPixelBuffer, Double, () -> Void) -> Void)?
    private let pipeline: Pipeline?
    private let failure: @MainActor (String) -> Void
    let clock = CaptureClock()
    let video = CaptureVideoState()
    let timing = CaptureTiming()
    let audio: PCMDelivery?
    let microphone: PCMDelivery?

    init(frame: @escaping (CVPixelBuffer, Double, () -> Void) -> Void, audio: (([Float], Double) -> Void)?,
         microphone: (([Float], Double) -> Void)?, failure: @escaping @MainActor (String) -> Void) {
        let state = video
        self.audio = audio.map { PCMDelivery("app", state: state, deliver: $0) }
        self.microphone = microphone.map { PCMDelivery("mic", state: state, deliver: $0) }
        self.maxInFlight = 1
        self.available = DispatchSemaphore(value: 1)
        self.frame = frame
        self.pipeline = nil
        self.failure = failure
    }

    /// Bounded concurrent Stage 1 (detection) with strict presentation-order
    /// Stage 2 (SceneCuts + MotionEngine + mailbox delivery). When `maxInFlight == 1`,
    /// runs directly on the serial worker queue with zero extra GCD queue hop.
    init(maxInFlight: Int,
         prepare: @escaping (CVPixelBuffer, Double) throws -> DetectorOutput,
         commit: @escaping (CVPixelBuffer, Double, Result<DetectorOutput, Error>, () -> Void) -> Void,
         audio: (([Float], Double) -> Void)?,
         microphone: (([Float], Double) -> Void)?,
         failure: @escaping @MainActor (String) -> Void) {
        let state = video
        self.audio = audio.map { PCMDelivery("app", state: state, deliver: $0) }
        self.microphone = microphone.map { PCMDelivery("mic", state: state, deliver: $0) }
        let clamped = max(1, min(3, maxInFlight))
        self.maxInFlight = clamped
        self.available = DispatchSemaphore(value: clamped)
        self.frame = nil
        self.pipeline = Pipeline(prepare: prepare, commit: commit)
        self.failure = failure
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard video.stop() else { return }
        Task { @MainActor in failure(error.localizedDescription) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        receive(sample, of: type, at: CACurrentMediaTime())
    }

    // Once the delegate has stamped a packet, delivery has no dependency on
    // the stream or its permissions. Keep this path serial on the input queue.
    func receive(_ sample: CMSampleBuffer, of type: SCStreamOutputType, at arrived: Double) {
        let pts = sample.presentationTimeStamp.seconds
        guard video.active else { return }
        guard sample.isValid else {
            if type == .screen { timing.omit(\.invalidSamples) }
            return
        }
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
        guard type == .screen else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first, let raw = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { timing.omit(\.invalidSamples); return }
        let content = info[.contentRect] as? CGRect
            ?? (info[.contentRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        receiveScreen(sample, status: status, content: content, at: arrived)
    }

    func receiveScreen(_ sample: CMSampleBuffer, status: SCFrameStatus, content: CGRect?, at arrived: Double) {
        guard video.active else { return }
        let pts = sample.presentationTimeStamp.seconds
        switch status {
        case .blank, .suspended:
            timing.omit(\.blankOrSuspended)
            video.invalidate()
            return
        case .stopped:
            guard video.stop() else { return }
            Task { @MainActor in failure(CaptureError.stopped.localizedDescription) }
            return
        case .complete: break
        default: timing.omit(\.inactiveOrIdle); return
        }
        guard pts.isFinite, sample.dataReadiness == .ready, let buffer = sample.imageBuffer else {
            timing.omit(\.invalidSamples)
            return
        }
        let pixels = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let accepted = available.wait(timeout: .now()) == .success
        let elapsed = max(0, clock.observe(pts, screenAccepted: accepted, host: arrived))
        let admitted = accepted && video.admit(elapsed, pixels: pixels, content: content)
        timing.input(frame: admitted ? elapsed : nil, host: arrived, presentation: pts)
        guard accepted else { return }
        guard admitted else { timing.omit(\.admissionRejected); available.signal(); return }
        timing.videoEntered()
        inFlightGroup.enter()
        if let pipeline {
            if maxInFlight == 1 {
                worker.async { [self] in
                    defer {
                        timing.videoExited()
                        available.signal()
                        inFlightGroup.leave()
                    }
                    guard video.canDisplay(elapsed) else { timing.omit(\.workerInvalidated); return }
                    let outcome: Result<DetectorOutput, Error> = autoreleasepool {
                        Result { try pipeline.prepare(buffer, elapsed) }
                    }
                    guard video.canDisplay(elapsed) else { timing.omit(\.workerInvalidated); return }
                    var produced = false
                    autoreleasepool {
                        pipeline.commit(buffer, elapsed, outcome) {
                            produced = true
                            timing.analyzed(frame: elapsed, host: CACurrentMediaTime())
                        }
                    }
                    if !produced { timing.omit(\.missingAnalysis) }
                    timing.processed(host: CACurrentMediaTime())
                }
            } else {
                let seq: UInt64 = seqLock.withLock {
                    let current = nextAssignSeq
                    nextAssignSeq &+= 1
                    return current
                }
                prepareQueue.async { [self] in
                    let outcome: Result<DetectorOutput, Error>?
                    if video.canDisplay(elapsed) {
                        outcome = autoreleasepool { Result { try pipeline.prepare(buffer, elapsed) } }
                    } else {
                        outcome = nil
                    }
                    worker.async { [self] in
                        self.commitOrdered(seq: seq, item: PreparedFrame(buffer: buffer, elapsed: elapsed, outcome: outcome),
                                           commit: pipeline.commit)
                    }
                }
            }
        } else if let frame {
            worker.async { [self] in
                defer {
                    timing.videoExited()
                    available.signal()
                    inFlightGroup.leave()
                }
                guard video.canDisplay(elapsed) else { timing.omit(\.workerInvalidated); return }
                var produced = false
                autoreleasepool {
                    frame(buffer, elapsed) {
                        produced = true
                        timing.analyzed(frame: elapsed, host: CACurrentMediaTime())
                    }
                }
                if !produced { timing.omit(\.missingAnalysis) }
                timing.processed(host: CACurrentMediaTime())
            }
        } else {
            timing.videoExited()
            available.signal()
            inFlightGroup.leave()
        }
    }

    private func commitOrdered(seq: UInt64, item: PreparedFrame,
                               commit: (CVPixelBuffer, Double, Result<DetectorOutput, Error>, () -> Void) -> Void) {
        reorderBuffer[seq] = item
        while let ready = reorderBuffer.removeValue(forKey: nextCommitSeq) {
            nextCommitSeq &+= 1
            defer {
                timing.videoExited()
                available.signal()
                inFlightGroup.leave()
            }
            guard video.canDisplay(ready.elapsed), let outcome = ready.outcome else {
                timing.omit(\.workerInvalidated)
                continue
            }
            var produced = false
            autoreleasepool {
                commit(ready.buffer, ready.elapsed, outcome) {
                    produced = true
                    timing.analyzed(frame: ready.elapsed, host: CACurrentMediaTime())
                }
            }
            if !produced { timing.omit(\.missingAnalysis) }
            timing.processed(host: CACurrentMediaTime())
        }
    }

    func drain() async {
        let group = inFlightGroup
        let queue = worker
        await withCheckedContinuation { continuation in
            delivery.async {
                group.notify(queue: queue) {
                    continuation.resume()
                }
            }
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
    private var pending: [(frame: Double, host: Double, pts: Double?, analyzed: Double?)] = []
    private var lastPTS: Double?
    private var awaitingDraw: (frame: Double, host: Double, received: Double)?
    private var omissions = LiveMetrics.Omissions()
    private var analysisDelays = [Double](), handoffDelays = [Double]()
    private var drawDelays = [Double](), overlayDelays = [Double]()

    func omit(_ key: WritableKeyPath<LiveMetrics.Omissions, Int>) {
        lock.withLock { omissions[keyPath: key] += 1 }
    }

    private static func addDelay(_ seconds: Double, to samples: inout [Double]) {
        guard seconds.isFinite, seconds >= 0 else { return }
        samples.append(seconds * 1_000)
        if samples.count > 300 { samples.removeFirst() }
    }

    func analyzed(frame: Double, host: Double) {
        lock.withLock {
            guard let i = pending.lastIndex(where: { $0.frame == frame }),
                  host >= pending[i].host, host.isFinite, pending[i].analyzed == nil else { return }
            pending[i].analyzed = host
            Self.addDelay(host - pending[i].host, to: &analysisDelays)
        }
    }

    /// Observe only the first draw of the most recently received packet.
    /// This stops at the view's drawing callback, before physical scan-out.
    func drawn(frame: Double, host: Double) {
        lock.withLock {
            guard let item = awaitingDraw, item.frame == frame, host.isFinite, host >= item.received else { return }
            awaitingDraw = nil
            Self.addDelay(host - item.received, to: &drawDelays)
            Self.addDelay(host - item.host, to: &overlayDelays)
        }
    }
    private var sourceAges: [Double?] = []
    private var ages: [Double] = []
    private var inputs: [Double] = [], completions: [Double] = [], receipts: [Double] = []
    private var workerCompletions = 0
    private var timedReceipts = 0
    private var wholeRun = ReceiptHistogram()
    private var videoInFlightCount = 0
    private var peakVideoInFlightCount = 0

    func videoEntered() {
        lock.withLock {
            videoInFlightCount += 1
            if videoInFlightCount > peakVideoInFlightCount { peakVideoInFlightCount = videoInFlightCount }
        }
    }

    func videoExited() {
        lock.withLock {
            videoInFlightCount = max(0, videoInFlightCount - 1)
        }
    }

    // The configured input limit is 30 fps, so 128 times cover a 3 s window.
    private static func append(_ host: Double, to list: inout [Double]) {
        list.append(host)
        if list.count > 128 { list.removeFirst() }
    }

    func input(frame: Double?, host: Double, presentation: Double? = nil) {
        lock.withLock {
            first = first ?? host
            if let pts = presentation, pts.isFinite {
                if let lastPTS, pts - lastPTS > 0.100_001 { omissions.timestampGapsOver100MS += 1 }
                lastPTS = pts
            }
            Self.append(host, to: &inputs)
            guard let frame else { return } // Count busy drops only at input.
            // Treat unrelated timebases and future timestamps as unavailable.
            let sameClock = presentation.flatMap { $0.isFinite && (0...10).contains(host - $0) ? $0 : nil }
            pending.append((frame, host, sameClock, nil))
            if pending.count > 64 { pending.removeFirst() }
        }
    }

    func processed(host: Double) {
        lock.withLock {
            workerCompletions += 1
            Self.append(host, to: &completions)
        }
    }

    // Caller holds the lock. At snapshot time the window moves on even
    // when the source stopped sending frames after the last UI receipt.
    private func rates(at host: Double) -> LiveMetrics.Rates? {
        guard let first else { return nil }
        let span = min(host - first, 3)
        guard span >= 1 else { return nil }
        func rate(_ times: [Double]) -> Double {
            Double(times.lazy.filter { $0 > host - span && $0 <= host }.count) / span
        }
        return .init(seconds: span, inputFPS: rate(inputs),
                     workerFPS: rate(completions), uiFPS: rate(receipts))
    }

    /// Copy the bounded samples under one atomic lock, then sort off the capture lock.
    /// Taking a snapshot must never consume a pending frame.
    func snapshot(at host: Double) -> LiveMetrics.Delivery {
        let state = lock.withLock {
            (workerCompletions, timedReceipts, receipts.last, ages, sourceAges, self.rates(at: host),
             wholeRun, omissions, analysisDelays, handoffDelays, drawDelays, overlayDelays,
             videoInFlightCount, peakVideoInFlightCount, pending.count)
        }
        return .init(workerCompletions: state.0, timedReceipts: state.1,
                     sinceLastUIReceiptMS: state.2.flatMap { host >= $0 ? (host - $0) * 1_000 : nil },
                     callbackToUIMS: .init(state.3),
                     framePTSToUIMS: .init(state.4.compactMap { $0 }), rates: state.5,
                     omissions: state.7, callbackToAnalysisMS: .init(state.8),
                     analysisToUIMS: .init(state.9), receiptToOverlayDrawMS: .init(state.10),
                     callbackToOverlayDrawMS: .init(state.11), wholeRunPTS: state.6.summary(),
                     videoInFlight: state.12, peakVideoInFlight: state.13, pendingTimingDepth: state.14)
    }

    func receive(_ time: Double, host: Double) -> Measurement? {
        let values: (ages: [Double], source: [Double?], fps: LiveMetrics.Rates?)? = lock.withLock {
            guard let index = pending.firstIndex(where: { $0.frame == time }) else { return nil }
            let age = (host - pending[index].host) * 1000
            guard age.isFinite, age >= 0 else { return nil }
            // Both distributions describe the same 300 receipts. Expire
            // old PTS readings even when a new timebase is incomparable.
            let source = pending[index].pts.map { (host - $0) * 1000 }
            if let source { wholeRun.observe(source) }
            sourceAges.append(source)
            if sourceAges.count > 300 { sourceAges.removeFirst() }
            if let analyzed = pending[index].analyzed { Self.addDelay(host - analyzed, to: &handoffDelays) }
            awaitingDraw = (time, pending[index].host, host)
            pending.removeFirst(index + 1) // Older frames were coalesced.
            ages.append(age)
            if ages.count > 300 { ages.removeFirst() }
            timedReceipts += 1
            Self.append(host, to: &receipts)
            return (ages, source == nil ? [] : sourceAges, rates(at: host))
        }
        guard let values, let latest = values.ages.last else { return nil }
        // Sort on the calling UI thread after releasing the capture lock.
        guard let callback = LiveMetrics.Distribution(values.ages) else { return nil }
        let source = LiveMetrics.Distribution(values.source.compactMap { $0 })
        return Measurement(sourceAgeMS: values.source.last ?? nil,
                           sourceMedianMS: source?.p50, sourceP95MS: source?.p95,
                           ageMS: latest, p50: callback.p50, p95: callback.p95,
                           fps: values.fps.map { ($0.inputFPS, $0.workerFPS, $0.uiFPS) })
    }
}

/// ScreenCaptureKit supplies host-clock presentation timestamps. Count complete
/// video frames at ingress, even when analysis is busy. Audio advances elapsed
/// time during a still screen but never increments the video counters.
final class CaptureClock {
    private let lock = NSLock()
    private var origin: Double?
    private var latest: Double?
    private var projectedAnchor = 0.0
    private var observedAt = 0.0
    private var input = 0
    private var dropped = 0

    func observe(_ pts: Double, screenAccepted: Bool? = nil, host: Double = CACurrentMediaTime()) -> Double {
        lock.withLock {
            let first = origin ?? pts
            origin = first
            let time = pts - first
            if latest == nil || time > (latest ?? 0) {
                // A delayed callback may advance raw media PTS but still be
                // behind the idle-window clock already shown to the user.
                let running = latest == nil ? 0 : projectedAnchor + max(0, host - observedAt)
                projectedAnchor = max(time, running)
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
        lock.withLock { latest.map { _ in projectedAnchor + max(0, host - observedAt) } }
    }
}

/// One bounded queue per selected audio input. Never hold this lock while
/// converting or delivering samples, or wait for a slot to become free.
final class AudioPacketGate {
    private let lock = NSLock()
    private var counters = LiveMetrics.AudioPackets()

    func admit() -> Bool {
        lock.withLock {
            counters.offered += 1
            guard counters.inFlight < 8 else { counters.busyDrops += 1; return false }
            counters.inFlight += 1
            return true
        }
    }

    func finish(delivered: Bool) {
        lock.withLock {
            counters.inFlight -= 1
            if delivered { counters.delivered += 1 }
            else { counters.skipped += 1 }
        }
    }

    func snapshot() -> LiveMetrics.AudioPackets { lock.withLock { counters } }
}

/// Snapshot ingress is serial and short. Conversion and consumption are serial
/// per input, on separate queues. Never let a slow analysis retain an unbounded
/// number of SCStream samples or stall the HUD.
final class PCMDelivery {
    private let worker: DispatchQueue
    private let state: CaptureVideoState
    let packets = AudioPacketGate()
    private var converter = LivePCMConverter(discontinuityTolerance: LivePCMConverter.liveDiscontinuityTolerance)
    private var converterEpoch: UInt64 = 0
    private let deliver: ([Float], Double) -> Void
    private let lock = NSLock()
    private var accepting = true
    var enabled: Bool { lock.withLock { accepting } }
    func disable() { lock.withLock { accepting = false } }

    init(_ name: String, state: CaptureVideoState, deliver: @escaping ([Float], Double) -> Void) {
        self.state = state
        self.worker = DispatchQueue(label: "Telemio.audio." + name, qos: .userInitiated)
        self.deliver = deliver
    }

    func offer(_ sample: CMSampleBuffer, at time: Double) {
        guard enabled, let epoch = state.audioEpoch, sample.numSamples > 0, packets.admit() else { return }
        worker.async { [self] in
            var delivered = false
            defer { packets.finish(delivered: delivered) }
            guard enabled, state.audioEpoch == epoch else { return }
            if converterEpoch != epoch {
                converter = LivePCMConverter(discontinuityTolerance: LivePCMConverter.liveDiscontinuityTolerance)
                converterEpoch = epoch
            }
            do {
                let chunks = try autoreleasepool { try converter.convertSegments(sample, at: time) }
                for chunk in chunks where enabled && state.audioEpoch == epoch {
                    deliver(chunk.samples, chunk.time)
                    delivered = true
                }
            } catch {
                if state.audioEpoch == epoch { disable() }
            }
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in worker.async { continuation.resume() } }
    }
}
