import XCTest
import CoreVideo
import ImageIO
@testable import Telemio

final class PlanB2Tests: XCTestCase {
    private func frame(_ tick: Int, id: Int = 3, x: Double = 0.34, epoch: UInt64 = 1,
                       wrist: CGPoint? = nil) -> AnalysisFrame {
        let t = Double(tick) / 5
        let y = 0.64 + 0.005 * sin(t * 2 * .pi * 16 / 60)
        let face = FaceSample(id: id, box: CGRect(x: x-0.10, y: 0.2, width: 0.20, height: 0.32),
                              points: [], quality: 0.9, brow: nil, eye: nil, mouth: nil)
        var joints: [PostureSample.Joint:CGPoint] = [
            .leftShoulder: CGPoint(x: x-0.14, y: y), .rightShoulder: CGPoint(x: x+0.14, y: y)]
        if let wrist {
            joints[.leftElbow] = CGPoint(x: x-0.1, y: y+0.11)
            joints[.leftWrist] = wrist
        }
        let pose = PostureSample(time:t,track:id,joints:joints,size:CGSize(width:1280,height:720))!
        return AnalysisFrame(time:t,faces:[face],poses:[pose],sourceEpoch:epoch)
    }

    func testLightingCameraAndSceneDiscontinuityAreLocal() {
        let detector = SceneContext()
        func sample(_ i: Int, x: Double, shift: Int = 0, pan: Bool = false) -> [PostureSample] {
            let a = frame(i,x:x), b = frame(i,id:4,x:0.82)
            return detector.assess(at:a.time,faces:a.faces+b.faces,poses:a.poses+b.poses) { v,_ in
                if v > 0.58 { return 128 }
                if pan { return v < 0.35 ? 0 : 255 }
                return 100 + shift
            }
        }
        XCTAssertNil(sample(0,x:0.34).first?.context)
        let lighting = sample(1,x:0.34,shift:35)
        XCTAssertEqual(lighting.first?.context,[.illumination])
        XCTAssertTrue(lighting[0].isStable)
        let moved = sample(2,x:0.37,pan:true)
        XCTAssertTrue(moved[0].context?.contains(.camera) == true)
        XCTAssertFalse(moved[0].isStable)
        XCTAssertNil(moved[1].context)
        let jumped = sample(3,x:0.19)
        XCTAssertTrue(jumped[0].context?.contains(.tile) == true)
        XCTAssertTrue(jumped[1].isStable)
        detector.reset()
        XCTAssertNil(sample(4,x:0.34).first?.context)
    }

    func testUnstableShouldersAndEpochBreaksNeverBecomeAContinuousWindow() throws {
        for interruption in ["none","occlusion","camera","cut"] {
            var h = ShoulderHistory()
            var coverage = SceneContext.Coverage()
            for i in 0...122 {
                var item = frame(i,epoch:interruption == "cut" && i >= 61 ? 2 : 1)
                if i == 61 {
                    if interruption == "camera" { item.poses[0].context = [.camera] }
                    if interruption == "occlusion" { item.poses = [] }
                }
                h.append(item)
                coverage.count(item)
            }
            XCTAssertEqual(coverage.opportunities,123)
            let assessment = h.assessment(for:3,at:24.4)
            if interruption == "none" {
                XCTAssertEqual(try XCTUnwrap(assessment.cyclesPerMinute),16,accuracy:0.5)
                XCTAssertEqual(coverage.exclusions,0)
            } else {
                XCTAssertNil(assessment.cyclesPerMinute)
                XCTAssertEqual(assessment.status,.insufficient)
                if interruption != "cut" { XCTAssertEqual(coverage.exclusions,1) }
            }
        }
    }

    func testWristNearAnotherFaceCannotCompleteAnApproachOrRepeatedMovement() {
        let body = BodyDynamics()
        var events = [MotionEvent]()
        for i in 0...10 {
            let a = frame(i,wrist: CGPoint(x:i.isMultiple(of:2) ? 0.08 : 0.32, y:0.36))
            let b = frame(i,id:4,x:0.26)
            let combined = AnalysisFrame(time:a.time,faces:a.faces+b.faces,poses:a.poses+b.poses)
            events += body.process(combined)
        }
        XCTAssertFalse(events.contains { $0.category == .handNearFace || $0.category == .wristMovement })
    }

