import SwiftUI
import AVFoundation

/// Finder can deliver the first request before AppKit finishes launching.
/// Preserve each batch so a sidecar never attaches to an unrelated movie.
struct FinderOpenQueue {
    private var batches: [[URL]] = []

    mutating func receive(_ urls: [URL], ready: Bool) -> [[URL]] {
        guard !urls.isEmpty else { return [] }
        if ready { return [urls] }
        batches.append(urls)
        return []
    }

    mutating func drain() -> [[URL]] {
        defer { batches.removeAll() }
        return batches
    }
}

enum SourceIntake {
    static let movies: Set<String> = ["mov", "m4v", "mp4", "webm"]
    static let captions: Set<String> = ["vtt", "srt", "json"]

    static func readable(_ url: URL) -> Bool {
        guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              !url.hasDirectoryPath, !url.path.utf8.contains(0),
              let stamp = try? SourceIdentity.Stamp(url), stamp.bytes > 0 else { return false }
        return FileManager.default.isReadableFile(atPath: url.path)
    }

    private enum Probe: Error { case decoded }

    /// Verify a playable track and a decoded frame before replacing a working
    /// recording. An edit list can delay the first video PTS beyond zero.
    static func preflight(_ url: URL) async throws -> SourceIdentity.Stamp {
        let stamp = try SourceIdentity.Stamp(url)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, try await asset.load(.isPlayable),
              let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let transform = try await video.load(.preferredTransform)
        let size = try await video.load(.naturalSize).applying(transform)
        guard size.width.isFinite, size.height.isFinite, size.width != 0, size.height != 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        do {
            try await VideoReader.read(url) { _, _, time, _ in
                if time.isFinite && time >= 0 { throw Probe.decoded }
            }
            throw CocoaError(.fileReadCorruptFile)
        } catch Probe.decoded { return stamp }
    }
}

extension View {
    func deskControl(_ id: String, _ name: String) -> some View {
        accessibilityLabel(Text(verbatim: name)).accessibilityIdentifier(id)
    }
}

extension Session {
    /// Both Finder and the desk accept the same unambiguous local inputs.
    @discardableResult
    func acceptDrop(_ files: [URL]) -> Bool {
        guard mode != .live, !converting, sheet == nil, (1...2).contains(files.count),
              files.allSatisfy(SourceIntake.readable) else { return false }
        let captions = files.filter { SourceIntake.captions.contains($0.pathExtension.lowercased()) }
        let movies = files.filter { SourceIntake.movies.contains($0.pathExtension.lowercased()) }
        guard captions.count <= 1, movies.count <= 1, captions.count + movies.count == files.count else { return false }
        if let movie = movies.first {
            openSource(movie, captions: captions.first)
        } else if let caption = captions.first, mode == .recording {
            self.captions(caption)
        } else { return false }
        return true
    }
}

extension Session {
    /// The visible movie / sparse live preview can trail analysis. Only put a
    /// reviewed label on the stage once both clocks have reached its evidence.
    var reviewedHUDCue: HUDReviewTag? {
        guard !seekPending, !liveEnded, let selected, let frame = stageFrame,
              let currentFrame, frame.sourceEpoch == currentFrame.sourceEpoch,
              (0..<0.35).contains(time - frame.time),
              reviewedReactions.contains(where: {
                  $0.track == selected && $0.decision == .accepted && (0..<8).contains(time - $0.end)
              }) else { return nil }
        return HUDReviewTag(events: reactions(for: selected), lines: lines,
                            track: selected, frame: frame, time: time, live: mode == .live)
    }
}
