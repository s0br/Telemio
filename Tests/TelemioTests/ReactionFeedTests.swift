import SwiftUI
import XCTest
@testable import Telemio

final class ReactionFeedTests: XCTestCase {
    private func frame(_ t: Double, epoch: UInt64 = 44, skip: Int? = nil, poor: Bool = false) -> AnalysisFrame {
        let faces = [1, 2].filter { $0 != skip }.map { id in
            FaceSample(id: id, box: CGRect(x: id == 1 ? 0.1 : 0.6, y: 0.3, width: 0.2, height: 0.25),
                       points: poor ? [] : [.zero], quality: poor ? 0.1 : 0.9, brow:nil,eye:nil,mouth:nil)
        }
        return AnalysisFrame(time:t, faces:faces, sourceEpoch:epoch)
    }

    @MainActor
    private func deliver(_ f: AnalysisFrame, _ s: Session, events: [MotionEvent] = []) {
        let packet = Analyzer.Packet(frame: f, events: events, suggestion: nil, costMS: 1)
        s.receive(LiveMailbox.Entry(packet: packet, aspect: 16/9, preview: .hold, events: events))
    }

    @MainActor
    func testMultipleUnpinnedTracksStaySeparateAndExpire() async throws {
        let s = Session(readHistory:false)
        defer { s.stopLive(); s.shutdown() }
        s.beginLiveReview(title:"Fixture")
        deliver(frame(3),s)
        s.annotateReaction(.curious,topic:"setup",track:1)
        s.annotateReaction(.frustrated,topic:"setup",track:2)
        await s.reactionFeed.settle(s)
        XCTAssertNil(s.selected)
        let badges = s.reactionFeed.visible(s,frame:s.currentFrame)
        XCTAssertEqual(badges[1]?.label,"Note · Curious")
        XCTAssertEqual(badges[2]?.label,"Note · Frustrated")
        XCTAssertNil(s.reactionFeed.visible(s,frame:frame(2.9))[1])
        XCTAssertTrue(s.reactionFeed.visible(s,frame:frame(3,epoch:45)).isEmpty)
        XCTAssertNil(s.reactionFeed.visible(s,frame:frame(3,skip:1))[1])
        s.inspectTrack(1)
        XCTAssertEqual(s.reactionFeed.visible(s,frame:frame(3)).count,2)
        s.undoReaction()
        await s.reactionFeed.settle(s)
        XCTAssertNil(s.reactionFeed.visible(s,frame:s.currentFrame)[2])
        deliver(frame(11),s)
        XCTAssertTrue(s.reactionFeed.visible(s,frame:s.currentFrame).isEmpty)
        s.stopLive()
        XCTAssertTrue(s.reactionFeed.cues.isEmpty)
    }

    @MainActor
    func testMotionNeedsTrackEpochConfirmationAndFreshEvidence() async {
        let s = Session(readHistory:false)
        defer { s.stopLive(); s.shutdown() }
        s.beginLiveReview(title:"Fixture")
        let m = MotionEvent(track:1,start:2.5,end:3,label:"Possible smile",change:4,category:.smileShape,sourceEpoch:44)
        deliver(frame(3),s,events:[m])
        XCTAssertEqual(s.reactionFeed.visible(s,frame:s.currentFrame)[1]?.label, "Possible smile")
        XCTAssertNil(s.reactionFeed.visible(s,frame:frame(3,poor:true))[1])
        XCTAssertNil(s.reactionFeed.visible(s,frame:frame(2.99))[1])
        XCTAssertTrue(s.reactionEvents.isEmpty)
        XCTAssertTrue(s.timelineMoments.contains { $0.motion == .smileShape })
        s.options.showReactions = false
        XCTAssertTrue(s.reactionFeed.visible(s,frame:s.currentFrame).isEmpty)
        XCTAssertFalse(s.timelineMoments.contains { $0.motion == .smileShape })
        s.options.showReactions = true
        deliver(frame(3.5,epoch:45),s)
        XCTAssertTrue(s.reactionFeed.visible(s,frame:s.currentFrame).isEmpty)
    }

    @MainActor
    func testFinalTranscriptAloneDoesNotIdentifyTheVisiblePerson() async {
        let s = Session(readHistory:false)
        defer { s.stopLive(); s.shutdown() }
        s.beginLiveReview(title:"Fixture")
        deliver(frame(5,skip:2),s)
        s.appendLiveTranscript([.init(start:2,end:5,speaker:"A",text:"I'm curious about pricing.")])
        s.inspectTrack(1)
        await s.reactionFeed.settle(s)
        XCTAssertTrue(s.reactionFeed.visible(s,frame:s.currentFrame).isEmpty)
        XCTAssertEqual(s.reactionEvents.first?.label,.curious)
        XCTAssertNil(s.reactionEvents.first?.track)
        XCTAssertTrue(s.timelineMoments.contains { $0.kind == .wording })
        s.appAudio = true
        s.transcribeApp = true
        XCTAssertFalse(s.canSuggestSpeaker, "Enabling inputs later cannot retroactively grant consent")
    }

