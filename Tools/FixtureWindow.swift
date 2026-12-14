// A visible, local-only stimulus. This executable has no capture or input APIs.
import AppKit
import AVFoundation

struct Options {
    var tiles = 7
    var movie: URL?
    var audio = false
    var frequency: Int?
    var move = false

    init?(_ args: [String]) {
        if args.isEmpty { return }
        if args == ["--flash-click"] || args == ["--mic-tone"] {
            frequency = args[0] == "--flash-click" ? 200 : 320
            tiles = 1
            return
        }
        if (args.count == 2 || (args.count == 3 && args[2] == "--move")),
           args[0] == "--tiles", let n = Int(args[1]), (1...16).contains(n) {
            tiles = n
            move = args.count == 3
            return
        }
        guard (args.count == 2 || (args.count == 3 && args[2] == "--audio")),
              args[0] == "--file", args[1].hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: args[1]).resolvingSymlinksInPath()
        guard ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        movie = url
        audio = args.count == 3
    }
}

enum Pattern {
    static func frame(_ elapsed: Double) -> Int { Int(max(0, elapsed) * 30) }
    static func flash(_ frame: Int) -> Bool { frame % 30 < 6 }
    static func pulse(_ frequency: Int) -> [Float] {
        let count = 48_000
        let duration = frequency == 200 ? 16_800 : 33_600
        var result = [Float](repeating: 0, count: count)
        for i in 0..<duration {
            let phase = 2 * Double.pi * Double(frequency) * Double(i) / Double(count)
            let gain = min(1, Double(duration - i) / 240)
            result[i] = Float(0.10 * sin(phase) * gain)
        }
        result[0] = 0.18   // leading impulse, followed by the pitched burst
        return result
    }
    static func phase(_ frame: Int, tile: Int) -> Double {
        let step = (frame + tile * 13) % 120
        return Double(min(step, 120 - step)) / 60
    }
}

/// Output only. Render the flash from the audio node's sample clock, so a
/// delayed redraw skips frames instead of shifting every subsequent pulse.
@MainActor
private final class PulseOutput {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let buffer: AVAudioPCMBuffer
    private var queued = 0

    init?(_ frequency: Int) {
        let samples = Pattern.pulse(frequency)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = pcm.floatChannelData?[0] else { return nil }
        pcm.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input in
            if let base = input.baseAddress { channel.update(from: base, count: input.count) }
        }
        buffer = pcm
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { return nil }
        fill(after: 0)
        node.play()
    }

    private func fill(after second: Int) {
        while queued < second + 3 {
            node.scheduleBuffer(buffer)
            queued += 1
        }
    }

    func elapsed() -> Double? {
        guard engine.isRunning, let now = node.lastRenderTime,
              let position = node.playerTime(forNodeTime: now), position.sampleRate > 0 else { return nil }
        let time = max(0, Double(position.sampleTime) / position.sampleRate)
        fill(after: Int(time))
        return time
    }

    func stop() {
        node.stop()
        engine.stop()
    }
}

@MainActor
final class TestSurface: NSView {
    let options: Options
    let player = AVPlayer()
    private let video = AVPlayerLayer()
    private var origin = CACurrentMediaTime()
    private var timer: Timer?
    private var tone: PulseOutput?
    private var lastMove = -1

