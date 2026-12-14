import XCTest
import AVFoundation
@testable import Telemio

final class ReplayPinTests: XCTestCase {
    private func frame(_ t: Double, _ ids: [Int], epoch: UInt64 = 1, quality: Double = 0.9) -> AnalysisFrame {
        let box = CGRect(x: 0.2, y: 0.2, width: 0.1, height: 0.2)
        return AnalysisFrame(time: t, faces: ids.map {
            FaceSample(id: $0, box: box, points: [], quality: quality, brow: nil, eye: nil, mouth: nil)
        }, sourceEpoch: epoch)
    }

    func testNeverSelectByProximityOrCrossAReplacement() {
        let pin = TrackPin(id: 3, epoch: 1)
        let f = frame(0,[3]), low = frame(0.1,[3],quality: 0.05), other = frame(0.2,[8])
        XCTAssertNotNil(pin.face(in: f))
        XCTAssertNotNil(pin.face(in: low))
        XCTAssertNil(pin.face(in: frame(0.2,[])))
        XCTAssertNil(pin.face(in: other))
        XCTAssertNil(pin.face(in: frame(0.3,[3,8])))
        XCTAssertNil(pin.face(in: frame(0.4,[3],epoch: 2)))
        let recovery = frame(0.3,[3])
        XCTAssertNotNil(pin.face(in: recovery))
        XCTAssertEqual(pin.neighbors([f,low,other,recovery], now: 0.3).map(\.time),[0.3])
    }

    func testNoQuietWithoutContinuousMix() {
        func mix(_ time: Double, _ db: Double, _ source: Int = 0) -> VoicePoint {
            VoicePoint(time: time, pitchHz: nil, levelDB: db, source: .file(track: source))
        }
        var run = QuietRun()
        let data = [mix(0.1,-15)] + (2...16).map { mix(Double($0)/10,-70) } + [mix(1.7,-20)]
        let pause = data.compactMap { run.consume($0) }
        XCTAssertEqual(pause.count,1)
        XCTAssertEqual(pause.first?.replayRange(in: 2),0..<2)
        XCTAssertNil(pause.first?.track)
        for i in [0,7,16] {
            var broken = data
            broken.remove(at:i)
            var r = QuietRun()
            XCTAssertTrue(broken.compactMap { r.consume($0) }.isEmpty)
        }
        var switched = data
        switched[7] = mix(0.8,-70,1)
        var r = QuietRun()
        XCTAssertTrue(switched.compactMap { r.consume($0) }.isEmpty)
    }

    func testSustainedTiltRequiresMirroredAgreementAndContinuity() {
        XCTAssertNil(TiltWindow.EyeLine(2,-7))
        XCTAssertNil(TiltWindow.EyeLine.measure(.zero, CGPoint(x: 7,y: 1),faceWidth: 16))
        for interrupted in [true,false] {
            var w = TiltWindow()
            var result: [ReplayMoment] = []
            for i in 0...19 {
                let d = i < 9 ? -6.0 : 6.0
                result += w.consume(frame(Double(i)/10,[3],epoch: interrupted && i >= 9 ? 2 : 1),
                                    lines:[3: TiltWindow.EyeLine(d,d)!])
            }
            XCTAssertEqual(result.count,interrupted ? 0 : 1)
        }
    }

    func testTorsoIncludesShouldersAndClampsToImage() throws {
        let rect = try XCTUnwrap(PinnedAnalysis.torso(CGRect(x: 0.02,y: 0.1,width: 0.15,height: 0.22),width: 1280,height: 720))
        XCTAssertEqual(rect.minX,0)
        XCTAssertGreaterThan(rect.width,380)
        XCTAssertGreaterThan(rect.maxY,500)
        XCTAssertNil(PinnedAnalysis.torso(CGRect(x: 0.45,y: 0.8,width: 0.1,height: 0.2),width: 1280,height: 720))
    }

