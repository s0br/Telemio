import SwiftUI
import XCTest
@testable import Telemio

final class PlanC5Tests: XCTestCase {
    private func frame(_ count: Int = 1, at time: Double = 5, quality: Double = 1,
                       epoch: UInt64 = 7) -> AnalysisFrame {
        let columns = count == 1 ? 1 : count == 16 ? 4 : 3
        let rows = (count + columns - 1) / columns
        let width = 1 / CGFloat(columns), height = 1 / CGFloat(rows)
        var faces = [FaceSample]()
        for i in 0..<count {
            let box = CGRect(x: (CGFloat(i % columns) + 0.36) * width,
                             y: (CGFloat(i / columns) + 0.26) * height,
                             width: width * 0.28, height: height * 0.42)
            faces.append(FaceSample(id: i + 1, box: box, points: [.init(x: box.midX, y: box.midY)],
                                    quality: quality, brow: 12, eye: -4, mouth: 8))
        }
        return AnalysisFrame(time: time, faces: faces, sourceEpoch: epoch)
    }

    private func mark(_ time: Double, label: ReactionLabel = .curious, track: Int = 1) -> ReactionEvent {
        ReactionEvent(id: "\(time)-\(track)", start: time - 1, end: time, label: label, topic: "demo",
                      evidence: .reviewer, anchor: nil, decision: .accepted, track: track,
                      sampleTime: time, box: frame().faces[0].box)
    }

    func testReviewTagIsIndependentOfSignalAndCannotSurviveASeekOrEpochChange() throws {
        func cue(_ events: [ReactionEvent], _ t: Double, phase: Double? = nil, live: Bool = false) -> HUDReviewTag? {
            HUDReviewTag(events: events, lines: [], track: 1, frame: frame(at: phase ?? t, quality: 0.2), time: t, live: live)
        }
        let mark = self.mark(5)
        let tag = try XCTUnwrap(cue([mark], 5))
        XCTAssertEqual(tag.label, .curious)
        XCTAssertTrue(tag.spoken.contains("reviewer impression"))
        XCTAssertFalse(tag.spoken.contains(mark.topic))
        XCTAssertFalse(tag.applies(to: frame(epoch: 8), selected: 1))
        XCTAssertFalse(tag.applies(to: frame(), selected: nil))
        XCTAssertFalse(tag.applies(to: frame(0), selected: 1))
        XCTAssertFalse(tag.applies(to: frame(2), selected: 2))
        XCTAssertNil(cue([mark], 4.99))
        XCTAssertNil(cue([mark], 13))
        XCTAssertNil(cue([mark], 5.2, phase: 4.99, live: true))
        XCTAssertNil(cue([mark], 5.6, phase: 5.0))
        var snapped = mark
        snapped.sampleTime = 4.99
        XCTAssertNotNil(cue([snapped], 5, phase: 4.99))
        XCTAssertNil(cue([snapped], 5, phase: 4.99, live: true))
        XCTAssertFalse(tag.applies(to: frame(at: 4.99), selected: 1))
        var replacement = self.mark(6)
        replacement.resolved = true
        XCTAssertNil(cue([mark, replacement], 6))
        for decision in [ReactionDecision.suggested, .dismissed] {
            var unreviewed = mark
            unreviewed.decision = decision
            XCTAssertNil(cue([unreviewed], 5))
        }
        var invalid = mark
        invalid.sampleTime = nil
        XCTAssertNil(cue([invalid], 5))
        invalid = mark
        invalid.anchor = SalesAnchor(TranscriptLine(start: 4, end: 5, speaker: "Pat", text: "Interested."))
        XCTAssertNil(cue([invalid], 5))
    }

