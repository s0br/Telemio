import Foundation
import XCTest
@testable import Telemio

final class ConversationCoachTests: XCTestCase {
    private func line(_ text: String, _ speaker: String = "Alex", _ start: Double = 4) -> TranscriptLine {
        TranscriptLine(start:start,end:start+2,speaker:speaker,text:text)
    }

    private func build(_ lines: [TranscriptLine], _ observations: [ReplayMoment] = [],
                       roles: SearchRoles = SearchRoles(), options: ReviewOptions = ReviewOptions()) -> [ReplayMoment] {
        ConversationCoach.build(turns:ConversationCoach.turns(lines),roles:roles,observations:observations,
                                options:options,duration:60,hasTranscript:!lines.isEmpty)
    }

    func testTopicsAreAnchoredAndDoNotInventBuyers() throws {
        let original = line("We can't afford that.")
        let unknown = try XCTUnwrap(build([original]).first)
        XCTAssertEqual(unknown.source,"Transcript wording")
        XCTAssertEqual(unknown.detail,"“We can't afford that.”")
        XCTAssertEqual(unknown.start,4)
        XCTAssertEqual(unknown.replayRange(in:60),1.5..<8.5)
        XCTAssertNil(unknown.track)
        XCTAssertTrue(unknown.title.contains("budget"))
        XCTAssertNotNil(unknown.suggestion)
        XCTAssertEqual(build([original],roles:.init(buyers:["Alex"])).first?.source,"Buyer wording")
        XCTAssertEqual(build([original],roles:.init(sellers:["Alex"])).first?.source,"Seller wording")
        XCTAssertEqual(build([original],roles:.init(sellers:["Alex"],buyers:["Alex"])).first?.source,"Transcript wording")
        for text in ["This isn't too expensive.","The price is not a concern.","They said it's over budget.",
                     "Our budget is not an issue.","No budget constraints.","We have no problem with the price."] {
            XCTAssertTrue(build([line(text)]).isEmpty,text)
        }
    }

    func testRolloutDecisionAndPilotPromptsAreSpecific() {
        for (text,fragment) in [("Who signs off on this?","signs off"),("Can we start a pilot?","pilot"),
            ("How long does implementation take?","rollout"),("How much time would we save?","impact"),
            ("How are we measuring adoption across teams?","adoption"),
            ("How are we measuring the results of this change?","success"),
            ("Can you send a proposal?","next step"),("How much does this cost?","price")] {
            XCTAssertTrue(build([line(text)]).first?.title.contains(fragment) == true,text)
        }
    }

    func testNoSellerInterruptionClaimWithoutAdjacentCaptionEvidence() throws {
        let question = line("What are your next steps?")
        let next = line("Let me walk you through our plan.","Alex",6.2)
        let seller = SearchRoles(sellers:["Alex"])
        let pair = try XCTUnwrap(build([question,next],roles:seller).first)
        XCTAssertEqual(pair.title,"Leave room for an answer")
        XCTAssertTrue(pair.detail.contains(next.text))
        XCTAssertEqual(pair.end,next.end)
        XCTAssertNotEqual(build([question,next]).first?.title,pair.title)
        XCTAssertNotEqual(build([question,line("I need to consider this.","Sam",6.1),next],roles:seller).first?.title,pair.title)
    }

    func testCuesHaveTemporalScopeAndIgnoreIsolatedMicroMovements() throws {
        let eye = ReplayMoment.movement(.init(track:4,start:4.4,end:5.1,label:"Eyes narrowed",change:0.5),through:6)!
        let nod = ReplayMoment.movement(.init(track:4,start:5,end:5.8,label:"Head nod",change:2),through:7)!
        let pause = ReplayMoment(id:"quiet",kind:.pause,start:6,end:7.5,title:"Silence",detail:"")
        XCTAssertTrue(build([], [eye,nod]).isEmpty)
        let practice = try XCTUnwrap(build([], [eye,nod,pause]).first)
        XCTAssertEqual(practice.title,"Check how the point landed")
        XCTAssertNil(practice.track)
        XCTAssertFalse(practice.title.contains("agree"))
        let t = line("What are the next steps?")
        let cue = try XCTUnwrap(build([t],[eye,nod,pause]).first)
        XCTAssertEqual(build([t],[eye,nod,pause]).count,1)
        XCTAssertFalse(cue.title.contains("Eyes"))
        XCTAssertFalse(cue.detail.contains("narrowed"))
        XCTAssertEqual(cue.context.count,2)
        XCTAssertNil(cue.track)
        var opts = ReviewOptions()
        opts.audioContext = false
        opts.visualContext = false
        XCTAssertEqual(build([t],[eye,nod,pause],options:opts).first?.context,[])
        XCTAssertEqual(build([line(t.text,"Alex",18)],[eye,nod]).first?.context,[])
        XCTAssertTrue(build([line("Hi there.")],[eye]).isEmpty)
    }

    func testReactionsRetainAttributionAndDismissal() throws {
        let l = line("I'm frustrated with setup.")
        var e = ReactionEvent(id:"1",start:l.start,end:l.end,label:.frustrated,topic:"setup",evidence:.expressed,anchor:SalesAnchor(l))
        let cue = try XCTUnwrap(ReplayMoment.reaction(e,lines:[l]))
        XCTAssertEqual(cue.title,"Expressed · frustrated")
        XCTAssertTrue(cue.detail.contains(l.text))
        XCTAssertNil(ReplayMoment.reaction(e,lines:[line("No problem.")]))
        e.decision = .dismissed
        XCTAssertNil(ReplayMoment.reaction(e,lines:[l]))
        e.decision = .accepted; e.evidence = .reviewer; e.anchor = nil
        XCTAssertEqual(ReplayMoment.reaction(e,lines:[])?.title,"Reviewer · frustrated")
    }