    @MainActor
    func testPrivateRecordingPinAndReplay() async throws {
        guard let path = ProcessInfo.processInfo.environment["TELEMIO_PIN_CLIP"] else { throw XCTSkip("Optional private gallery clip 03") }
        let s = Session(readHistory: false)
        s.player.isMuted = true
        defer { s.shutdown() }
        let source = URL(fileURLWithPath: path)
        s.load(Recording(title:"Pin test",url: source))
        func waitFor(_ reason: String, _ done: () -> Bool) async throws {
            for _ in 0..<1800 {
                if done() { return }
                try await Task.sleep(for: .milliseconds(35))
            }
            XCTFail(reason + " " + s.message)
            throw CancellationError()
        }
        try await waitFor("early index") { s.through > 1.2 && s.duration > 0 }
        s.seek(1)
        try await waitFor("pause") { !s.seekPending && s.currentFrame != nil }
        let face = try XCTUnwrap(s.currentFrame?.faces.first { $0.box.midX < 0.3 && $0.box.midY > 0.35 })
        let view = CGRect(x:0,y:0,width:1280,height:720)
        let target = HUDViewport.track(at: .init(x:face.box.midX*1280,y:face.box.midY*720), in:view,faces:s.currentFrame!.faces)
        XCTAssertEqual(target,face.id)
        s.inspectTrack(target)
        try await waitFor("crop") { !s.focus.pending }
        let first = try XCTUnwrap(s.focus.reading)
        XCTAssertEqual(first.current.time,1,accuracy:0.001)
        XCTAssertGreaterThan(first.samples.count,2)
        XCTAssertFalse(s.playing)
        print("PIN active while indexing",s.analyzing,"sample count",first.samples.count,"crop",first.current.crop.width,first.current.crop.height)
        s.seek(5)
        try await waitFor("occlusion") { !s.seekPending && abs(s.time-5)<0.01 }
        XCTAssertEqual(s.selected,target)
        XCTAssertNil(s.pinnedFace)
        XCTAssertEqual(s.focus.reading?.current.time,first.current.time)
        try await waitFor("indexed") { s.recordingMetrics.finished && !s.analyzing }
        let frames = s.recordingMetrics.video.frames
        XCTAssertNil(s.pinnedFace)
        s.seek(0.8)
        try await waitFor("same track recovery") { !s.seekPending && !s.focus.pending }
        XCTAssertEqual(s.pinnedFace?.id,target)
        XCTAssertEqual(try XCTUnwrap(s.focus.reading?.current.time),0.8,accuracy:0.001)
        let cue = try XCTUnwrap(s.replayMoments.first(where: { $0.kind == .pause }))
        s.replay(cue)
        try await waitFor("play range") { !s.seekPending && !s.loop.pendingResume }
        XCTAssertEqual(s.selected,target)
        XCTAssertEqual(s.loop.start,cue.replayRange(in:s.duration)?.lowerBound)
        XCTAssertTrue(s.playing)
        XCTAssertFalse(s.loop.repeating)
        print("PIN replay",s.time,s.loop.rangeDescription,"playing",s.playing)
        s.pause()
        XCTAssertEqual(frames,s.recordingMetrics.video.frames)
        s.inspectTrack(nil)
        XCTAssertNil(s.selected)
        XCTAssertNil(s.focus.reading)
    }

    @MainActor
    func testActualPausedPickBeforeIndexAndStaleSeek() async throws {
        guard let path = ProcessInfo.processInfo.environment["TELEMIO_PIN_CLIP"] else { throw XCTSkip("Optional private gallery clip 03") }
        let s = Session(readHistory:false)
        s.player.isMuted = true
        defer { s.shutdown() }
        s.load(Recording(title:"Early selection",url:URL(fileURLWithPath:path)))
        for _ in 0..<600 where s.duration <= 0 { try await Task.sleep(for:.milliseconds(20)) }
        s.seek(9.0)
        for _ in 0..<600 where s.seekPending { try await Task.sleep(for:.milliseconds(20)) }
        s.pickAheadOfIndex(CGPoint(x:0.50,y:0.39))
        for _ in 0..<200 where s.pendingPick == nil && s.selected == nil {
            try await Task.sleep(for:.milliseconds(20))
        }
        let pending = try XCTUnwrap(s.pendingPick)
        print("Native click before index",pending.time,"index through",s.through)
        XCTAssertTrue(s.analyzing)
        XCTAssertNil(s.selected)
        XCTAssertEqual(pending.time,9,accuracy:0.001)
        XCTAssertNil(pending.assigned(in:frame(8.96,[1])))
        s.seek(0.2)
        XCTAssertNil(s.pendingPick)
        XCTAssertNil(s.selected)
    }

    @MainActor
    func testPinSurvivesWeakAndMissingReadingsButCannotTransfer() {
        let s = Session(readHistory:false)
        defer { s.shutdown() }
        s.beginLiveReview(title:"Pin test")
        s.trace = [frame(0,[3])]
        s.inspectTrack(3)
        XCTAssertEqual(s.pinnedFace?.id,3)
        s.trace = [frame(0,[3],quality:0.05)]
        XCTAssertEqual(s.pinnedFace?.id,3)
        s.trace = [frame(0,[])]
        XCTAssertNil(s.pinnedFace)
        XCTAssertEqual(s.selected,3)
        s.trace = [frame(0,[8])]
        XCTAssertNil(s.pinnedFace)
        XCTAssertEqual(s.selected,3)
        s.trace = [frame(0,[3],epoch:2)]
        XCTAssertNil(s.pinnedFace)
        s.trace = [frame(0,[3])]
        XCTAssertEqual(s.pinnedFace?.id,3)
        s.inspectTrack(nil)
        XCTAssertNil(s.focus.pin)
    }
}