    func testFullReplayAndBoundedLiveHistoryAreSeparateFromCurrentLabels() throws {
        let first = mark(2, label: .frustrated)
        let second = mark(22)
        let future = mark(85, label: .happy)
        let events = [first, second, future, mark(23, track: 2)]
        let replay = ReactionLaneContent(events: events, track: 1, time: 25, span: 10, duration: 100)
        XCTAssertEqual(replay.entries, [first, second])
        XCTAssertEqual(replay.markers, [first, second, future])
        XCTAssertEqual(replay.fraction(replay.cursor), 0.25)
        XCTAssertEqual(replay.nearest(0.85), future)
        XCTAssertEqual(replay.transition(to: second, lines: []), "Frustrated → Curious")
        XCTAssertNil(replay.transition(to: future, lines: []))
        XCTAssertTrue(replay.spoken.contains("1 later"))
        let live = ReactionLaneContent(events: events, track: 1, time: 40, span: 120, live: true, duration: 100)
        XCTAssertEqual(live.history, [second])
        XCTAssertEqual(live.start, 10)
        XCTAssertEqual(live.through, 40)
        XCTAssertNil(live.transition(to: second, lines: []))
        let invalid = ReactionLaneContent(events: events, track: 1, time: .nan, span: .nan, duration: .infinity)
        XCTAssertTrue(invalid.markers.isEmpty)
        XCTAssertEqual(invalid.fraction(.nan), 0)
    }

    func testGestureUsesConfirmationAndRespectsTrackEpochAndValidity() {
        let motion = MotionEvent(track: 1, start: 1, end: 4, label: "Head nod", change: 18,
                                 category: .headNod, sourceEpoch: 7, confirmation: 5)
        let other = MotionEvent(track: 2, start: 2, end: 5, label: "Wrist", change: 12,
                                category: .wristMovement, sourceEpoch: 7)
        let events = [motion, other]
        XCTAssertNil(HUDGesture.recent(events, track: 1, frame: frame(at: 4), at: 4))
        XCTAssertEqual(HUDGesture.recent(events, track: 1, frame: frame(2), at: 5)?.title, "Head nod cue")
        XCTAssertEqual(HUDGesture.recent(events, track: 2, frame: frame(2), at: 5)?.title, "Wrist movement")
        XCTAssertNil(HUDGesture.recent(events, track: 2, frame: frame(), at: 5))
        XCTAssertNil(HUDGesture.recent(events, track: 1, frame: frame(epoch: 3), at: 5))
        XCTAssertNil(HUDGesture.recent(events, track: 1, frame: frame(at: 11), at: 11))
        XCTAssertNil(HUDGesture.title(for: .blink))
        let invalid = VoicePoint(time: 1, pitchHz: 330, levelDB: 0, flags: .invalid)
        XCTAssertNil(invalid.displayLevel)
        XCTAssertNil(invalid.usablePitch)
    }

