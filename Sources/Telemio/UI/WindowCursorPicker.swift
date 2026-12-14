import AppKit
import CoreGraphics
import Foundation

/// Interactive on-screen cursor window picker.
///
/// Covers each display with a transparent borderless overlay window that captures
/// pointer movement, swallows clicks (preventing accidental clicks inside meeting
/// apps), highlights the frontmost capturable window in real time, and supports
/// Escape or right-click cancellation without requiring Accessibility permissions.
@MainActor
final class WindowCursorPicker {
    struct Candidate: Equatable, Sendable {
        let id: CGWindowID
        let frame: CGRect
    }

    private var overlays: [OverlayWindow] = []
    private var windows: [CaptureWindow] = []
    private var candidates: [Candidate] = []
    private var byID: [CGWindowID: CaptureWindow] = [:]
    private var hoveredID: CGWindowID?
    private var hiddenHostWindow: NSWindow?
    private var onComplete: ((CaptureWindow?) -> Void)?

    /// Converts Cocoa global bottom-left coordinates (`NSEvent.mouseLocation`) to
    /// Quartz global top-left coordinates (`SCWindow.frame` / `CGWindowBounds`).
    static func quartzPoint(fromCocoa point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    /// Converts a Quartz global top-left rectangle to Cocoa global bottom-left coordinates.
    static func cocoaRect(fromQuartz rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(x: rect.origin.x,
               y: primaryScreenHeight - rect.origin.y - rect.size.height,
               width: rect.size.width,
               height: rect.size.height)
    }

    /// Returns the frontmost candidate window ID containing `quartzPoint` using
    /// the front-to-back Z-order from `CGWindowListCopyWindowInfo`.
    static func hitTest(quartzPoint: CGPoint,
                        zOrderedIDs: [CGWindowID],
                        candidates: [Candidate]) -> CGWindowID? {
        let map = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0.frame) })
        for id in zOrderedIDs {
            if let frame = map[id], frame.contains(quartzPoint) {
                return id
            }
        }
        // Fallback if Z-order list omitted a candidate (e.g. different space ordering).
        return candidates.first(where: { $0.frame.contains(quartzPoint) })?.id
    }

    func begin(windows: [CaptureWindow], hostWindow: NSWindow?, completion: @escaping (CaptureWindow?) -> Void) {
        cancel()
        guard !windows.isEmpty, !NSScreen.screens.isEmpty else {
            completion(nil)
            return
        }
        self.windows = windows
        self.candidates = windows.map { Candidate(id: $0.id, frame: $0.frame) }
        self.byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        self.onComplete = completion
        self.hiddenHostWindow = hostWindow

        hostWindow?.alphaValue = 0.0
        hostWindow?.ignoresMouseEvents = true

        for screen in NSScreen.screens {
            let overlay = OverlayWindow(screen: screen) { [weak self] event in
                self?.handle(event: event)
            }
            overlay.orderFrontRegardless()
            overlays.append(overlay)
        }
        if let first = overlays.first {
            first.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()
        updateHover(atCocoaPoint: NSEvent.mouseLocation)
    }

    func cancel() {
        finish(with: nil)
    }

    private func finish(with picked: CaptureWindow?) {
        let completion = onComplete
        onComplete = nil
        if !overlays.isEmpty {
            NSCursor.pop()
        }
        for overlay in overlays {
            overlay.orderOut(nil)
        }
        overlays.removeAll()
        windows.removeAll()
        candidates.removeAll()
        byID.removeAll()
        hoveredID = nil

        if let host = hiddenHostWindow {
            host.alphaValue = 1.0
            host.ignoresMouseEvents = false
            host.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            hiddenHostWindow = nil
        }
        completion?(picked)
    }

    private func handle(event: OverlayEvent) {
        switch event {
        case .moved:
            updateHover(atCocoaPoint: NSEvent.mouseLocation)
        case .clicked:
            updateHover(atCocoaPoint: NSEvent.mouseLocation)
            let chosen = hoveredID.flatMap { byID[$0] }
            finish(with: chosen)
        case .cancelled:
            finish(with: nil)
        }
    }

    private func updateHover(atCocoaPoint cocoaPoint: CGPoint) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let quartzPt = Self.quartzPoint(fromCocoa: cocoaPoint, primaryScreenHeight: primaryHeight)
        let zIDs = Self.onScreenZOrderWindowIDs(excludingPID: ProcessInfo.processInfo.processIdentifier)
        let matchID = Self.hitTest(quartzPoint: quartzPt, zOrderedIDs: zIDs, candidates: candidates)
        guard matchID != hoveredID || matchID != nil else { return }
        hoveredID = matchID

        let match = matchID.flatMap { byID[$0] }
        let highlightCocoa = match.map { Self.cocoaRect(fromQuartz: $0.frame, primaryScreenHeight: primaryHeight) }
        for overlay in overlays {
            overlay.updateHighlight(globalCocoaRect: highlightCocoa,
                                    appName: match?.appName,
                                    windowTitle: match?.windowTitle,
                                    icon: match?.appIcon)
        }
    }

    private static func onScreenZOrderWindowIDs(excludingPID: pid_t) -> [CGWindowID] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        var ids: [CGWindowID] = []
        ids.reserveCapacity(list.count)
        for info in list {
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == excludingPID { continue }
            if let layer = info[kCGWindowLayer as String] as? Int, layer != 0 { continue }
            if let num = info[kCGWindowNumber as String] as? UInt32 {
                ids.append(CGWindowID(num))
            }
        }
        return ids
    }
}

