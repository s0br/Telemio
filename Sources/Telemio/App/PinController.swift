import Foundation
import SwiftUI

/// One in-flight native crop request. Seeking, changing pins and source
/// teardown invalidate both the running task and any pending delivery.
@MainActor
final class PinController: ObservableObject {
    private(set) var pin: TrackPin?
    @Published private(set) var reading: PinnedAnalysis.Reading?
    @Published private(set) var lastVisible: Double?
    struct ViewFrame: Sendable {
        let time: Double
        let crop: CGImage
    }
    @Published private(set) var lastView: ViewFrame?
    private var wasZoomOnly = false
    private var operation: Task<Void, Never>?
    private var revision = UUID()
    private var requested: Double?
    private var wasPlaying = false
    private var bodyRequested = false
    private var source: URL?
    private(set) var pending = false

    func reset(_ next: TrackPin? = nil) {
        cancel()
        pin = next
        reading = nil
        lastVisible = nil
        lastView = nil
        source = nil
    }

    func cancel() {
        revision = UUID()
        operation?.cancel()
        operation = nil
        requested = nil
        pending = false
    }

    func observe(session s: Session) {
        guard let pin, s.selected == pin.id else { return }
        if s.seekPending { cancel(); return }
        // A seek into the past must not show a crop from the future.
        if let lastVisible, lastVisible > s.time + 0.000001 { self.lastVisible = nil }
        if let reading, reading.current.time > s.time + 0.000001 { self.reading = nil }
        if let lastView, lastView.time > s.time + 0.000001 { self.lastView = nil }
        guard let frame = s.currentFrame, (0..<0.35).contains(s.time - frame.time) else {
            if pending { cancel() }
            return
        }
        let face = pin.face(in:frame)
        let zoom = pin.zoomOnly(in:frame)
        guard face != nil || zoom != nil else {
            // Let a first still finish if the next frame is already occluded.
            // It can be shown only with its source timestamp, never as current.
            if pending, lastView != nil || (requested ?? .infinity) > s.time { cancel() }
            return
        }
        if let face, (face.quality >= 0.5 || s.boxesOnly), lastVisible != frame.time { lastVisible = frame.time }
        guard s.mode == .recording, s.exportImage == nil else { return }
        let playing = s.playing, body = s.postureEnabled
        if let requested, playing == wasPlaying, bodyRequested == body, wasZoomOnly == (zoom != nil) {
            if requested == frame.time { return }
            if playing && frame.time >= requested && (pending || frame.time-requested < 0.28) { return }
        }
        cancel()
        guard let url = s.focusedRecordingURL else { reading = nil; lastView = nil; return }
        if url != source { reading = nil; lastView = nil; source = url }
        let frames = pin.neighbors(s.trace, now: frame.time)
        guard !frames.isEmpty || zoom != nil else { return }
        wasZoomOnly = zoom != nil
        requested = frame.time
        wasPlaying = playing
        bodyRequested = body
        pending = true
        let token = revision
        let device = s.activeDevice, software = s.boxesOnly || !FaceDetector.supportsSurfaces
        operation = Task(priority: .userInitiated) { [weak self, weak s] in
            defer {
                if let self, self.revision == token { self.pending = false; self.operation = nil }
            }
            do {
                if !playing { try await Task.sleep(for: .milliseconds(35)) }
                if let zoom {
                    let snapshot = try await Self.sourceCrop(url,at:frame.time,box:zoom.box)
                    guard !Task.isCancelled, let s, s.focusedRecordingURL == url,
                          self?.revision == token, frame.time <= s.time else { return }
                    self?.lastView = snapshot
                    return
                }
                let value = try await PinnedAnalysis.run(url: url, pin: pin, frames: frames, posture: body, device: device, software: software) { [weak self] value in
                    await self?.apply(value, ticket: token)
                }
                guard !Task.isCancelled, let s, s.focusedRecordingURL == url else { return }
                self?.apply(value, ticket: token)
            } catch {
                // No interpolation or fallback to the nearest face.
            }
        }
    }

    private func apply(_ result: PinnedAnalysis.Reading, ticket: UUID) {
        guard ticket == revision, result.current.time == requested else { return }
        reading = result
        lastView = ViewFrame(time:result.current.time,crop:result.current.crop)
    }