    init(_ options: Options) {
        self.options = options
        super.init(frame: NSRect(x: 0, y: 0, width: 1120, height: 700))
        if let url = options.movie {
            wantsLayer = true
            video.videoGravity = .resizeAspect
            video.player = player
            layer?.addSublayer(video)
            player.isMuted = !options.audio
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
        }
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        video.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - 70))
    }

    @objc func restart() {
        origin = CACurrentMediaTime()
        if let frequency = options.frequency {
            tone?.stop()
            tone = PulseOutput(frequency)
        }
        if options.movie != nil {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
        }
        if timer == nil {
            let ticker = Timer(timeInterval: 1 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.advance() }
            }
            RunLoop.main.add(ticker, forMode: .common)
            timer = ticker
        }
    }

    private func advance() {
        needsDisplay = true
        guard options.move, let window else { return }
        let step = Pattern.frame(CACurrentMediaTime() - origin) / 10
        guard lastMove != step else { return }
        lastMove = step
        let box = window.frame
        let center = CGPoint(x: box.midX, y: box.midY)
        guard let area = NSScreen.screens.first(where: { $0.frame.contains(center) })?.visibleFrame else { return }
        let phase = Pattern.phase(step * 4, tile: 0)
        var next = box
        if area.width > box.width { next.origin.x = area.minX + phase * (area.width - box.width) }
        else if area.height > box.height { next.origin.y = area.minY + phase * (area.height - box.height) }
        if next != box { window.setFrame(next, display: true) }
    }

    func stop() {
        tone?.stop()
        tone = nil
        timer?.invalidate()
        timer = nil
        player.pause()
    }

    private func drawLabel(_ text: String, x: Double, y: Double, size: Double) {
        (text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
            .foregroundColor: NSColor.white,
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: .medium)
        ])
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        let pulseTime = tone?.elapsed()
        let elapsed = pulseTime ?? max(0, CACurrentMediaTime() - origin)
        let frame = Pattern.frame(elapsed)
        let height = max(0, bounds.height - 70)
        let clock = String(format: "%08.3f s    %07d", elapsed, frame)
        drawLabel(clock, x: 20, y: height + 23, size: 19)
        let label: String
        if let hz = options.frequency {
            label = pulseTime == nil ? "Waiting for audio output" : "\(hz) Hz   1 pulse/s"
        } else if options.movie != nil {
            let time = player.currentTime().seconds
            if player.currentItem?.status == .failed { label = "Video failed to decode" }
            else if time.isFinite {
                label = String(format: "Media %.3f s", time) + (options.audio ? "  Audio on" : "  Muted")
            } else { label = "Opening video" }
        } else { label = "\(options.tiles) tiles   30 Hz reference" }
        drawLabel(label + "    ⌘R restart", x: 320, y: height + 25, size: 14)
        NSColor.systemTeal.setFill()
        NSRect(x: Pattern.phase(frame, tile: 0) * (bounds.width - 18), y: height + 4,
               width: 18, height: 8).fill()
        guard options.movie == nil else { return }
        if options.frequency != nil {
            if pulseTime != nil && Pattern.flash(frame) {
                NSColor.white.setFill()
                NSRect(x: bounds.width * 0.32, y: bounds.height * 0.28,
                       width: bounds.width * 0.36, height: bounds.height * 0.44).fill()
            }
            return
        }
        let columns = Int(ceil(sqrt(Double(options.tiles))))
        let rows = (options.tiles + columns - 1) / columns
        let w = bounds.width / Double(columns), h = height / Double(rows)
        for tile in 0..<options.tiles {
            let x = Double(tile % columns) * w
            let y = height - Double(tile / columns + 1) * h
            let cell = NSRect(x: x, y: y, width: w, height: h).insetBy(dx: 3, dy: 3)
            NSColor(calibratedRed: 0.06, green: 0.12, blue: 0.16, alpha: 1).setFill()
            cell.fill()
            drawLabel(String(format: "%02d", tile + 1), x: x + 14, y: y + 12, size: 13)
            let progress = Pattern.phase(frame, tile: tile)
            let size = min(w, h) * 0.18
            let mid = x + size + (w - 2 * size) * progress
            let top = y + h * (0.5 + 0.16 * sin(progress * .pi * 2))
            (tile.isMultiple(of: 2) ? NSColor.systemTeal : .systemOrange).setFill()
            NSBezierPath(ovalIn: NSRect(x: mid - size / 2, y: top - size / 2, width: size, height: size)).fill()
        }
    }
}

@main
@MainActor
final class FixtureWindow: NSObject, NSApplicationDelegate {
    private var surface: TestSurface?
    private var window: NSWindow?
    private var options: Options?

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--check"] {
            precondition(Options([])?.tiles == 7 && Options(["--tiles", "16"])?.tiles == 16)
            precondition(Options(["--tiles", "0"]) == nil && Options(["--tiles", "17"]) == nil)
            precondition(Options(["--file", "https://example.invalid/video.mp4"]) == nil)
            precondition(Options(["--audio"]) == nil && Options(["--window", "1"]) == nil)
            precondition(Options(["--flash-click"])?.frequency == 200)
            precondition(Options(["--mic-tone"])?.frequency == 320)
            precondition(Options(["--tiles", "7", "--move"])?.move == true)
            precondition(Options(["--flash-click", "--audio"]) == nil)
            for hz in [200, 320] {
                let samples = Pattern.pulse(hz)
                let active = hz == 200 ? 16_800 : 33_600
                precondition(samples.count == 48_000 && samples[0] == 0.18)
                precondition(samples[active...].allSatisfy { $0 == 0 })
                precondition(abs(samples[48_000 / hz / 4] - 0.1) < 0.001)
            }
            precondition(Pattern.flash(5) && !Pattern.flash(6) && Pattern.flash(30))
            precondition(Pattern.frame(1.5) == 45 && Pattern.phase(60, tile: 0) == 1)
            for i in 0..<16 {
                for frame in 0..<120 {
                    let x = Pattern.phase(frame, tile: i)
                    precondition((0...1).contains(x) && x == Pattern.phase(frame + 120, tile: i))
                }
            }
            print("Fixture arguments and 1,920 clock positions passed. Window not opened.")
            return
        }
        guard let options = Options(args) else {
            print("Expected --tiles 1…16 [--move], --flash-click, --mic-tone or --file /absolute/video.mp4 [--audio]")
            exit(2)
        }
        let app = NSApplication.shared
        let delegate = FixtureWindow()
        delegate.options = options
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let options else { return }
        let surface = TestSurface(options)
        self.surface = surface
        let window = NSWindow(contentRect: surface.frame,
                              styleMask: [.titled, .resizable, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        self.window = window
        let stimulus = options.movie == nil ? "tiles-\(options.tiles)" : (options.audio ? "movie-audio" : "movie-muted")
        if options.frequency == 320 { window.title = "External 320 Hz microphone reference" }
        else { window.title = (options.frequency == 200 ? "flash-click" : stimulus) + " — Telemio QA Fixture" }
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 720, height: 400)
        window.contentView = surface
        let menu = NSMenu()
        let commands = NSMenu()
        commands.addItem(withTitle: "Restart", action: #selector(TestSurface.restart), keyEquivalent: "r").target = surface
        commands.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = commands
        NSApp.mainMenu = menu
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        surface.restart()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { surface?.stop() }
}