    func testOptionsPersistAndWorkerCountsStayBounded() throws {
        let id = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName:id))
        defer { prefs.removePersistentDomain(forName:id) }
        var value = ReviewOptions.read(prefs)
        XCTAssertTrue(value.frames && value.labels)
        XCTAssertEqual(value.timeline,.coach)
        XCTAssertEqual(value.configuration(cores:10).softwareWorkers,4)
        value.speed = .fast; value.device = .gpu; value.labels = false
        value.save(prefs)
        let next = ReviewOptions.read(prefs)
        XCTAssertEqual(next,value)
        XCTAssertEqual(next.configuration(cores:2).softwareWorkers,1)
        XCTAssertEqual(next.configuration(cores:64).softwareWorkers,6)
        XCTAssertEqual(next.configuration().landmarkComputePreference,.gpu)
        XCTAssertEqual(try MetricsCommand.Options(["example.mp4","--power","fast","--compute","gpu"]).speed,.fast)
        XCTAssertThrowsError(try MetricsCommand.Options(["example.mp4","--power","unbounded"]))
    }

    func testDeviceRoutingKeepsEmptyResultsAndFallsBackOnErrorsOnly() {
        var ok = MacCheck()
        ok.surfaces = true; ok.landmarks.count = 0
        XCTAssertFalse(MacCheck.route(.gpu,report:ok) { XCTFail();return ok }.1)
        var failed = ok
        failed.landmarks.error = 9
        XCTAssertTrue(MacCheck.route(.automatic,report:failed) { XCTFail();return ok }.1)
        XCTAssertFalse(MacCheck.route(.neuralEngine,report:failed) { ok }.1)
        XCTAssertTrue(MacCheck.route(.neuralEngine,report:failed) { failed }.1)
        failed.surfaces = false
        XCTAssertTrue(MacCheck.route(.cpu,report:failed) { XCTFail();return ok }.1)
    }

    @MainActor
    func testTimelineInvalidatesWhenSpeakerOrTranscriptChanges() throws {
        let session = Session(readHistory:false)
        defer { session.shutdown() }
        session.beginLiveReview(title:"Local")
        session.duration = 50
        session.lines = [line("Can we start a pilot?")]
        XCTAssertEqual(session.timelineMoments.first?.source,"Transcript question")
        session.buyers = ["Alex"]
        XCTAssertEqual(session.timelineMoments.first?.source,"Buyer question")
        session.lines = [line("Hello there.")]
        XCTAssertTrue(session.timelineMoments.isEmpty)
    }

    func testSoftwareResultsAreIdenticalFrameByFrame() async throws {
        guard !FaceDetector.supportsSurfaces,
              let path = ProcessInfo.processInfo.environment["TELEMIO_PIN_CLIP"] else {
            throw XCTSkip("Needs a software-only host and the optional chair clip")
        }
        func scan(_ reference: Bool) async throws -> [String] {
            var rows = [String]()
            try await Analyzer.scan(URL(fileURLWithPath:path),through:2.12,serialReference:reference) { batch in
                for f in batch.frames {
                    let boxes = f.faces.map { "\($0.id) \($0.box)" }.joined(separator:";")
                    rows.append("\(f.time) \(boxes)")
                }
            }
            return rows
        }
        let a = try await scan(true)
        let b = try await scan(false)
        XCTAssertGreaterThan(a.count,50)
        XCTAssertEqual(a,b)
    }
}

extension ConversationCoachTests {
    func testTorsoCropMapsToSameTrackAndRejectsAnotherFaceAtShoulder() throws {
        let box = CGRect(x:0.4,y:0.1,width:0.2,height:0.2)
        let f = FaceSample(id:3,box:box,points:[],quality:0.9,brow:nil,eye:nil,mouth:nil)
        var frame = AnalysisFrame(time:1,faces:[f])
        let region = CGRect(x:200,y:0,width:600,height:500)
        let size = CGSize(width:1000,height:500)
        let pose = try XCTUnwrap(PostureSample(time:1,track:3,joints:[
            .leftShoulder:CGPoint(x:0.25,y:0.4),.rightShoulder:CGPoint(x:0.75,y:0.45)],size:region.size))
        let real = try XCTUnwrap(PinnedAnalysis.mapPose(pose,region:region,size:size,frame:frame,face:f))
        XCTAssertEqual(real.track,3)
        XCTAssertEqual(try XCTUnwrap(real.joints[.leftShoulder]).x,0.35,accuracy:0.0001)
        frame = AnalysisFrame(time:2,faces:[f])
        XCTAssertNil(PinnedAnalysis.mapPose(pose,region:region,size:size,frame:frame,face:f))
        let neighbor = FaceSample(id:7,box:CGRect(x:0.32,y:0.36,width:0.07,height:0.10),
                                  points:[],quality:0.8,brow:nil,eye:nil,mouth:nil)
        frame = AnalysisFrame(time:1,faces:[f,neighbor])
        XCTAssertNil(PinnedAnalysis.mapPose(pose,region:region,size:size,frame:frame,face:f))
    }
}