    func testImportReviewBookmarksAndKeepMeasurementIndependent() throws {
        let json = #"{"events":[{"category":"yawn","start":2,"track":3}],"shoulderWindows":[{"start":0,"end":24.5,"track":3,"cycles":7}]}"#
        let labels = try BodyReviewLabels.imported(Data(json.utf8),duration:30)
        XCTAssertEqual(labels.map(\.time),[0,2])
        XCTAssertTrue(labels[0].label.contains("7.00 shoulder cycles"))
        XCTAssertEqual(labels[1].label,"Reviewed · Yawn · Track 3")
        var marks = [MomentMark]()
        XCTAssertEqual(BodyReviewLabels.append(labels,to:&marks),2)
        XCTAssertEqual(BodyReviewLabels.append(labels,to:&marks),0)
        XCTAssertThrowsError(try BodyReviewLabels.imported(Data(json.utf8),duration:23))
        XCTAssertThrowsError(try BodyReviewLabels.imported(Data(json.replacingOccurrences(of:"24.5",with:"20").utf8),duration:30))
        XCTAssertThrowsError(try BodyReviewLabels.imported(Data(json.replacingOccurrences(of:"{\"events\"",with:"{\"labelProvenance\":\"model\",\"events\"").utf8),duration:30))
    }

    func testTalkingEatingAndSustainedOpeningLabelsRequireAReviewer() {
        for (label, kind) in [("Talking", MotionEvent.Category.mouthOpeningCycle),
                              ("Eating",.mouthOpeningCycle), ("Long opening",.sustainedOpening)] {
            let movement = MotionEvent(track:3,start:2,end:3.5,label:label,change:95,
                                       category:kind,recovery:kind == .sustainedOpening ? nil : 3.5)
            let text = BodyReviewLabels.observation(movement)
            XCTAssertFalse(text?.localizedCaseInsensitiveContains("yawn") ?? true)
            XCTAssertTrue(text?.contains("1.50 s") == true)
            XCTAssertEqual(text?.contains("≥"),kind == .sustainedOpening)
        }
    }
}

extension PlanB2Tests {
    func testBriefRepeatedAndLongAperturesProduceOnlyTimedObservationCues() {
        // Synthetic geometry for syllable-like openings, chewing-like bursts
        // and a sustained opening. Only independently reviewed labels say why.
        for variant in 0...2 {
            let engine = MotionEngine()
            var events = [MotionEvent]()
            for tick in 0...145 {
                let open = (60..<114).contains(tick) && (variant == 2 || (variant == 0 ? tick % 6 < 3 : tick % 16 < 11))
                let signal = Detection(box: CGRect(x: 0.1, y: 0.2, width: 0.12, height: 0.25),
                                       points: [], quality: 0.95, brow: 0.21, eye: 0.1, mouth: open ? 0.21 : 0.01)
                events += engine.process([signal], at: Double(tick) / 20).events
            }
            let holds = events.filter { $0.category == .sustainedOpening }
            XCTAssertEqual(holds.count, variant == 2 ? 1 : 0)
            XCTAssertFalse(events.contains { $0.label.localizedCaseInsensitiveContains("yawn") })
            if let hold = holds.first {
                XCTAssertTrue(BodyReviewLabels.observation(hold)?.contains("≥") == true)
            }
        }
    }
}

extension PlanB2Tests {
    func testRotationsReadRealPixelRowsAndKeepLightingSeparate() throws {
        var raw: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 253, 127, kCVPixelFormatType_32BGRA, nil, &raw), kCVReturnSuccess)
        let buffer = try XCTUnwrap(raw)
        for orientation in [CGImagePropertyOrientation.up, .down, .left, .right,
                            .upMirrored, .downMirrored, .leftMirrored, .rightMirrored] {
            let context = SceneContext()
            for tick in 0...1 {
                XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
                memset(base, tick == 0 ? 60 : 150, CVPixelBufferGetBytesPerRow(buffer) * 127)
                XCTAssertEqual(CVPixelBufferUnlockBaseAddress(buffer, []), kCVReturnSuccess)
                let item = frame(tick)
                let observed = context.inspect(buffer, orientation: orientation, at: item.time,
                                               faces: item.faces, poses: item.poses)
                XCTAssertEqual(observed.first?.track, 3)
                if tick == 0 { XCTAssertNil(observed.first?.context) }
                else { XCTAssertEqual(observed.first?.context, [.illumination]) }
            }
        }
    }

    func testMissingSourceIsRejectedBeforeRunningAnInspection() async {
        let missing = URL(fileURLWithPath: "/dev/null")
        do {
            _ = try await FocusedAnalysis.run(missing, frame: frame(0), track: 42)
            XCTFail("An absent track must never be inspected.")
        } catch {
            XCTAssertEqual(error as? FocusedAnalysis.Failure, .invalid)
        }
        let problems: [HistoryFailure] = [.locked, .missing, .invalid, .oversized, .database(19), .pendingCleanup]
        XCTAssertEqual(Set(problems.map { $0.localizedDescription }).count, problems.count)
        XCTAssertTrue(problems.allSatisfy { !$0.localizedDescription.contains("/") })
    }
}