private enum OverlayEvent {
    case moved
    case clicked
    case cancelled
}

@MainActor
private final class OverlayWindow: NSWindow {
    private let overlayView: OverlayHighlightView

    init(screen: NSScreen, onEvent: @escaping (OverlayEvent) -> Void) {
        self.overlayView = OverlayHighlightView(frame: CGRect(origin: .zero, size: screen.frame.size), onEvent: onEvent)
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        self.level = .screenSaver
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = false
        self.ignoresMouseEvents = false
        self.acceptsMouseMovedEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.contentView = overlayView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func updateHighlight(globalCocoaRect: CGRect?, appName: String?, windowTitle: String?, icon: NSImage?) {
        if let global = globalCocoaRect {
            let local = CGRect(x: global.origin.x - frame.origin.x,
                               y: global.origin.y - frame.origin.y,
                               width: global.size.width,
                               height: global.size.height)
            let visible = local.intersects(overlayView.bounds) ? local : nil
            overlayView.highlightRect = visible
        } else {
            overlayView.highlightRect = nil
        }
        overlayView.appName = appName
        overlayView.windowTitle = windowTitle
        overlayView.appIcon = icon
        overlayView.needsDisplay = true
    }
}

@MainActor
private final class OverlayHighlightView: NSView {
    var highlightRect: CGRect?
    var appName: String?
    var windowTitle: String?
    var appIcon: NSImage?
    private let onEvent: (OverlayEvent) -> Void

    init(frame: CGRect, onEvent: @escaping (OverlayEvent) -> Void) {
        self.onEvent = onEvent
        super.init(frame: frame)
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseMoved(with event: NSEvent) { onEvent(.moved) }
    override func mouseDragged(with event: NSEvent) { onEvent(.moved) }
    override func mouseDown(with event: NSEvent) { onEvent(.clicked) }
    override func rightMouseDown(with event: NSEvent) { onEvent(.cancelled) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onEvent(.cancelled)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // Subtle dim scrim so the highlighted target window pops clearly.
        NSColor(calibratedWhite: 0.02, alpha: 0.14).setFill()
        bounds.fill()

        // Top center instruction banner on every display.
        let bannerText = "Move cursor over a window and click to select  ·  Press Esc to cancel"
        let bannerAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let bannerSize = (bannerText as NSString).size(withAttributes: bannerAttrs)
        let bannerRect = CGRect(x: (bounds.width - bannerSize.width - 32) * 0.5,
                                y: bounds.height - 72,
                                width: bannerSize.width + 32,
                                height: 34)
        let bannerPath = NSBezierPath(roundedRect: bannerRect, xRadius: 17, yRadius: 17)
        NSColor(calibratedRed: 0.05, green: 0.09, blue: 0.12, alpha: 0.92).setFill()
        bannerPath.fill()
        NSColor(calibratedRed: 0.20, green: 0.86, blue: 0.78, alpha: 0.65).setStroke()
        bannerPath.lineWidth = 1.25
        bannerPath.stroke()
        (bannerText as NSString).draw(at: CGPoint(x: bannerRect.minX + 16, y: bannerRect.minY + 9),
                                      withAttributes: bannerAttrs)

        guard let rect = highlightRect else { return }
        let aqua = NSColor(calibratedRed: 0.20, green: 0.86, blue: 0.78, alpha: 1.0)
        let inset = rect.insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(roundedRect: inset, xRadius: 10, yRadius: 10)
        aqua.withAlphaComponent(0.14).setFill()
        path.fill()
        aqua.setStroke()
        path.lineWidth = 3.5
        path.stroke()

        // Floating window badge anchored inside top-left of highlighted window.
        let label = [appName, windowTitle].compactMap { s -> String? in
            guard let s, !s.isEmpty else { return nil }
            return s
        }.joined(separator: " — ")
        guard !label.isEmpty else { return }

        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let displayLabel = label.count > 64 ? String(label.prefix(63)) + "…" : label
        let textSize = (displayLabel as NSString).size(withAttributes: badgeAttrs)
        let iconSpace: CGFloat = appIcon != nil ? 26 : 0
        let pillW = min(max(120, textSize.width + iconSpace + 28), max(120, inset.width - 24))
        let pillH: CGFloat = 34
        let pillX = min(max(inset.minX + 12, 12), bounds.width - pillW - 12)
        let pillY = min(max(inset.maxY - pillH - 12, 12), bounds.height - pillH - 86)
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 9, yRadius: 9)
        NSColor(calibratedRed: 0.04, green: 0.08, blue: 0.11, alpha: 0.94).setFill()
        pillPath.fill()
        aqua.setStroke()
        pillPath.lineWidth = 1.5
        pillPath.stroke()

        if let icon = appIcon {
            icon.draw(in: CGRect(x: pillRect.minX + 9, y: pillRect.minY + 7, width: 20, height: 20))
        }
        let textRect = CGRect(x: pillRect.minX + 12 + iconSpace, y: pillRect.minY + 8,
                              width: pillRect.width - iconSpace - 22, height: 20)
        (displayLabel as NSString).draw(in: textRect, withAttributes: badgeAttrs)
    }
}
