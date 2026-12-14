import SwiftUI
import AVFoundation

@main
@MainActor
enum TelemioApp {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "--check-device" {
            guard args.count <= 2, let pref = FaceDetector.ComputePreference(rawValue: args.dropFirst().first ?? "automatic")
            else { exit(2) }
            let report = MacCheck.run(preference: pref)
            guard let data = try? JSONEncoder().encode(report) else { exit(1) }
            print(String(decoding: data, as: UTF8.self))
            exit(report.landmarks.count ?? 0 > 0 && report.shoulders.count ?? 0 > 0 ? 0 : 3)
        }
        if args.first == "--benchmark-pair" || args.first == "--metrics" {
            Task { @MainActor in
                let options = Array(args.dropFirst())
                let cold = await MetricsCommand.run(options)
                if args.first == "--metrics" { print(cold.json); exit(cold.code) }
                guard cold.code == 0 else { print(cold.json); exit(cold.code) }
                // A fresh Session in the same process retains framework caches only.
                let warm = await MetricsCommand.run(options)
                print(#"{"schemaVersion":1,"kind":"benchmark","cold":\#(cold.json),"warm":\#(warm.json)}"#)
                exit(warm.code)
            }
            // AVPlayer callbacks and Session delivery require the main run loop.
            while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2)) }
        }
        if args.first == "--validate-captions" || args.first == "--validate-coaching" ||
            args.first == "--validate-wording" || args.first == "--validate-links" {
            do {
                print(String(decoding: try TranscriptValidation.run(args), as: UTF8.self))
                exit(0)
            } catch {
                print(#"{"schemaVersion":1,"kind":"validationError","error":"invalidOrUnsupportedInput"}"#)
                exit(2)
            }
        }
        if args.first == "--validate-voice" {
            guard args.count == 3 else { print(#"{"kind":"voiceValidation","error":"arguments"}"#); exit(2) }
            Task.detached {
                do {
                    let json = try await VoiceValidation.run(video: URL(fileURLWithPath: args[1]),
                                                             annotations: URL(fileURLWithPath: args[2]))
                    print(json)
                    exit(0)
                } catch {
                    print(#"{"kind":"voiceValidation","error":"invalidLabelsOrUnavailableInput"}"#)
                    exit(1)
                }
            }
            dispatchMain()
        }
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
                    print("Timing check failed. Check local audio and video tracks.")
                    exit(1)
                }
            }
            dispatchMain()
        }
        if (args.first == "--analyze-audio" && (2...5).contains(args.count))
            || (args.first == "--validate" && args.count == 3) {
            let url = URL(fileURLWithPath: args[1])
            Task.detached {
                do {
                    if args[0] == "--validate" {
                        print(try await ResearchValidation.run(video: url, annotations: URL(fileURLWithPath: args[2])))
                    } else {
                        let captions = try args.count >= 3 ? TranscriptParser.parse(URL(fileURLWithPath: args[2])) : []
                        var points: [VoicePoint] = []
                        let audit = AudioAudit()
                        try await VoiceScan.run(url, audit: audit) { points.append(contentsOf: $0) }
                        guard let end = points.last?.time else { throw AudioReader.Failure.noAudio }
                        let report = AcousticReport.build(points: points, lines: captions, through: end)
                        if args.count >= 4 {
                            let file = URL(fileURLWithPath: args[3])
                            let ext = file.pathExtension.lowercased()
                            guard ["csv", "json"].contains(ext) else { throw CocoaError(.fileWriteInvalidFileName) }
                            let query = CorrelationQuery(args.count == 5 ? args[4] : "")
                            if let reason = query.unsupported { print(reason); exit(2) }
                            let index = CorrelationEngine(lines: captions, events: [], voice: points,
                                                          milestones: [], through: end)
                            let matches = index.search(query)
                            let export = CorrelationReport(matches, query: query)
                            let data = try ext == "csv" ? export.csv() : export.json()
                            try data.write(to: file, options: .withoutOverwriting)
                            print("sequences=\(matches.count)")
                        }
                        print(String(format: "through=%.3f", end)
                              + " windows=\(report.pointsCount) stableWindows=\(report.qualityWindows)"
                              + " turns=\(report.turns.count) moments=\(report.moments.count)"
                              + " captions=\(captions.count) labeledSpeakers=\(report.speakers.count)"
                              + audit.fields(for: points))
                    }
                    exit(0)
                } catch {
                    print("Analysis or validation failed. Check local inputs and the output destination.")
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
                    var peakAt = 0.0
                    var ms = 0.0
                    let start = CACurrentMediaTime()
                    try await Analyzer.scan(url) { batch in
                        count += batch.count
                        boxesOnly = boxesOnly || batch.boxesOnly
                        ms += batch.costMS
                        if batch.maxFaces > faces,
                           let peak = batch.frames.first(where: { $0.faces.count == batch.maxFaces }) {
                            faces = batch.maxFaces
                            peakAt = peak.time
                        }
                        events += batch.events.count
                    }
                    let elapsed = CACurrentMediaTime() - start
                    print("frames=\(count) maxFaces=\(faces) firstPeakAt=\(peakAt) boxesOnly=\(boxesOnly) movements=\(events) meanAnalysisMS=\(ms / Double(max(count,1))) elapsed=\(elapsed)")
                    exit(0)
                } catch {
                    print("Analysis failed. Check the input format and local read access.")
                    exit(1)
                }
            }
            dispatchMain()
        }
        if args.first == "--snapshot" || args.first == "--snapshot-track" {
            let focused = args.first == "--snapshot-track"
            let count = focused ? 5 : 4
            guard (count...(count + 1)).contains(args.count), let instant = Double(args[2]), instant.isFinite, instant >= 0,
                  args[3].lowercased().hasSuffix(".png") else { exit(2) }
            let input = URL(fileURLWithPath: args[1]), output = URL(fileURLWithPath: args[3])
            Task { @MainActor in
                let session = Session(readHistory: false)
                do {
                    try await session.prepareExport(input, at: instant, captions: args.count > count ? URL(fileURLWithPath: args[count]) : nil)
                    if focused {
                        let faces = session.currentFrame?.faces ?? []
                        let id = args[4] == "auto" ? faces.max { $0.box.width < $1.box.width }?.id : Int(args[4])
                        guard let id, faces.contains(where: { $0.id == id }) else {
                            print("The requested track is unavailable at this time.")
                            session.shutdown()
                            exit(3)
                        }
                        session.inspectTrack(id)
                    }
                    let view = Desk(s: session, preview: true).frame(width: 1536, height: 1030)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 1
                    guard let image = renderer.cgImage,
                          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                    else { throw CocoaError(.fileWriteUnknown) }
                    try png.write(to: output, options: .withoutOverwriting)
                    print("\(session.voice.points.count) audio windows  ·  frame at \(session.time) s")
                    session.shutdown()
                    exit(0)
                } catch {
                    print("Snapshot failed. Check local inputs and choose a new PNG filename.")
                    exit(1)
                }
            }
            // ImageRenderer needs the macOS main thread. Keep that run loop
            // servicing MainActor jobs until the export has completed.
            while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2)) }
        }
        if args.count == 2 && (args[0] == "--preview" || args[0] == "--preview-brand") {
            let session = Session(readHistory: false)
            let url = URL(fileURLWithPath: args[1])
            let view = args[0] == "--preview-brand"
                ? AnyView(TelemioBanner().frame(width: 820, height: 228))
                : AnyView(Desk(s: session, preview: true).frame(width: 1280, height: 800))
            let renderer = ImageRenderer(content: view)
            renderer.scale = args[0] == "--preview-brand" ? 2 : 1
            guard let image = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { exit(2) }
            do { try png.write(to: url) } catch { exit(2) }
            session.shutdown()
            return
        }
        #if DEBUG
        if args.first == "--moment-take" {
            Task { @MainActor in
                do { try await ReviewTake.moments(args); exit(0) }
                catch { print("Moment take stopped", error); exit(1) }
            }
            while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2)) }
        }
        if args.first == "--review-take" {
            Task { @MainActor in
                do { try await ReviewTake.run(args); exit(0) }
                catch { print("Native review take failed. Check timing, local inputs and output path."); exit(1) }
            }
            while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2)) }
        }
        if args == ["--scenario"] {
            Task { @MainActor in exit(await ScenarioDriver.run()) }
            while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2)) }
        }
        let journey = WorkflowJourney.launchIfRequested(args)
        #endif
        let application = NSApplication.shared
        let delegate = Desktop()
        #if DEBUG
        delegate.journey = journey
        #endif
        application.setActivationPolicy(.regular)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
