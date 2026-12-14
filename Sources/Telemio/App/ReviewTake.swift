#if DEBUG
import SwiftUI
import ImageIO

/// A private QA render of the native Desk. Only generated dialogue can
/// exercise automatic review decisions. Source clips remain unedited.
@MainActor
enum ReviewTake {
    private enum Failure: Error { case inputs, media, output, evidence, enough }
    private struct Take: Encodable {
        let kind: String
        let renderer = "Telemio.Desk"
        let fps = 10
        let sourcePTS: [Double]
        let audioWindows: Int
        let selectedFrames: Int
        let accepted: [String]
        let boxesOnly: Bool
    }

    /// Keep compressed frames only. Never accumulate raw 4K pixels in memory.
    private static func inputs(_ movie: URL, count: Int) async throws -> [(Double, Data)] {
        var samples = [(Double, Data)]()
        var previous: (Double, Data)?
        var bytes = 0
        do {
            try await VideoReader.read(movie) { buffer, orientation, pts, _ in
                guard pts.isFinite, pts >= 0 else { return }
                while Double(samples.count) / 10 + 0.000001 < pts {
                    guard let previous else { throw Failure.media }
                    samples.append(previous)
                    if samples.count == count { throw Failure.enough }
                }
                guard pts + 0.000001 >= Double(samples.count) / 10 || previous == nil ||
                      pts >= Double(samples.count) / 10 - 0.1 else { return }
                let data: Data = try autoreleasepool {
                    let image = try FrameExport.render(buffer, orientation: orientation)
                    let rep = NSBitmapImageRep(cgImage: image)
                    guard let result = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.94])
                    else { throw Failure.media }
                    return result
                }
                bytes += data.count
                guard bytes <= 384 * 1024 * 1024 else { throw Failure.media }
                previous = (pts, data)
                if abs(pts - Double(samples.count)/10) < 0.000001 {
                    samples.append((pts, data))
                    if samples.count == count { throw Failure.enough }
                }
            }
        } catch Failure.enough {}
        guard samples.count == count else { throw Failure.media }
        return samples
    }

    /// Offline render only. Use the native hit target and one-shot transport,
    /// then step the same Desk on source PTS so encoding speed cannot drop cues.
    struct Shot: Decodable {
        var title: String
        var pickTime: Double
        var pin: Int?
        var pinAt: CGPoint?
        var kind: String
        var near: Double
        var note: String?
        var returnToPin: Bool?
        var coachTurn: Bool?
    }

    static func moments(_ args: [String]) async throws {
        guard args.count == 4 else { throw Failure.inputs }
        let url = URL(fileURLWithPath: args[1])
        let shot = try JSONDecoder().decode(Shot.self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
        let output = URL(fileURLWithPath: args[3], isDirectory: true)
        guard !FileManager.default.fileExists(atPath: output.path), SourceIntake.readable(url) else { throw Failure.inputs }
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.goalsEnabled = false
        s.options.timeline = shot.kind == "coaching" ? .coach : .observations
        s.player.isMuted = true
        let captions = url.deletingPathExtension().appendingPathExtension("srt")
        let turns = FileManager.default.fileExists(atPath: captions.path) ? try TranscriptParser.parse(captions) : []
        s.load(Recording(title: shot.title, url: url, transcript: turns))
        let deadline = Date().addingTimeInterval(180)
        func wait(_ ready: () -> Bool) async throws {
            while !ready() {
                guard Date() < deadline, s.mode == .recording else { throw Failure.media }
                try await Task.sleep(for: .milliseconds(12))
            }
        }
        try await wait { s.recordingMetrics.finished && s.duration > 0 && !s.analyzing }
        await s.settleTake()
        guard s.duration <= 32, !s.voice.points.isEmpty else { throw Failure.inputs }
        if let note = shot.note {
            // A manually inspected note is explicitly marked as such, never
            // inserted as a detected movement, accepted reaction or caption.
            s.marks.append(MomentMark(time: shot.near, label: note))
        }
        guard let cue = s.timelineMoments.first(where: { $0.kind.rawValue == shot.kind && abs($0.start-shot.near) < 0.075 }),
              let range = cue.replayRange(in:s.duration), range.upperBound - range.lowerBound <= 16,
              shot.pickTime >= 0, shot.pickTime < s.duration else { throw Failure.evidence }
        let file = FileManager.default
        try file.createDirectory(at: output, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
        var index = 0, pts = [Double](), losses = [Double]()
        let fps = 25
        func render(hold: Int = 1) throws {
            try autoreleasepool {
                let view = Desk(s:s,preview:true).frame(width:1536,height:938)
                let renderer = ImageRenderer(content:view)
                renderer.scale = 1
                guard let image = renderer.cgImage, let data = NSBitmapImageRep(cgImage:image)
                    .representation(using:.jpeg,properties:[.compressionFactor:0.96]) else { throw Failure.output }
                let name = { (i:Int) in output.appendingPathComponent(String(format:"%05d.jpg",i)) }
                try data.write(to:name(index),options:.withoutOverwriting)
                if hold > 1 { for i in 1..<hold { try file.linkItem(at:name(index),to:name(index+i)) } }
                index += hold
            }
        }
        func go(_ t: Double) async throws {
            s.pause()
            s.clearLoop()
            s.finishRange()
            s.seek(t)
            try await wait { !s.seekPending && abs(s.time-t) < 0.003 }
        }
        func picture(at instant: Double) async throws -> CGImage {
            var image: CGImage?
            try await VideoReader.read(url,range:max(0,instant-0.002)..<(instant+0.002)) { buffer, orientation, t, _ in
                if FrameExport.matches(t,instant) { image = try FrameExport.render(buffer,orientation:orientation) }
            }
            guard let image else { throw Failure.media }
            return image
        }
        try await go(shot.pickTime)
        await s.settleTake()
        let turn = shot.coachTurn == true ? s.guidance.current?.line : nil
        if shot.coachTurn == true {
            guard let turn, cue.duplicatesPrompt(turn), s.canReplayTurn(turn) else { throw Failure.evidence }
        }
        let span = turn.map { max(0, $0.start - 2)..<min(s.duration, $0.end + 2.5) } ?? range
        print("Replay", cue.title, cue.start, cue.end, span)
        guard let f = s.currentFrame else { throw Failure.media }
        let still = try await picture(at:f.time)
        // IDs are unique to a scan. A scripted click must hit exactly one
        // current face at the requested point, even if Vision changes order.
        let selected: Int?
        if let point = shot.pinAt {
            let hits = f.faces.filter { $0.box.contains(point) }
            guard hits.count == 1, shot.pin == nil else { throw Failure.evidence }
            selected = hits[0].id
        } else { selected = shot.pin }
        if let target = selected {
            guard let face = f.faces.first(where: { $0.id == target }) else { throw Failure.evidence }
            let viewport = CGRect(x:0,y:0,width:still.width,height:still.height)
            let hit = HUDViewport.track(at: CGPoint(x:face.box.midX*viewport.width,y:face.box.midY*viewport.height),
                                        in:viewport,faces:f.faces)
            guard hit == target else { throw Failure.evidence }
            s.exportImage = still
            try render(hold:15)
            s.previewClick = CGPoint(x:face.box.midX,y:face.box.midY)
            try render(hold:10)
            s.previewClick = nil
            s.exportImage = nil
            s.inspectTrack(hit)
            try await wait { !s.focus.pending }
            guard s.pinnedFace?.id == target, let read = s.focus.reading, read.current.time == f.time else { throw Failure.evidence }
            print("Native crop",read.current.crop.width, read.current.crop.height, read.samples.count)
        }
        s.exportImage = still
        try render(hold:37)
        s.previewPress = turn == nil ? cue.id : "coach.prompt.replay"
        try render(hold:13)
        s.previewPress = nil
        s.exportImage = nil
        let lead = index
        let frameCount = s.recordingMetrics.video.frames
        if let turn { s.replayTurn(turn) } else { s.replay(cue) }
        try await wait { !s.seekPending && !s.loop.pendingResume }
        guard s.playing, s.loop.isActive, !s.loop.repeating, s.loop.start == span.lowerBound, s.loop.end == span.upperBound,
              s.player.currentItem?.forwardPlaybackEndTime.isValid == true else { throw Failure.evidence }
        let seekError = s.loop.peakStartError
        s.player.pause()
        let count = Int(((span.upperBound-span.lowerBound)*Double(fps)).rounded())
        var frames:[(Double,Data)] = []
        var bytes = 0
        try await VideoReader.read(url,range:max(0,span.lowerBound-0.2)..<(span.upperBound+0.06)) { buffer, orientation, t, _ in
            try autoreleasepool {
                let image = try FrameExport.render(buffer,orientation:orientation)
                guard let data = NSBitmapImageRep(cgImage:image).representation(using:.jpeg,properties:[.compressionFactor:0.97])
                else { throw Failure.media }
                bytes += data.count
                guard bytes < 225 * 1024 * 1024 else { throw Failure.media }
                frames.append((t,data))
            }
        }
        var cursor = 0
        for n in 0..<count {
            let t = span.lowerBound + Double(n)/Double(fps)
            while cursor+1 < frames.count && frames[cursor+1].0 <= t+0.000001 { cursor += 1 }
            guard cursor < frames.count, t-frames[cursor].0 <= 0.051, frames[cursor].0 <= t+0.000001,
                  let src = CGImageSourceCreateWithData(frames[cursor].1 as CFData,nil),
                  let img = CGImageSourceCreateImageAtIndex(src,0,nil) else { throw Failure.media }
            // Subtracting the lead-in can leave a decimal caption timestamp
            // just below a frame boundary. Drive the UI with the decoded PTS.
            s.renderInstant(frames[cursor].0,image:img)
            await s.guidance.wait()
            s.focus.renderView(img,frame:s.currentFrame)
            guard s.currentFrame?.time == frames[cursor].0, s.selected == selected else {
                print("Frame mismatch", n, frames[cursor].0, s.currentFrame?.time ?? -1)
                throw Failure.evidence
            }
            if selected != nil && s.pinnedFace == nil { losses.append(t) }
            pts.append(frames[cursor].0)
            try render()
        }
        s.pause()
        if shot.returnToPin == true {
            guard !losses.isEmpty, s.pinnedFace == nil, let held = s.focus.lastView,
                  held.time < s.time, s.focus.pin?.zoomOnly(in:s.currentFrame) == nil else { throw Failure.evidence }
            print("Held source view",held.time,"at",s.time)
            try render(hold:25)
            try await go(shot.pickTime)
            try await wait { !s.focus.pending }
            guard s.pinnedFace?.id == selected, s.focus.reading?.current.time == f.time else { throw Failure.evidence }
            s.exportImage = still
            try render(hold:40)
        }
        guard s.recordingMetrics.video.frames == frameCount else { throw Failure.evidence }
        let proof: [String:Any] = ["frames":index,"start":span.lowerBound,"end":span.upperBound,"fps":fps,
            "fromPrompt":turn != nil,"cueStart":cue.start,"cueEnd":cue.end,"kind":cue.kind.rawValue,"lead":lead,"sourcePTS":pts,
            "pinUnavailable":losses,"pin":selected ?? 0,"seekError":seekError,"indexed":frameCount,
            "audioWindows":s.voice.points.count,"landmarkSamples":s.recordingMetrics.video.landmarkSamples]
        try JSONSerialization.data(withJSONObject:proof,options:.sortedKeys)
            .write(to:output.appendingPathComponent("take.json"),options:.withoutOverwriting)
    }

    static func run(_ args: [String]) async throws {
        guard args.count == 6, ["source","dialogue"].contains(args[4]),
              let seconds = Int(args[5]), (2...30).contains(seconds) else { throw Failure.inputs }
        let movie = URL(fileURLWithPath: args[1]), captions = URL(fileURLWithPath: args[2])
        let output = URL(fileURLWithPath: args[3], isDirectory: true)
        let dialogue = args[4] == "dialogue"
        guard !FileManager.default.fileExists(atPath: output.path), SourceIntake.readable(movie),
              SourceIntake.readable(captions) else { throw Failure.inputs }
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.goalsEnabled = dialogue
        let frames = try await inputs(movie, count: seconds * 10)
        try await s.prepareExport(movie, at: frames.last!.0, captions: captions, retainShortTrace: true)
        guard !s.voice.points.isEmpty else { throw Failure.media }
        if dialogue {
            guard Set(s.lines.map(\.speaker)) == Set(["Ada", "Bob"]) else { throw Failure.inputs }
            s.assign("Ada", to: .selfSpeaker)
            s.assign("Bob", to: .buyer)
        }
        s.showEvents = dialogue
        s.showSignals = true
        s.showDetails = false
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        var selectedFrames = 0
        for (i, pair) in frames.enumerated() {
            try Task.checkCancellation()
            s.seek(pair.0)
            await s.settleTake()
            if dialogue {
                for event in s.reactionEvents where event.evidence == .expressed &&
                    event.decision == .suggested && pair.0 - event.end >= 0.45 {
                    s.reviewReaction(event, decision: .accepted)
                }
            } else if i >= 30 {
                if s.selected == nil {
                    s.inspectTrack(s.currentFrame?.faces.max { $0.box.width < $1.box.width }?.id)
                }
                if let id = s.selected, s.currentFrame?.faces.contains(where: { $0.id == id }) == true {
                    selectedFrames += 1
                }
            }
            try autoreleasepool {
                guard let imageSource = CGImageSourceCreateWithData(pair.1 as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else { throw Failure.media }
                s.exportImage = image
                let view = Desk(s: s, preview: true).frame(width: 1536, height: 1030)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 1
                guard let result = renderer.cgImage,
                      let data = NSBitmapImageRep(cgImage: result).representation(using: .jpeg,
                                                    properties: [.compressionFactor: 0.94]) else { throw Failure.output }
                try data.write(to: output.appendingPathComponent(String(format: "%05d.jpg", i)), options: .withoutOverwriting)
            }
        }
        let accepted = s.reactionEvents.filter { $0.decision == .accepted }.map { $0.label.rawValue }
        guard dialogue ? !accepted.isEmpty : selectedFrames > 0 else { throw Failure.evidence }
        let take = Take(kind: args[4], sourcePTS: frames.map { $0.0 }, audioWindows: s.voice.points.count,
                        selectedFrames: selectedFrames, accepted: accepted, boxesOnly: s.boxesOnly)
        try JSONEncoder().encode(take).write(to: output.appendingPathComponent("take.json"), options: .withoutOverwriting)
    }
}
#endif