    func testMouthHistoryDropsGapsCutsAndOldMeasurements() {
        var ring = MouthHistory()
        for i in 0...900 { ring.append(frame(Double(i) / 25), cut:false) }
        XCTAssertLessThanOrEqual(ring.samples.count,512)
        XCTAssertGreaterThanOrEqual(ring.samples.first!.time,15)
        ring.append(frame(36.1),cut:true)
        XCTAssertEqual(ring.samples.count,1)
        ring.append(frame(36.2,epoch:45),cut:false)
        XCTAssertEqual(ring.samples.count,1)
        ring.append(frame(38,epoch:45),cut:false)
        XCTAssertEqual(ring.samples.count,1)
    }

    func testPossibleSmileRequiresBothCornersWideningAndSustainedSupport() {
        func count(_ lift: Double?, _ width: Double, _ gap: Double, _ n: Int, interrupt: Bool = false) -> Int {
            let track = FacialTrack()
            var events = [MotionEvent]()
            for i in 0..<(40+n) {
                let base = i < 40
                if interrupt && i == 45 { track.interrupt() }
                let geom = FaceGeometry(yaw:0,pitch:0,lipWidth:base ? 0.75 : width,cornerLift:base ? 0 : lift)
                _ = track.measure(geom,at:Double(i)/25,id:1,mouth:gap,mouthDelta:nil,events:&events)
            }
            return events.filter { $0.category == .smileShape }.count
        }
        XCTAssertEqual(count(0.07,0.87,0.01,20),1)
        XCTAssertEqual(count(0.07,0.87,0.01,5),0)
        XCTAssertEqual(count(0.07,0.87,0.01,10,interrupt:true),0)
        XCTAssertEqual(count(0.07,0.75,0.01,20),0)
        XCTAssertEqual(count(0.07,0.87,0.2,20),0)
        XCTAssertEqual(count(nil,0.87,0.01,20),0)
        XCTAssertEqual(count(-0.06,0.87,0.01,20),0)
    }

    func testContourLiftIsEyeOrderIndependentAndRejectsOneSidedChanges() throws {
        let a = [CGPoint(x:-5,y:98),CGPoint(x:5,y:98),CGPoint(x:5,y:102),CGPoint(x:-5,y:102)]
        let b = a.map { CGPoint(x:$0.x + 100,y:$0.y) }
        let lips = [CGPoint(x:10,y:7),CGPoint(x:30,y:4),CGPoint(x:50,y:4),CGPoint(x:70,y:4),
                    CGPoint(x:90,y:7),CGPoint(x:70,y:-4),CGPoint(x:50,y:-4),CGPoint(x:30,y:-4)]
        func measure(_ contour:[CGPoint],swap:Bool=false) -> Double? {
            FaceMeasurements(leftEye:swap ? b : a,rightEye:swap ? a : b,leftBrow:[],rightBrow:[],
                             innerLips:[],outerLips:contour).geometry.cornerLift
        }
        XCTAssertEqual(try XCTUnwrap(measure(lips)),0.07,accuracy:0.0001)
        XCTAssertEqual(try XCTUnwrap(measure(lips,swap:true)),0.07,accuracy:0.0001)
        var uneven = lips
        uneven[0].y = -2
        XCTAssertLessThan(try XCTUnwrap(measure(uneven)),0)
        XCTAssertNil(measure([]))
    }
}

extension ReactionFeedTests {
    func testSustainedHeadTurnIsNotAnAttentionVerdict() {
        let track = FacialTrack()
        var events = [MotionEvent]()
        for i in 0...100 {
            let angle = i >= 40 ? 18.0 : 0.0
            _ = track.measure(FaceGeometry(yaw:angle),at:Double(i)/25,id:3,mouth:0,mouthDelta:nil,events:&events)
        }
        let turns = events.filter { $0.category == .headTurn }
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns.first?.label, "Head turned")
        XCTAssertGreaterThanOrEqual(turns.first?.confirmation ?? 0,2)
    }
}