    #if DEBUG
    /// The offline QA player has no AVPlayer surface. Save only a crop of
    /// the exact source image the Desk is about to present. No measurements.
    func renderView(_ image:CGImage, frame:AnalysisFrame?) {
        guard let pin, let frame,
              let box = pin.face(in:frame)?.box ?? pin.zoomOnly(in:frame)?.box,
              let region = FocusedAnalysis.Region(target:box,width:image.width,height:image.height,padding:0.25),
              let crop = image.cropping(to:region.pixels) else { return }
        lastView = ViewFrame(time:frame.time,crop:crop)
    }
    #endif

    nonisolated static func sourceCrop(_ url:URL, at time:Double, box:CGRect) async throws -> ViewFrame {
        let stamp = try SourceIdentity.Stamp(url)
        var result: ViewFrame?
        try await VideoReader.read(url,range:max(0,time-0.002)..<(time+0.002)) { buffer, orientation, pts, _ in
            guard FrameExport.matches(time,pts) else { return }
            let image = try FrameExport.render(buffer,orientation:orientation)
            guard let region = FocusedAnalysis.Region(target:box,width:image.width,height:image.height,padding:0.25),
                  let crop = image.cropping(to:region.pixels) else { return }
            result = .init(time:pts,crop:crop)
        }
        guard let result, try SourceIdentity.Stamp(url) == stamp else { throw FocusedAnalysis.Failure.missing }
        return result
    }
}

/// Temporary, explicitly clicked still ahead of the background index. It can
/// acquire a track only from the identical source PTS and an unambiguous hit.
struct PausedPick: Sendable {
    let time: Double
    let point: CGPoint
    let box: CGRect
    let image: CGImage

    func assigned(in frame: AnalysisFrame) -> Int? {
        guard FrameExport.matches(time, frame.time) else { return nil }
        let hits = frame.faces.filter { $0.box.contains(point) || FocusedAnalysis.overlap($0.box,box) >= 0.25 }
        guard hits.count == 1, let hit = hits.first, hit.box.contains(point),
              FocusedAnalysis.overlap(hit.box,box) >= 0.55 else { return nil }
        return hit.id
    }

    static func read(_ url: URL, at time: Double, point: CGPoint) async throws -> PausedPick? {
        let stamp = try SourceIdentity.Stamp(url)
        var last: (CGImage,Double)?
        try await VideoReader.read(url,range:max(0,time-0.175)..<(time+0.002)) { buffer, orientation, pts, _ in
            guard pts <= time+0.000001 else { return }
            last = (try FrameExport.render(buffer,orientation:orientation),pts)
        }
        try Task.checkCancellation()
        guard let (image,pts) = last else { return nil }
        let faces = try FaceDetector().detect(image).filter { $0.box.contains(point) }
        guard faces.count == 1, let box = faces.first?.box,
              let region = FocusedAnalysis.Region(target:box,width:image.width,height:image.height,padding:0.5),
              let crop = image.cropping(to:region.pixels),
              try SourceIdentity.Stamp(url) == stamp else { return nil }
        return PausedPick(time:pts,point:point,box:box,image:crop)
    }
}

extension Session {
    func discardPick() {
        pickTask?.cancel()
        pickTask = nil
        if pendingPick != nil { pendingPick = nil }
    }

    func pickAheadOfIndex(_ point: CGPoint) {
        guard mode == .recording, !playing, !seekPending, let url = focusedRecordingURL,
              time.isFinite, time >= 0, CGRect(x:0,y:0,width:1,height:1).contains(point) else { return }
        discardPick()
        let t = time
        pickTask = Task(priority:.userInitiated) { [weak self] in
            let pick = try? await PausedPick.read(url,at:t,point:point)
            guard !Task.isCancelled, let self, self.time == t, !self.playing, !self.seekPending,
                  self.focusedRecordingURL == url, let pick else { return }
            self.selected = nil
            self.reviewPanel = true
            self.pendingPick = pick
            self.resolvePick()
        }
    }

    func resolvePick() {
        guard let pendingPick, let currentFrame, let id = pendingPick.assigned(in:currentFrame) else { return }
        inspectTrack(id)
    }
}