private final class Desktop: NSObject, NSApplicationDelegate, NSWindowDelegate {
    #if DEBUG
    var journey: WorkflowJourney?
    #endif
    var desk: Session?
    private var finder = FinderOpenQueue()
    var window: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if journey == nil { Task.detached(priority: .utility) { PrivateWorkspace.recover() } }
        let session = journey?.session ?? Session()
        #else
        Task.detached(priority: .utility) { PrivateWorkspace.recover() }
        let session = Session()
        #endif
        session.usePreferences(.standard)
        desk = session
        let commands = NSMenu()
        let menu = NSMenu()
        menu.addItem(withTitle: "About Telemio", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Hide Telemio", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        menu.addItem(withTitle: "Quit Telemio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
        let frame = NSRect(x: 0, y: 0, width: min(1480, visible.width - 30), height: min(1020, visible.height - 52))
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        self.window = window
        window.title = "Telemio · Alpha"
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
        #if DEBUG
        if let journey { Task { await journey.finish(window) } }
        #endif
        for batch in finder.drain() { session.acceptDrop(batch) }
    }

    @objc func showSettings() { if desk?.sheet == nil { desk?.choose(.settings) } }
    @objc func checkForUpdates() {
        guard let desk else { return }
        desk.settingsTab = 2
        if desk.check == nil { desk.checkMac() }
        if desk.sheet == nil { desk.choose(.settings) }
        desk.checkForUpdates()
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
        #if DEBUG
        guard journey == nil else { return }
        #endif
        for batch in finder.receive(urls, ready: desk != nil) { desk?.acceptDrop(batch) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { desk?.shutdown() }
}
