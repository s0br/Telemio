import AVFoundation
import Foundation

/// Half-open intervals on the media clock. A wrap seeks to the original in-mark,
/// never to an offset derived from the time of a (possibly late) observer tick.
struct IntervalPlayback: Equatable {
    private(set) var start: Double?
    private(set) var end: Double?
    private(set) var isActive = false
    private(set) var repeating = false
    private(set) var pendingResume = false
    private(set) var iterations = 0
    private(set) var peakStartError = 0.0

    static let minimum = 1.0 / 60.0
    static let seekTolerance = 0.002

    var hasMarks: Bool { start != nil || end != nil }
    var hasRange: Bool {
        guard let start, let end else { return false }
        return end - start >= Self.minimum - 1e-10
    }

    var rangeDescription: String {
        let a = start.map(HUDTime.precise) ?? "…"
        let b = end.map(HUDTime.precise) ?? "…"
        return "\(a) – \(b)"
    }

    /// An out-mark before the in-mark invalidates the latter. Showing a single
    /// mark makes it explicit which end needs correcting.
    mutating func mark(_ seconds: Double, isStart: Bool, duration: Double) {
        guard duration.isFinite, duration > 0, seconds.isFinite,
              seconds >= 0, seconds <= duration else { return }
        suspend()
        if isStart {
            start = seconds
            if !hasRange { end = nil }
        } else {
            end = seconds
            if !hasRange { start = nil }
        }
    }

    @discardableResult
    mutating func activate(from a: Double, to b: Double, duration: Double, repeating: Bool) -> Bool {
        guard a.isFinite, b.isFinite, duration.isFinite, duration > 0,
              a >= 0, b <= duration, a < b, b - a >= Self.minimum - 1e-10 else { return false }
        self = IntervalPlayback(start: a, end: b, isActive: true, repeating: repeating, pendingResume: true)
        return true
    }

    mutating func suspend() {
        isActive = false
        pendingResume = false
        repeating = false
        iterations = 0
        peakStartError = 0
    }

    mutating func cancelResume() { pendingResume = false }

    func contains(_ seconds: Double) -> Bool {
        guard let start, let end else { return false }
        return seconds >= start && seconds < end
    }

    mutating func resumed(at actual: Double) -> Bool {
        guard pendingResume, let start else { return false }
        pendingResume = false
        guard actual.isFinite, abs(actual - start) <= Self.seekTolerance else {
            suspend()
            return false
        }
        peakStartError = max(peakStartError, abs(actual - start))
        return true
    }

    /// Protect against a repeated end notification and a periodic observer
    /// being delivered in the same turn of the run loop.
    mutating func nextStart() -> Double? {
        guard isActive, repeating, !pendingResume, let start else { return nil }
        pendingResume = true
        iterations += 1
        return start
    }
}

extension Session {
    func clearLoop() {
        if loop.pendingResume { pause() }
        if loop.hasMarks { loop = IntervalPlayback() }
        player.currentItem?.forwardPlaybackEndTime = .invalid
    }

    func suspendLoop() {
        guard loop.isActive else { return }
        if loop.pendingResume { pause() }
        loop.suspend()
        player.currentItem?.forwardPlaybackEndTime = .invalid
    }

    func suspendLoopIfOutside(_ seconds: Double) {
        guard loop.isActive else { return }
        if !loop.contains(seconds) {
            suspendLoop()
        } else if loop.pendingResume, seconds != loop.start {
            // The user selected a different destination while wrapping.
            pause()
        }
    }

    func cancelLoopResume() {
        if loop.pendingResume { loop.cancelResume() }
    }

    func markInterval(start: Bool) {
        guard mode == .recording, !seekPending else { return }
        suspendLoop()
        loop.mark(time, isStart: start, duration: duration)
    }

    func playInterval(start: Double, end: Double, repeating: Bool = true) {
        guard mode == .recording, let item = player.currentItem else { return }
        var selection = IntervalPlayback()
        guard selection.activate(from: start, to: end, duration: duration, repeating: repeating) else {
            message = "Choose two distinct points inside the recording."
            return
        }
        pause()
        loop = selection
        // Stop the media clock at the out-mark, including its audio. Relying
        // on the periodic UI observer alone would leak audio past the mark.
        item.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 60_000)
        seek(start)
    }

    func playMarkedInterval(repeating: Bool) {
        guard let a = loop.start, let b = loop.end else { return }
        playInterval(start: a, end: b, repeating: repeating)
    }

    func loopReaction(_ event: ReactionEvent) {
        playReactionInterval(event, repeating: true)
    }

    func replayReaction(_ event: ReactionEvent) {
        playReactionInterval(event, repeating: false)
    }

    private func playReactionInterval(_ event: ReactionEvent, repeating: Bool) {
        guard mode == .recording, event.valid, event.start < duration else { return }
        playInterval(start: max(0, event.start - 1), end: min(duration, event.end + 1), repeating: repeating)
    }

    /// Called only after the last coalesced seek, once the inspector and
    /// captions have caught up to the clock of the installed item.
    func resumeLoopIfNeeded() {
        guard loop.pendingResume, mode == .recording, !seekPending, let item = player.currentItem else { return }
        guard loop.resumed(at: item.currentTime().seconds) else {
            pause()
            item.forwardPlaybackEndTime = .invalid
            message = "The player could not reach the loop start. Playback paused."
            return
        }
        if playing {
            player.playImmediately(atRate: speed)
        } else {
            togglePlayback()
        }
    }

    /// Return true when the interval owns the tick. A late item-end callback
    /// after a wrap must not advance the session to the end of the full movie.
    func repeatIfNeeded(at seconds: Double, itemEnded: Bool = false) -> Bool {
        guard mode == .recording else { return false }
        guard loop.isActive, let end = loop.end else {
            // The out-mark may be reported again after a one-shot seek has
            // completed. Never bounce that notification to the end of the file.
            if itemEnded, let oldEnd = loop.end, oldEnd < duration - IntervalPlayback.seekTolerance,
               abs(seconds - oldEnd) <= IntervalPlayback.seekTolerance { return true }
            return false
        }
        guard playing, !seekPending, !loop.pendingResume, seconds.isFinite else { return itemEnded }
        let epsilon = itemEnded ? IntervalPlayback.seekTolerance : 0.5 / 60_000
        guard seconds >= end - epsilon else { return itemEnded }
        if let start = loop.nextStart() {
            // Retain the user's play intent and rate. A user pause during
            // this seek cancels the pending restart.
            player.pause()
            seek(start)
        } else {
            pause()
            suspendLoop()
            seek(end)
        }
        return true
    }
}