    func testFocusAndReviewGeometryWithRetinaLetterboxingAndReservedRegions() throws {
        let windows = [CGSize(width: 980, height: 690), CGSize(width: 1280, height: 800),
                       CGSize(width: 1440, height: 900)]
        for window in windows {
            for scale: CGFloat in [1, 2] {
                for aspect: CGFloat in [16/9, 9/16] {
                    let viewport = HUDViewport.fit(aspect: aspect, in: window)
                    let px = viewport.applying(.init(scaleX: scale, y: scale))
                    for count in [1, 5, 7, 16] {
                        let sample = frame(count)
                        let cue = try XCTUnwrap(HUDReviewTag(events: [mark(5)], lines: [],
                                                            track: 1, frame: sample, time: 5))
                        for goals in [true, false] {
                            let zones = LiveHUDRegions(size: viewport.size, goals: goals,
                                                       captions: true, streams: 2, faces: sample.faces)
                            let protected = zones.audio.map { [$0] } ?? []
                            let bounds = CGRect(x: 0, y: 0, width: viewport.width,
                                                height: viewport.height - zones.bottomInset)
                            for mode in ["compact", "detailed", "hidden"] {
                                for face in sample.faces {
                                    let tap = CGPoint(x: px.minX + face.box.midX * px.width,
                                                      y: px.minY + face.box.midY * px.height)
                                    XCTAssertEqual(HUDViewport.track(at: tap, in: px, faces: sample.faces), face.id)
                                }
                                XCTAssertNil(HUDViewport.track(at: .zero, in: px, faces: sample.faces))
                                if mode == "hidden" { continue }
                                let layout = HUDLayout()
                                let items = layout.layout(frame: sample, history: [], size: viewport.size,
                                    selected: 1, details: mode == "detailed", bottomInset: zones.bottomInset,
                                    protected: protected, reviewedCue: cue)
                                XCTAssertTrue(items.dropFirst().allSatisfy { $0.review == nil && $0.rows.isEmpty })
                                if mode == "compact" { XCTAssertTrue(items.allSatisfy { $0.rows.isEmpty }) }
                                if count == 1, aspect > 1 { XCTAssertNotNil(items.first?.review) }
                                var blocked = protected + items.map(\.box)
                                for rect in items.compactMap(\.panel) + items.compactMap(\.badge) + items.compactMap(\.review) {
                                    XCTAssertTrue(bounds.contains(rect))
                                    XCTAssertFalse(blocked.contains { $0.intersects(rect) })
                                    blocked.append(rect)
                                }
                                let changed = layout.layout(frame: frame(count, at: 5.1, epoch: 8),
                                    history: [sample], size: viewport.size, selected: 1, details: mode == "detailed",
                                    bottomInset: zones.bottomInset, protected: protected, reviewedCue: cue)
                                XCTAssertTrue(changed.allSatisfy { $0.review == nil })
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testReadableTagsAndLowSignalAccessibility() throws {
        let sample = frame(at: 5, quality: 0.2)
        let cue = try XCTUnwrap(HUDReviewTag(events: [mark(5)], lines: [], track: 1, frame: sample, time: 5))
        let hud = FaceHUD(frame: sample, history: [], selected: 1, showDetails: true, reviewedCue: cue)
        XCTAssertTrue(hud.spokenDescription.contains("selected, Low signal"))
        XCTAssertTrue(hud.spokenDescription.contains("Reviewed reaction, Curious"))
        XCTAssertFalse(hud.spokenDescription.contains("Brow height"))
        let absent = FaceHUD(frame: nil, history: [], selected: 1, showDetails: false, reviewedCue: cue)
        XCTAssertEqual(absent.spokenDescription, "No tracks")
        func luminance(_ color: Color) -> Double {
            let rgb = color.resolve(in: .init())
            func channel(_ value: Float) -> Double {
                let c = Double(value)
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(rgb.red) + 0.7152 * channel(rgb.green) + 0.0722 * channel(rgb.blue)
        }
        for background in [HUDStyle.tagBackground, HUDStyle.panel] {
            for ink in [HUDStyle.reviewed, .white, HUDStyle.gold] {
                XCTAssertGreaterThanOrEqual((luminance(ink) + 0.05) / (luminance(background) + 0.05), 4.5)
            }
        }
    }

    @MainActor
    func testRealSessionPreviewRendersReviewedTagsInBothInspectorsAndRemovesThemOnUndo() throws {
        let s = Session(readHistory: false)
        defer { s.stopLive(); s.shutdown() }
        s.beginLiveReview(title: "Inspector")
        let box = try XCTUnwrap(CGContext(data: nil, width: 16, height: 9, bitsPerComponent: 8, bytesPerRow: 64,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let mailbox = LiveMailbox()
        let packet = Analyzer.Packet(frame: frame(), events: [], suggestion: nil, costMS: 1)
        mailbox.send(packet, aspect: 16/9, preview: try XCTUnwrap(box.makeImage()))
        s.receive(try XCTUnwrap(mailbox.take()))
        s.inspectTrack(1)
        XCTAssertNil(s.reviewedHUDCue)
        s.annotateReaction(.curious, topic: "demo", track: 1)
        XCTAssertEqual(s.reviewedHUDCue?.label, .curious)
        for selected in [false, true] {
            let view = Group {
                if selected { ParticipantTimeline(s: s, track: 1, preview: true) }
                else { ReactionLane(s: s, track: nil, preview: true) }
            }
            .frame(width: selected ? 318 : 266, height: 540, alignment: .topLeading)
            .background(HUDStyle.panel).foregroundStyle(.white).transaction { $0.disablesAnimations = true }
            let renderer = ImageRenderer(content: view)
            renderer.scale = selected ? 2 : 1
            let image = try XCTUnwrap(renderer.cgImage)
            let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 4 * image.width, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var annotationPixels = 0
            for i in stride(from: 0, to: image.width * image.height * 4, by: 4) {
                let red = Int(data[i]), green = Int(data[i + 1]), blue = Int(data[i + 2])
                if red > 135 && red > green && blue - red >= 20 { annotationPixels += 1 }
            }
            XCTAssertGreaterThan(annotationPixels, 10)
        }
        s.undoReaction()
        XCTAssertNil(s.reviewedHUDCue)
    }
}
