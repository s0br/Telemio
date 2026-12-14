import CoreGraphics
import Foundation

/// A reduced preview and its measurements always come from the same capture callback.
struct LivePreview {
    let image: CGImage
    let frame: AnalysisFrame
    let aspect: CGFloat
}

/// The video thread never waits for the window. The UI consumes at most
/// one immutable snapshot per refresh, regardless of how long a menu is open.
final class LiveMailbox: @unchecked Sendable {
    enum PreviewUpdate {
        case hold
        case replace(LivePreview?)
    }

    struct Entry {
        var packet: Analyzer.Packet
        var aspect: CGFloat
        var preview: PreviewUpdate
        var caption: (text: String, time: Double)?
        var events: [MotionEvent]
    }

    private struct PendingPreview {
        let update: PreviewUpdate
        let aspect: CGFloat
    }

    private let lock = NSLock()
    private var latest: Entry?
    private var pendingPreview: PendingPreview?
    private var counts = LiveMetrics.Mailbox()
    private var closed = false
    private var onAvailable: (@Sendable () -> Void)?
    private var wakeupScheduled = false
    private var selected: Int?
    private var refreshRequested = false
    private var previewDue = -Double.infinity
    private var layout: (aspect: CGFloat, epoch: UInt64?, start: Double)?
    private var lastImageTime = -Double.infinity
    private var failedAt = -Double.infinity

    /// Spend the next preview slot early when the selected tile appears.
    /// The subsequent slot keeps its original deadline even across rapid
    /// selection changes. This never schedules an extra detector pass.
    func focus(on track: Int?) {
        lock.withLock {
            guard !closed, selected != track else { return }
            selected = track
            refreshRequested = track != nil
        }
    }

    func wantsPreview(_ frame: AnalysisFrame, after lastPreview: Double) -> Bool {
        lock.withLock {
            guard !closed, frame.time.isFinite, frame.time >= 0 else { return false }
            let period = 0.1, tolerance = 1e-6
            let due = max(lastPreview + period, previewDue)
            let visible = selected.map { id in frame.faces.contains { $0.id == id } } ?? false
            if selected != nil && !visible { refreshRequested = true }
            let focused = refreshRequested && visible
            if frame.time + tolerance >= due {
                previewDue = frame.time + period
            } else {
                guard focused, due <= lastPreview + period + tolerance,
                      frame.time - lastPreview + tolerance >= 1.0 / 30 else { return false }
                previewDue = due + period
            }
            if focused { refreshRequested = false }
            return true
        }
    }

    init(onAvailable: (@Sendable () -> Void)? = nil) {
        self.onAvailable = onAvailable
    }

    func setOnAvailable(_ handler: (@Sendable () -> Void)?) {
        let shouldFire: (@Sendable () -> Void)? = lock.withLock {
            guard !closed else { return nil }
            onAvailable = handler
            guard (latest != nil || pendingPreview != nil), !wakeupScheduled, let handler else { return nil }
            wakeupScheduled = true
            return handler
        }
        shouldFire?()
    }

    func stats() -> LiveMetrics.Mailbox {
        lock.withLock { counts }
    }

    func close() {
        lock.withLock {
            closed = true
            if latest != nil { counts.stale += 1 }
            selected = nil
            refreshRequested = false
            layout = nil
            latest = nil
            pendingPreview = nil
            counts.pending = false
            wakeupScheduled = false
            onAvailable = nil
        }
    }

    /// nil means conversion failed. Clear any earlier picture, even if the
    /// failure is coalesced with another packet before the UI reads it.
    func send(_ packet: Analyzer.Packet, aspect: CGFloat, preview: CGImage?) {
        enqueue(packet, aspect: aspect, update: .replace(preview.map {
            LivePreview(image: $0, frame: packet.frame, aspect: aspect)
        }))
    }

    /// A deliberately skipped preview can keep the last complete pair.
    func send(_ packet: Analyzer.Packet, aspect: CGFloat) {
        enqueue(packet, aspect: aspect, update: .hold)
    }

    /// Non-timing preview delivery off the PTS-to-UI critical path.
    /// Always pairs `preview` with the exact `AnalysisFrame` from the same capture callback.
    /// Does not increment mailbox offered/received counters or register a second UI receipt.
    func sendPreview(_ preview: CGImage?, for frame: AnalysisFrame, aspect: CGFloat) {
        let notify: (@Sendable () -> Void)? = lock.withLock {
            guard !closed, frame.time.isFinite, frame.time >= lastImageTime else { return nil }
            if let layout {
                guard layout.aspect == aspect, layout.epoch == frame.sourceEpoch,
                      frame.time >= layout.start else { return nil }
            }
            // A failed conversion is a barrier. Even a late completion for a
            // previously valid frame must not revive the old picture.
            if preview == nil { failedAt = max(failedAt, frame.time) }
            let image = frame.time < failedAt ? nil : preview
            if image != nil { lastImageTime = frame.time }
            let update: PreviewUpdate = .replace(image.map {
                LivePreview(image: $0, frame: frame, aspect: aspect)
            })
            if var entry = latest, entry.aspect == aspect {
                entry.preview = update
                latest = entry
                pendingPreview = nil
            } else {
                pendingPreview = PendingPreview(update: update, aspect: aspect)
            }
            guard !wakeupScheduled, let handler = onAvailable else { return nil }
            wakeupScheduled = true
            return handler
        }
        notify?()
    }

