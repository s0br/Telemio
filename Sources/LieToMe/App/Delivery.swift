import CoreGraphics
import Foundation

/// The video thread never waits for the window. The UI consumes at most
/// one immutable snapshot per refresh, regardless of how long a menu is open.
final class LiveMailbox: @unchecked Sendable {
    struct Entry {
        var packet: Analyzer.Packet
        var aspect: CGFloat
        var preview: CGImage?
        var caption: (text: String, time: Double)?
        var events: [MotionEvent]
    }

    private let lock = NSLock()
    private var latest: Entry?

    func send(_ packet: Analyzer.Packet, aspect: CGFloat, preview: CGImage?) {
        lock.withLock {
            let caption = packet.suggestion.map { (text: $0, time: packet.frame.time) } ?? latest?.caption
            var display = packet
            display.captionError = packet.captionError ?? latest?.packet.captionError
            latest = Entry(packet: display, aspect: aspect, preview: preview ?? latest?.preview,
                           caption: caption, events: Array(((latest?.events ?? []) + packet.events).suffix(200)))
        }
    }

    func take() -> Entry? {
        lock.withLock {
            defer { latest = nil }
            return latest
        }
    }
}

struct CaptionTrack {
    private(set) var ordered: [TranscriptLine]
    private let ends: [Double]

    init(_ lines: [TranscriptLine]) {
        ordered = lines.sorted { $0.start < $1.start }
        ends = lines.map(\.end).sorted()
    }

    func active(at t: Double) -> TranscriptLine? {
        let last = ordered.firstPast { $0.start <= t }
        if last == 0 { return nil }
        // A later overlapping subtitle should win over an older, longer utterance.
        return ordered[..<last].last { $0.end > t } ?? ordered[..<last].last { $0.end + 0.4 > t }
    }

    func completed(at t: Double) -> Int { ends.firstPast { $0 <= t } }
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
