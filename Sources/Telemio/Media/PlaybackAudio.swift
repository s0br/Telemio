import AVFoundation

/// AVPlayer can select a language automatically or mix enabled tracks. For
/// multi-track files present it with exactly one audio stream and the original
/// video time range. Track selection never rewrites or re-encodes the file.
struct PlaybackAudio {
    private struct Stream {
        let track: AVAssetTrack
        let range: CMTimeRange
    }
    private let asset: AVURLAsset
    private let video: Stream?
    private let transform: CGAffineTransform
    private let audio: [Stream?]
    private let duration: CMTime
    var count: Int { audio.count }

    init(asset: AVURLAsset, video: AVAssetTrack, transform: CGAffineTransform) async throws {
        self.asset = asset
        self.transform = transform
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        duration = try await asset.load(.duration)
        if tracks.count < 2 {
            self.video = nil
            audio = Array(repeating: nil, count: tracks.count)
            return
        }
        self.video = Stream(track: video, range: try await video.load(.timeRange))
        var streams: [Stream?] = []
        for track in tracks {
            try Task.checkCancellation()
            let range = try? await track.load(.timeRange)
            streams.append(range.map { Stream(track: track, range: $0) })
        }
        audio = streams
    }

    func makeAsset(index: Int) throws -> AVAsset {
        guard audio.indices.contains(index) || (index == 0 && count == 0) else {
            throw AudioReader.Failure.missingTrack
        }
        guard let video else { return asset }
        guard let sound = audio[index] else { throw AudioReader.Failure.unsupported }
        let composition = AVMutableComposition()
        for stream in [video, sound] {
            let track = stream.track
            guard let output = composition.addMutableTrack(withMediaType: track.mediaType,
                                                           preferredTrackID: track.trackID) else {
                throw AudioReader.Failure.unsupported
            }
            let range = CMTimeRangeGetIntersection(stream.range, otherRange: CMTimeRange(start: .zero, duration: duration))
            guard range.isValid, !range.isEmpty else { throw AudioReader.Failure.unsupported }
            try output.insertTimeRange(range, of: track, at: range.start)
            if track.mediaType == .video { output.preferredTransform = transform }
        }
        // An unselected alternate may be longer than both chosen streams.
        let end = composition.duration
        if end < duration { composition.insertEmptyTimeRange(CMTimeRange(start: end, end: duration)) }
        return composition
    }
}