    func takePreview(accepting: (Double) -> Bool = { _ in true }) -> PreviewUpdate? {
        let pending = lock.withLock {
            if latest == nil { wakeupScheduled = false }
            defer { pendingPreview = nil }
            return pendingPreview
        }
        guard let pending else { return nil }
        if case .replace(let preview?) = pending.update, !accepting(preview.frame.time) {
            return .replace(nil)
        }
        return pending.update
    }

    private func enqueue(_ packet: Analyzer.Packet, aspect: CGFloat, update: PreviewUpdate) {
        let notify: (@Sendable () -> Void)? = lock.withLock {
            guard !closed else { return nil }
            counts.offered += 1
            if latest != nil { counts.replaced += 1 }
            counts.pending = true
            let changed = packet.cut || (layout.map {
                $0.aspect != aspect || $0.epoch != packet.frame.sourceEpoch
            } ?? false)
            if changed || layout == nil {
                layout = (aspect, packet.frame.sourceEpoch, packet.frame.time)
                if changed {
                    pendingPreview = nil
                    refreshRequested = selected != nil
                }
            }
            let caption = packet.suggestion.map { (text: $0, time: packet.frame.time) }
                ?? (packet.clearCaption || changed ? nil : latest?.caption)
            var display = packet
            display.cut = changed || latest?.packet.cut == true
            if !changed, let prior = latest?.packet.tilts, !prior.isEmpty {
                display.tilts = Array((prior + packet.tilts).suffix(64))
            }
            display.clearCaption = caption == nil && (changed || packet.clearCaption || latest?.packet.clearCaption == true)
            display.captionError = packet.captionError ?? latest?.packet.captionError
            var change = update
            if case .replace(let image) = update {
                if image != nil { lastImageTime = packet.frame.time }
                else { failedAt = packet.frame.time }
                pendingPreview = nil
            } else if changed {
                change = .replace(nil)
                pendingPreview = nil
            } else if case .hold = update {
                if let latest {
                    change = latest.aspect == aspect ? latest.preview : .replace(nil)
                }
                if let pending = pendingPreview {
                    change = pending.aspect == aspect ? pending.update : .replace(nil)
                    pendingPreview = nil
                }
            }
            latest = Entry(packet: display, aspect: aspect, preview: change,
                           caption: caption, events: Array(((latest?.events ?? []) + packet.events).suffix(200)))
            guard !wakeupScheduled, let handler = onAvailable else { return nil }
            wakeupScheduled = true
            return handler
        }
        notify?()
    }

    func take(accepting: (Double) -> Bool = { _ in true },
              currentGeometry: ((Double) -> Bool)? = nil) -> Entry? {
        let entry = lock.withLock {
            if pendingPreview == nil { wakeupScheduled = false }
            defer { latest = nil; counts.pending = false }
            if latest != nil { counts.received += 1 }
            return latest
        }
        guard var entry else { return nil }
        guard accepting(entry.packet.frame.time) else {
            lock.withLock {
                counts.received -= 1
                counts.stale += 1
            }
            return nil
        }
        // Coalescing can retain observations from a pre-resize frame, even
        // if the newest analysis itself belongs to the visible window.
        if let caption = entry.caption, !accepting(caption.time) {
            entry.caption = nil
            entry.packet.clearCaption = true
        }
        if case .replace(let preview?) = entry.preview, !accepting(preview.frame.time) {
            entry.preview = .replace(nil)
        }
        let epoch = entry.packet.frame.sourceEpoch
        entry.packet.tilts.removeAll { tilt in
            !accepting(tilt.end) || !(currentGeometry?(tilt.start) ?? accepting(tilt.start)) ||
                tilt.epoch != epoch
        }
        entry.events.removeAll { event in
            // The onset of a long cycle can be older than the display timeout.
            // Its confirmation must be fresh and its entire span in this layout.
            !accepting(event.confirmation) || !(currentGeometry?(event.start) ?? accepting(event.start))
        }
        return entry
    }
}

struct CaptionTrack {
    private(set) var ordered: [TranscriptLine]
    private let byEnd: [TranscriptLine]

    init(_ lines: [TranscriptLine]) {
        ordered = lines.sorted { $0.start < $1.start }
        byEnd = lines.sorted { $0.end == $1.end ? $0.start < $1.start : $0.end < $1.end }
    }

    func active(at t: Double) -> TranscriptLine? {
        let last = ordered.firstPast { $0.start <= t }
        if last == 0 { return nil }
        // A later overlapping subtitle should win over an older, longer utterance.
        return ordered[..<last].last { $0.end > t } ?? ordered[..<last].last { $0.end + 0.4 > t }
    }

    func completed(at t: Double) -> Int { byEnd.firstPast { $0.end <= t } }

    func recent(completed count: Int, limit: Int = 80) -> [TranscriptLine] {
        Array(byEnd.prefix(max(0, count)).suffix(max(0, limit)))
    }
}

private extension Array {
    func firstPast(_ test: (Element) -> Bool) -> Int {
        var l = 0, r = count
        while l < r {
            let m = l + (r - l) / 2
            if test(self[m]) { l = m + 1 } else { r = m }
        }
        return l
    }
}

/// At most one exact AVPlayer seek in progress and one replaceable destination.
/// A source change resets both, and the caller ignores callbacks for old items.
struct SeekQueue {
    private(set) var active: Double?
    private var next: Double?

    mutating func request(_ seconds: Double) -> Double? {
        if let active {
            next = seconds == active ? nil : seconds
            return nil
        }
        active = seconds
        return seconds
    }

    mutating func finish() -> Double? {
        active = next
        next = nil
        return active
    }
}
