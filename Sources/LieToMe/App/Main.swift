import SwiftUI
import AVFoundation

@main
@MainActor
enum LieToMeApp {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.count == 2 && args[0] == "--probe-timing" {
            let url = URL(fileURLWithPath: args[1])
            Task.detached {
                do {
                    var firstVideo: Double?
                    try await VideoReader.readSamples(url, outputSettings: nil) { _, _, time, _ in
                        if time >= 0 { firstVideo = min(firstVideo ?? time, time) }
                    }
                    guard let firstVideo else { throw CocoaError(.fileReadCorruptFile) }
                    var firstAudio: Double?
                    var pitched = 0, total = 0.0
                    try await VoiceScan.run(url) { points in
                        for point in points {
                            if firstAudio == nil { firstAudio = point.time }
                            if let hz = point.pitchHz {
                                pitched += 1
                                total += hz
                            }
                        }
                    }
                    guard let firstAudio else { throw AudioReader.Failure.noAudio }
                    let pitch = pitched > 0 ? String(format: "%.1f", total / Double(pitched)) : "n/a"
                    print(String(format: "firstVideo=%.3f firstAudioWindowEnd=%.3f", firstVideo, firstAudio)
                        + " pitchedWindows=\(pitched) meanHz=\(pitch)")
                    exit(0)
                } catch {
                    print("Timing check failed: \(error.localizedDescription)")
                    exit(1)
                }
            }
            dispatchMain()
        }
        if args.count == 2 && args[0] == "--analyze" {
            let url = URL(fileURLWithPath: args[1])
            Task.detached {
                do {
                    var count = 0, faces = 0, events = 0
                    var boxesOnly = false
                    var ms = 0.0
                    let start = CACurrentMediaTime()
                    try await Analyzer.scan(url) { batch in
                        count += batch.count
                        boxesOnly = boxesOnly || batch.boxesOnly
                        ms += batch.costMS
                        faces = max(faces, batch.maxFaces)
                        events += batch.events.count
                    }
                    let elapsed = CACurrentMediaTime() - start
                    print("frames=\(count) maxFaces=\(faces) boxesOnly=\(boxesOnly) movements=\(events) meanAnalysisMS=\(ms / Double(max(count,1))) elapsed=\(elapsed)")
                    exit(0)
                } catch {
                    print("Analysis failed: \(error.localizedDescription)")
                    exit(1)
                }
            }
            dispatchMain()
        }
        if args.first == "--snapshot" {
            guard args.count == 4, let instant = Double(args[2]), instant.isFinite, instant >= 0,
                  args[3].lowercased().hasSuffix(".png") else { exit(2) }
            let input = URL(fileURLWithPath: args[1]), output = URL(fileURLWithPath: args[3])
            Task { @MainActor in
                let session = Session(readHistory: false)
                do {
                    try await session.prepareExport(input, at: instant)
                    let view = Desk(s: session, preview: true).frame(width: 1536, height: 1030)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 1
                    guard let image = renderer.cgImage,
                          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                    else { throw CocoaError(.fileWriteUnknown) }
                    try png.write(to: output, options: .withoutOverwriting)
                    print("\(session.status)  ·  \(session.voice.points.count) audio windows  ·  frame at \(session.time) s")
                    session.shutdown()
                    exit(0)
                } catch {
                    print(error.localizedDescription)
                    exit(1)
                }
            }
            // ImageRenderer needs the macOS main thread. Keep that run loop
            // servicing MainActor jobs until the export has completed.
            while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2)) }
        }
        if args.count == 2 && args[0] == "--preview" {
            let session = Session(readHistory: false)
            let url = URL(fileURLWithPath: args[1])
            let view = Desk(s: session, preview: true).frame(width: 1280, height: 800)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            guard let image = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { exit(2) }
            do { try png.write(to: url) } catch { exit(2) }
            session.shutdown()
            return
        }
        let application = NSApplication.shared
        let delegate = Desktop()
        application.setActivationPolicy(.regular)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
private final class Desktop: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var desk: Session?
    var window: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let session = Session()
        desk = session
        let commands = NSMenu()
        let menu = NSMenu()
        menu.addItem(withTitle: "About LieToMe", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Hide LieToMe", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        menu.addItem(withTitle: "Quit LieToMe", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        commands.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = menu
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Open video…", action: #selector(openFile), keyEquivalent: "o").target = self
        file.addItem(withTitle: "Choose a window…", action: #selector(goLive), keyEquivalent: "l").target = self
        file.addItem(withTitle: "Return to sources", action: #selector(home), keyEquivalent: "0").target = self
        let stop = file.addItem(withTitle: "Stop live capture", action: #selector(stopLive), keyEquivalent: ".")
        stop.keyEquivalentModifierMask = [.command, .shift]
        stop.target = self
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        commands.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = file
        let edit = NSMenu(title: "Edit")
        for (title, key, selector) in [("Undo", "z", "undo:"), ("Cut", "x", "cut:"), ("Copy", "c", "copy:"),
                                       ("Paste", "v", "paste:"), ("Select All", "a", "selectAll:")] {
            edit.addItem(withTitle: title, action: Selector(selector), keyEquivalent: key)
        }
        commands.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = commands
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 940)
        session.showEvents = visible.width >= 1180
        let frame = NSRect(x: 0, y: 0, width: min(1480, visible.width - 30), height: min(1020, visible.height - 52))
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        self.window = window
        window.title = "LieToMe · Alpha"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = NSColor(red: 0.04, green: 0.065, blue: 0.08, alpha: 1)
        window.contentView = NSHostingView(rootView: Desk(s: session).padding(.top, 2))
        window.setContentSize(frame.size)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

    }

    @objc func stopLive() { desk?.stopLive() }
    @objc func openFile() { if desk?.mode != .live, desk?.sheet == nil { desk?.openMovie() } }
    @objc func home() {
        guard let desk, desk.sheet == nil, desk.mode != .live || desk.liveEnded else { return }
        desk.closeSource()
    }
    @objc func goLive() {
        guard let desk, desk.sheet == nil, desk.mode != .live else { return }
        desk.choose(.live)
    }
    func application(_ sender: NSApplication, open urls: [URL]) {
        guard let url = urls.first, url.isFileURL, let desk, desk.sheet == nil, desk.mode != .live else { return }
        desk.load(.local(url))
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { desk?.shutdown() }
}