extension ReactionFeedTests {
    func testTiltCueFromReplayMoment() throws {
        func makeMoment(
            id: String = "t-3-4.5",
            kind: ReplayMoment.Kind = .tilt,
            start: Double = 3.0,
            end: Double = 4.5,
            detail: String = "Center · The line between the eyes rotates by about 14° across consecutive frames.",
            track: Int? = 3,
            epoch: UInt64? = 7
        ) -> ReplayMoment {
            ReplayMoment(
                id: id,
                kind: kind,
                start: start,
                end: end,
                title: "Head tilt changes",
                detail: detail,
                track: track,
                epoch: epoch
            )
        }

        let valid = makeMoment()
        let cue = try XCTUnwrap(ParticipantCue.tilt(valid))
        XCTAssertEqual(cue.id, valid.id)
        XCTAssertEqual(cue.track, 3)
        XCTAssertEqual(cue.epoch, 7)
        XCTAssertEqual(cue.end, valid.end)
        XCTAssertEqual(cue.available, valid.end)
        XCTAssertEqual(cue.origin, .visual)
        XCTAssertEqual(cue.title, "Head tilt changed")
        XCTAssertEqual(cue.details, [valid.detail])
        XCTAssertNil(cue.quote)
        XCTAssertNil(cue.prompt)
        XCTAssertFalse(cue.resolved)

        XCTAssertNil(ParticipantCue.tilt(makeMoment(track: nil)))
        XCTAssertNil(ParticipantCue.tilt(makeMoment(track: 0)))
        XCTAssertNil(ParticipantCue.tilt(makeMoment(track: -1)))

        XCTAssertNil(ParticipantCue.tilt(makeMoment(kind: .movement)))
        XCTAssertNil(ParticipantCue.tilt(makeMoment(kind: .posture)))

        XCTAssertNil(ParticipantCue.tilt(makeMoment(epoch: nil)))
        XCTAssertNil(ParticipantCue.tilt(makeMoment(epoch: 0)))

        XCTAssertNil(ParticipantCue.tilt(makeMoment(start: 5.0, end: 4.5)))
        XCTAssertNil(ParticipantCue.tilt(makeMoment(start: -0.5, end: 1.0)))
        XCTAssertNil(ParticipantCue.tilt(makeMoment(start: .nan, end: 4.5)))
        XCTAssertNil(ParticipantCue.tilt(makeMoment(start: 3.0, end: .infinity)))

        XCTAssertNil(ParticipantCue.tilt(makeMoment(detail: "")))
        XCTAssertNil(ParticipantCue.tilt(makeMoment(detail: "   ")))
        XCTAssertNil(ParticipantCue.tilt(makeMoment(id: "")))
    }
}

extension ReactionFeedTests {
    @MainActor
    func testLiveTiltSurvivesCoalescingButNeverCrossesACut() async throws {
        let mailbox = LiveMailbox()
        let s = Session(readHistory:false)
        s.beginLiveReview(title:"Fixture")
        defer { mailbox.close(); s.stopLive(); s.shutdown() }
        func offer(_ t: Double, tilt: Bool = false, epoch: UInt64 = 44) {
            var packet = Analyzer.Packet(frame: frame(t,epoch:epoch), events:[], suggestion:nil, costMS:1)
            if tilt {
                packet.tilts = [ReplayMoment(id:"t-2-3",kind:.tilt,start:t-1.4,end:t,
                    title:"Head tilt changes",detail:"Eye line rotated",track:2,epoch:epoch)]
            }
            mailbox.send(packet, aspect:16/9)
        }
        offer(3,tilt:true)
        offer(3.04)
        let entry = try XCTUnwrap(mailbox.take())
        XCTAssertEqual(entry.packet.tilts.count,1)
        s.receive(entry)
        XCTAssertEqual(s.reactionFeed.visibleChanges(in:s).map(\.id), ["t-2-3"])
        XCTAssertEqual(s.reactionFeed.visible(s,frame:s.currentFrame)[2]?.label,"Head tilt changed")
        s.inspectTrack(1)
        XCTAssertTrue(s.reactionFeed.visibleChanges(in:s).isEmpty)
        s.inspectTrack(2)
        XCTAssertEqual(s.reactionFeed.visibleChanges(in:s).count,1)
        offer(3.5,tilt:true)
        offer(3.55,epoch:45)
        let cut = try XCTUnwrap(mailbox.take())
        XCTAssertTrue(cut.packet.tilts.isEmpty)
        s.receive(cut)
        XCTAssertTrue(s.tilts.isEmpty)
        XCTAssertTrue(s.reactionFeed.visible(s,frame:s.currentFrame).isEmpty)
        offer(5,tilt:true,epoch:45)
        XCTAssertTrue(try XCTUnwrap(mailbox.take(accepting:{ $0 > 4 })).packet.tilts.isEmpty)
    }
}

extension ReactionFeedTests {
    @MainActor
    func testLinkedReactionUsesTheOpeningOfALongTurn() async throws {
        let s = Session(readHistory: false)
        defer { s.stopLive(); s.shutdown() }
        s.beginLiveReview(title: "Synthetic")
        let turn = TranscriptLine(start: 6, end: 36, speaker: "", text: "I'm curious about pricing.")
        let points = (1...360).map { bin in
            VoicePoint(time: Double(bin) / 10, pitchHz: (61...100).contains(bin) ? 210 : 140,
                       levelDB: -21, source: .application)
        }
        s.voice.append(points, live: true)
        deliver(frame(turn.end), s)
        s.appendLiveTranscript([turn])
        s.linkReaction(try XCTUnwrap(s.reactionEvents.first), to: 1)
        await s.reactionFeed.settle(s)
        let cue = try XCTUnwrap(s.reactionFeed.visible(s, frame: s.currentFrame)[1])
        XCTAssertEqual(cue.origin, .linked)
        XCTAssertEqual(cue.details, ["Mix pitch rose · 140 to 210 Hz"])
        s.options.audioContext = false
        await s.reactionFeed.settle(s)
        XCTAssertEqual(s.reactionFeed.visible(s, frame: s.currentFrame)[1]?.details, [])
    }
}
