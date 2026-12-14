#if DEBUG
import AppKit

extension WorkflowJourney {
    /// Only an ad hoc QA bundle can activate this in-process runner. No
    /// sockets, global key events, trusted AX client or display grabs.
    static var finderLaunch: Bool {
        Bundle.main.bundleIdentifier == "dev.telemio.journey" &&
            Bundle.main.url(forResource: "fixture-desktop", withExtension: "flag") != nil
    }

    static var artifacts: URL { Bundle.main.bundleURL.deletingLastPathComponent() }

    static func launchIfRequested(_ args: [String]) -> WorkflowJourney? {
        guard Bundle.main.bundleIdentifier == "dev.telemio.journey" else { return nil }
        guard finderLaunch || args == ["--model"] || args == ["--desktop"] else { exit(2) }
        if finderLaunch, FileManager.default.fileExists(atPath: artifacts.appending(path: "report.json").path) {
            exit(2)
        }
        guard let run = try? WorkflowJourney() else { exit(1) }
        if !finderLaunch && args == ["--model"] {
            Task { await run.finish(nil) }
            while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2)) }
        }
        let settings = UserDefaults.standard
        settings.set(true, forKey: "assistant.localEngine")
        settings.set("8080", forKey: "assistant.localPort")
        settings.set("fixture", forKey: "assistant.localAlias")
        return run
    }

    func finish(_ window: NSWindow?) async -> Never {
        var failure: String?
        do {
            if let window { try await desktop(window) }
            else { try await model() }
            try validate(desktop: window != nil)
        } catch let error as Failure { failure = error.stage }
        catch { failure = "fixtureOrMedia" }
        let report: [String: Any] = [
            "schemaVersion": 1, "kind": window == nil ? "modelJourney" : "desktopJourney",
            "passed": checks, "failed": failure ?? NSNull(), "count": checks.count,
            "hardwareCapture": false, "physicalDrop": false, "assistantSent": false,
            "desktopControls": window != nil,
            "unverified": ["physicalVoiceOver", "physicalGestures", "permissionPrompts",
                           "liveHardware", "realSpeakerLinks", "realModelInference", "visualApproval"]
        ]
        clean()
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: .sortedKeys) else { exit(1) }
        if Self.finderLaunch {
            do { try data.write(to: Self.artifacts.appending(path: "report.json"), options: .withoutOverwriting) }
            catch { exit(1) }
        }
        print(String(decoding: data, as: UTF8.self))
        exit(failure == nil ? 0 : 1)
    }

    // A SwiftUI popover can be a separate window rather than an attached sheet.
    // Query only this fixture application's own accessibility tree.
    private func surfaces(_ window: NSWindow) -> [NSWindow] {
        if let sheet = window.attachedSheet { return [sheet.attachedSheet ?? sheet] }
        return [window] + NSApp.windows.filter { $0 !== window && $0.isVisible }
    }

    private func find(_ id: String, in window: NSWindow) -> AnyObject? {
        var visited = Set<ObjectIdentifier>()
        var pending: [Any] = surfaces(window).map { $0 as Any }
        while let next = pending.popLast(), visited.count < 5000 {
            // SwiftUI can expose an accessibility node that supports the public
            // AppKit selectors without adopting the full NSAccessibility protocol.
            let node = next as AnyObject
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            if node.accessibilityIdentifier?() == id { return node }
            pending.append(contentsOf: node.accessibilityChildren?() ?? [])
        }
        return nil
    }

    private func control(_ id: String, in window: NSWindow) async throws -> AnyObject {
        try await wait(id + ".present") { self.find(id, in: window) != nil }
        guard let node = find(id, in: window) else { throw Failure(stage: id + ".detached") }
        return node
    }

    func press(_ id: String, in window: NSWindow, name: String? = nil) async throws {
        // SwiftUI publishes controls while the sheet is still resizing.
        // Wait for the real target to fit and re-resolve the node after layout.
        try await wait(id + ".laidOut") {
            guard let node = self.find(id, in: window), let frame = node.accessibilityFrame?(),
                  frame.width > 0, frame.height > 0 else { return false }
            if let name, ![node.accessibilityLabel?(), node.accessibilityTitle?()].contains(name) { return false }
            return self.surfaces(window).contains { $0.frame.insetBy(dx: -1, dy: -1).contains(frame) }
        }
        let button = try await control(id, in: window)
        if let name {
            try check(id + ".name", [button.accessibilityLabel?(), button.accessibilityTitle?()].contains(name))
        }
        let frame = button.accessibilityFrame?() ?? .zero
        let visible = surfaces(window).contains { $0.frame.insetBy(dx: -1, dy: -1).contains(frame) }
        try check(id + ".visible", frame.width > 0 && frame.height > 0 && visible)
        let oldSetting = session.goalsEnabled
        try check(id + ".enabled", button.isAccessibilityEnabled?() == true)
        // See also the postcondition following every press. Native SwiftUI
        // accessibility proxies can return false before delivering the change.
        if button.accessibilityPerformPress?() != true {
            await Task.yield()
            if id == "source.goals", oldSetting == session.goalsEnabled {
                button.setAccessibilityValue?(NSNumber(value: !oldSetting))
            }
        }
    }

    @discardableResult
    private func snapshot(_ id: String, _ window: NSWindow, sheet: Bool = false,
                          previous: [Int]? = nil) throws -> [Int] {
        // The shell creates a fresh, private output directory. Cache only the
        // application's own fixture view, never the screen or another window.
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { throw Failure(stage: "snapshot") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure(stage: "snapshot") }
        try data.write(to: Self.artifacts.appending(path: id + ".png"), options: .withoutOverwriting)
        guard let samples = try? ScenarioAssertions.snapshot(data, minWidth: sheet ? 450 : 980,
                                                           minHeight: sheet ? 240 : 690, previous: previous)
        else { throw Failure(stage: id + ".pixels") }
        try check(id + ".snapshot", window.isVisible)
        return samples
    }

    private func readText(_ element: AnyObject) -> String? {
        let value: Any? = element.accessibilityValue?()
        return value as? String
    }

    /// Setting the AX value alone can change a text field's visible value
    /// without notifying SwiftUI. Edit through the fixture's field editor.
    private func enterText(_ string: String, field: AnyObject, in window: NSWindow) async {
        field.setAccessibilityFocused?(true)
        await Task.yield()
        let bounds = field.accessibilityFrame?() ?? .zero
        let active = surfaces(window).last(where: { $0.frame.contains(bounds) }) ?? window
        func locate(_ view: NSView) -> NSTextField? {
            if let text = view as? NSTextField, text.isEditable, let host = view.window,
               host.convertToScreen(text.convert(text.bounds, to: nil)).contains(
                    CGPoint(x: bounds.midX, y: bounds.midY)) { return text }
            for child in view.subviews {
                if let text = locate(child) { return text }
            }
            return nil
        }
        if let text = (field as? NSTextField) ?? active.contentView.flatMap(locate) {
            text.selectText(nil)
            if let editor = text.currentEditor() as? NSTextView {
                editor.insertText(string, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                return
            }
            text.stringValue = string
            text.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: text))
            return
        }
        if let editor = active.firstResponder as? NSTextView, editor.isFieldEditor,
           active.convertToScreen(editor.convert(editor.bounds, to: nil)).intersects(bounds) {
            editor.insertText(string, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            return
        }
        field.setAccessibilityValue?(string)
    }

    private func snapshotTranscript(in window: NSWindow) throws {
        guard let sheet = window.attachedSheet else { throw Failure(stage: "transcriptSheet") }
        try snapshot("transcript", sheet, sheet: true)
    }

    private func setSpeaker(in window: NSWindow) async throws {
        let field = try await control("transcript.name", in: window)
        await enterText("Guest", field: field, in: window)
        try await wait("batchInput") {
            self.readText(field) == "Guest" &&
            self.find("transcript.assign", in: window)?.isAccessibilityEnabled?() == true
        }
    }

    private func transcriptControls(_ window: NSWindow) async throws {
        let s = session, original = s.lines
        try await press("desk.transcript", in: window)
        try await wait("transcriptOpen") { s.sheet == .transcript && window.attachedSheet != nil }
        try await press("transcript.turn.1", in: window)
        _ = try await control("transcript.name", in: window)
        try await press("transcript.turn.2", in: window)
        try await wait("batchSelection") {
            guard let button = self.find("transcript.assign", in: window) else { return false }
            return [button.accessibilityLabel?(), button.accessibilityTitle?()].contains("Apply to 2")
        }
        try await setSpeaker(in: window)
        try check("commitSpeaker", window.attachedSheet?.makeFirstResponder(nil) == true)
        try await press("transcript.assign", in: window, name: "Apply to 2")
        try await wait("batch") { s.lines.filter { $0.speaker == "Guest" }.count == 2 }
        try await press("transcript.preview", in: window)
        _ = try await control("transcript.back", in: window)
        try await wait("previewLaidOut") {
            guard let sheet = window.attachedSheet,
                  let back = self.find("transcript.back", in: window)?.accessibilityFrame?(),
                  let close = self.find("panel.close", in: window)?.accessibilityFrame?() else { return false }
            return sheet.frame.contains(back) && sheet.frame.contains(close)
        }
        try snapshotTranscript(in: window)
        try check("transcriptPreview", s.previewTranscript().map {
            String(decoding: $0.data, as: UTF8.self).contains("Guest")
        } == true)
        try await press("transcript.back", in: window)
        try await press("transcript.undo", in: window)
        try await wait("batchUndo") { s.lines == original }
        // Undo reconstructs the sheet contents and changes its size. Let
        // AppKit deliver the layout before resolving the Close button.
        try await wait("undoReflected") {
            self.find("transcript.undo", in: window)?.isAccessibilityEnabled?() != true
        }
        try check("singleTranscript", s.sheet == .transcript && window.sheets.count == 1)
        try await press("panel.close", in: window)
        try await wait("transcriptDismissed") { s.sheet == nil }
        try await wait("transcriptClosed") { s.sheet == nil && window.attachedSheet == nil && window.sheets.isEmpty }
        if !s.message.isEmpty {
            try await press("status.dismiss", in: window)
            try await wait("statusDismissed") { s.message.isEmpty }
        }
    }

    private func reactionControls(_ window: NSWindow, previous: [Int]) async throws {
        let s = session
        try prepareReaction()
        try await press("desk.inspector", in: window)
        try await wait("inspectorShown") { s.showEvents && s.showSignals }
        try await press("desk.diagnostics", in: window)
        try await wait("reviewShown") { !s.diagnostics && s.reviewPanel }
        try await press("review.wording", in: window, name: "Review reactions")
        try await press("reaction.keep", in: window, name: "Keep Interested")
        try await wait("reactionAccepted") { s.reactionEvents.first?.decision == .accepted }
        _ = try await control("reaction.edit", in: window)
        try snapshot("reactions", window, previous: previous)
        try await press("reaction.edit", in: window)
        let topic = try await control("reaction.topic", in: window)
        await enterText(String(repeating: "a", count: 81), field: topic, in: window)
        try await wait("topicRejected") {
            self.find("reaction.apply", in: window)?.isAccessibilityEnabled?() == false
                && self.readText(topic)?.count == 81
        }
        await enterText("pilot", field: topic, in: window)
        try await wait("topicValid") {
            self.find("reaction.apply", in: window)?.isAccessibilityEnabled?() == true && self.readText(topic) == "pilot"
        }
        try await press("reaction.apply", in: window)
        try await wait("reviewEdited") {
            s.reactionEvents.first?.topic == "pilot" && self.find("reaction.apply", in: window) == nil
        }
        try await press("reaction.add", in: window)
        _ = try await control("reaction.label", in: window)
        try await press("reaction.cancel", in: window)
        try await wait("markCancelled") {
            self.find("reaction.cancel", in: window) == nil && s.reactionEvents.count == 1
                && s.reactionEvents.first?.topic == "pilot"
        }
        try await press("reaction.dismiss", in: window)
        try await wait("reactionDismissed") { s.reactionEvents.isEmpty }
        try await press("reaction.undo", in: window)
        try await wait("reactionUndo") { s.reactionEvents.first?.topic == "pilot" }
        for repeatPlayback in [false, true] {
            let key = repeatPlayback ? "reaction.loop" : "reaction.replay"
            try await press(key, in: window)
            try await wait(key + ".playing") {
                s.playing && !s.seekPending && s.loop.isActive && s.loop.repeating == repeatPlayback
                    && s.loop.start == 1.5 && s.loop.end == 4
            }
            try await wait(key + ".range") {
                guard let interval = self.find("player.interval", in: window) else { return false }
                let text = self.readText(interval) ?? interval.accessibilityLabel?() ?? ""
                return text.contains("00:01.500") && text.contains("00:04.000")
            }
            try await press("player.play", in: window, name: "Pause")
            try await wait(key + ".paused") { !s.playing }
            s.clearLoop()
            s.seek(3.5)
            try await wait(key + ".returned") { !s.seekPending && abs(s.time - 3.5) < 0.02 }
        }
        s.undoTranscriptEdit()
        try check("anchorCleared", s.reactionEvents.isEmpty && s.lines[2].text == "Our budget is ready.")
        try await press("desk.inspector", in: window)
        try await wait("inspectorHidden") { !s.reviewPanel }
    }

    private func desktop(_ window: NSWindow) async throws {
        let s = session
        try fixtures()
        window.setContentSize(NSSize(width: 1024, height: 720))
        window.center()
        try await press("source.goals", in: window)
        try await wait("disabled") { !s.goalsEnabled }
        try await press("source.goals", in: window)
        try await wait("enabled") { s.goalsEnabled }
        let source = try snapshot("sources", window)
        window.setContentSize(NSSize(width: 1280, height: 800))
        try await loadFixture()
        try await press("desk.diagnostics", in: window)
        try await wait("diagnostics") { s.diagnostics && s.showEvents }
        try await press("desk.inspector", in: window)
        try await wait("initialDiagnosticsCollapsed") { !s.showEvents }
        try await press("hud.detail", in: window, name: "Detailed tracking")
        try await wait("compact") { s.showHUD && !s.showDetails }
        try await press("hud.visible", in: window, name: "Facial overlays")
        try await wait("hidden") { !s.showHUD }
        let detail = try await control("hud.detail", in: window)
        try await wait("detailDisabled") { detail.isAccessibilityEnabled?() == false }
        try await press("hud.visible", in: window)
        try await wait("shown") { s.showHUD }
        try await press("hud.detail", in: window)
        try await wait("detailed") { s.showHUD && s.showDetails }
        try await press("player.next", in: window, name: "Next frame")
        try await wait("stepped") { !s.seekPending && s.time > 0 }
        let recording = try snapshot("recording", window, previous: source)
        try await press("desk.moments", in: window)
        let query = try await control("search.query", in: window)
        query.setAccessibilityValue?("budget")
        try await wait("query") { self.readText(query) == "budget" }
        try await press("search.hit.c2", in: window)
        try await wait("hit") { s.sheet == nil && window.attachedSheet == nil && !s.seekPending && abs(s.time - 1.5) < 0.02 }
        try await press("desk.compare", in: window)
        try await wait("compared") { s.compareImages.count == 2 && s.sheet == .compare }
        try await press("panel.close", in: window)
        try await wait("returned") {
            // A background launch cannot own the keyboard until macOS activates it.
            window.attachedSheet == nil && s.sheet == nil && window.isVisible &&
                window.canBecomeKey && (!NSApp.isActive || window.isKeyWindow)
        }
        try await press("desk.mark", in: window, name: "Bookmark current time")
        try await wait("marked") { s.marks.count == 1 }
        s.seek(3.5)
        try await wait("cutoff") { !s.seekPending && abs(s.time - 3.5) < 0.02 }
        try await press("desk.assistant", in: window)
        // The editor opens a separate request review. Only that review can
        // enable dispatch. Exercise both states without ever pressing Send.
        try check("noDirectSend", find("assistant.send", in: window) == nil)
        try await press("assistant.preview", in: window)
        let send = try await control("assistant.send", in: window)
        try check("unapproved", send.isAccessibilityEnabled?() == false)
        let payload = try await control("assistant.payload", in: window)
        let body = readText(payload) ?? payload.accessibilityLabel?() ?? ""
        try check("preview", body.contains("budget") && !body.contains("Later private turn"))
        try await press("assistant.consent", in: window)
        try await wait("sendAvailable") {
            self.find("assistant.send", in: window)?.isAccessibilityEnabled?() == true
        }
        try await press("assistant.done", in: window)
        try await press("assistant.preview", in: window)
        let again = try await control("assistant.send", in: window)
        try check("consentCleared", again.isAccessibilityEnabled?() == false)
        try await press("assistant.done", in: window)
        try await press("assistant.close", in: window)
        try await wait("previewClosed") { s.sheet == nil && window.attachedSheet == nil && window.sheets.isEmpty && s.assistantLines.isEmpty }
        try await transcriptControls(window)
        try await reactionControls(window, previous: recording)
        try await goalsAndHistory(window)
        try await wait("historyClosed") { window.attachedSheet == nil && s.sheet == nil }
        try await conversion()
        window.setContentSize(NSSize(width: 980, height: 690))
        s.beginLiveReview(title: "Fixture only")
        try await press("desk.moments", in: window)
        try await press("capture.stop.sheet", in: window, name: "Stop live capture")
        try await wait("stopInSheet") { s.liveEnded && window.attachedSheet == nil && s.sheet == nil }
        s.closeSource()
        s.beginLiveReview(title: "Fixture only")
        guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: ">", charactersIgnoringModifiers: ".", isARepeat: false, keyCode: 47)
        else { throw Failure(stage: "stopKey") }
        try check("stopKey", NSApp.mainMenu?.performKeyEquivalent(with: key) == true && s.liveEnded)
    }
}
#endif
