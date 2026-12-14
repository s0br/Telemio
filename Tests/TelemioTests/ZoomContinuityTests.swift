import XCTest
import CoreVideo
@testable import Telemio

final class ZoomContinuityTests: XCTestCase {
    func testMeetingDropoutThroughFinalFrame() async throws {
        guard let path = ProcessInfo.processInfo.environment["TELEMIO_ZOOM_CLIP"] else {
            throw XCTSkip("Optional unmodified meeting excerpt")
        }
        let flow = ZoomContinuity()
        let renumber = ZoomContinuity()
        var withReturn = [AnalysisFrame]()
        let pin = TrackPin(id:13,epoch:7)
        let box = CGRect(x:0.445,y:0.31,width:0.09,height:0.16)
        var frames = [AnalysisFrame]()
        // Exercise the image matcher on the real pixels with the hard case
        // of no detector output for any frame after the manual anchor.
        try await VideoReader.read(URL(fileURLWithPath:path),range:24.118..<29) { buffer, orientation, time, _ in
            guard time >= 24.1199 else { return }
            let hit = FaceSample(id:13,box:box,points:[],quality:0.7,brow:nil,eye:nil,mouth:nil)
            var frame = AnalysisFrame(time:time,faces:frames.isEmpty ? [hit] : [],sourceEpoch:7)
            frame.zoomRegions = flow.update(buffer,orientation:orientation,frame:frame,change:.init())
            frames.append(frame)
            // The desktop observation returns a new detector number at
            // 27.160. It should not commandeer the pinned inspector.
            let original = CGRect(x:0.453,y:0.319,width:0.078,height:0.139)
            let later = CGRect(x:0.456,y:0.326,width:0.082,height:0.147)
            let box14 = (27.159...27.321).contains(time)
            let box15 = (28.319...28.441).contains(time) || (28.599...28.641).contains(time)
            let track = FaceSample(id:box14 ? 14 : box15 ? 15 : 13,box:box14 || box15 ? later : original,
                                    points:[],quality:0.7,brow:nil,eye:nil,mouth:nil)
            var result = AnalysisFrame(time:time,faces:withReturn.isEmpty || box14 || box15 ? [track] : [],sourceEpoch:7)
            result.zoomRegions = renumber.update(buffer,orientation:orientation,frame:result,change:.init())
            withReturn.append(result)
        }
        let previews = frames.compactMap { pin.zoomOnly(in:$0) }
        print("Zoom bridge",frames.count,previews.count,"through",frames.last(where:{ $0.zoomRegions != nil })?.time ?? -1)
        let views = withReturn.dropFirst().compactMap { pin.zoomOnly(in:$0) }
        print("Zoom through renumber",views.count,withReturn.last(where:{ pin.zoomOnly(in:$0) != nil })?.time ?? -1)
        XCTAssertEqual(views.count,121)
        XCTAssertTrue(views.contains(where:{ $0.separateDetection == 14 }))
        XCTAssertEqual(views.filter { $0.separateDetection == 15 }.count,6)
        XCTAssertTrue(withReturn.dropFirst().allSatisfy { pin.face(in:$0) == nil })
        XCTAssertEqual(frames.count,122)
        XCTAssertEqual(previews.count,frames.count - 1)
        XCTAssertTrue(frames.dropFirst().allSatisfy { pin.face(in:$0) == nil })
        XCTAssertTrue(previews.allSatisfy { abs($0.box.midX - box.midX) < box.width * 0.4 })
        XCTAssertTrue(pin.neighbors(frames,now:28.96).isEmpty)
        let last = try XCTUnwrap(frames.last)
        let region = try XCTUnwrap(pin.zoomOnly(in:last))
        XCTAssertEqual(last.zoomHit(CGPoint(x:region.box.midX,y:region.box.midY)),pin.id)
        let movie = URL(fileURLWithPath:path)
        let still = try await PinController.sourceCrop(movie,at:last.time,box:region.box)
        XCTAssertEqual(still.time,28.96,accuracy:0.00001)
        XCTAssertGreaterThan(still.crop.width,130)
        let crop = try XCTUnwrap(ParticipantCrop(selected:13,trace:frames,time:29,seeking:false,
              aspect:16/9,viewport:.init(width:294,height:161),preview:region))
        XCTAssertGreaterThan(crop.magnification,3)
        XCTAssertNil(ParticipantCrop(selected:14,trace:frames,time:29,seeking:false,
              aspect:16/9,viewport:.init(width:294,height:161),preview:region))
        XCTAssertNil(ParticipantCrop(selected:13,trace:frames,time:29,seeking:true,
              aspect:16/9,viewport:.init(width:294,height:161),preview:region))
    }

    func testOnlyConsecutiveUnambiguousPixelsCanHoldZoom() throws {
        func image(_ phase: Int) throws -> CVPixelBuffer {
            var value: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil,128,128,kCVPixelFormatType_32BGRA,nil,&value),kCVReturnSuccess)
            let buffer = try XCTUnwrap(value)
            CVPixelBufferLockBaseAddress(buffer,[])
            defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
            let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to:UInt8.self)
            for y in 0..<128 {
                for x in 0..<128 {
                    let offset = y*CVPixelBufferGetBytesPerRow(buffer)+x*4
                    let level: UInt8 = ((x/8+y/8+phase)%2 == 0) ? 40 : 180
                    for i in 0..<3 { data[offset+i] = level }
                    data[offset+3] = 255
                }
            }
            return buffer
        }
        let a = try image(0), b = try image(1)
        let box = CGRect(x:0.25,y:0.25,width:0.5,height:0.5)
        let pin = TrackPin(id:7,epoch:1)
        let tracker = ZoomContinuity()
        func step(_ time:Double, _ ids:[Int], _ image:CVPixelBuffer, epoch:UInt64 = 1,
                  change:SceneCuts.Change = .init()) -> AnalysisFrame {
            let faces = ids.map { FaceSample(id:$0,box:box,points:[],quality:0,brow:nil,eye:nil,mouth:nil) }
            var frame = AnalysisFrame(time:time,faces:faces,sourceEpoch:epoch)
            frame.zoomRegions = tracker.update(image,orientation:.up,frame:frame,change:change)
            return frame
        }
        _ = step(0,[7],a)
        let gap = step(0.04,[],a)
        XCTAssertNotNil(pin.zoomOnly(in:gap))
        XCTAssertNil(pin.face(in:gap))
        XCTAssertNotNil(pin.face(in:step(0.08,[7],a)))
        XCTAssertNil(pin.zoomOnly(in:step(0.12,[8],a))) // same location and pixels, different ID
        XCTAssertNil(pin.zoomOnly(in:step(0.16,[],a)))
        _ = step(0.2,[7],a)
        XCTAssertNil(pin.zoomOnly(in:step(0.24,[],b))) // changed foreground
        XCTAssertNil(pin.zoomOnly(in:step(0.28,[],a))) // no resurrection from a position
        _ = step(0.32,[7],a)
        XCTAssertNil(pin.zoomOnly(in:step(0.36,[],a,change:.init(retired:[7:.tileChanged]))))
        _ = step(0.4,[7],a)
        XCTAssertNil(pin.zoomOnly(in:step(0.44,[],a,epoch:2)))
        _ = step(0.5,[7],a)
        XCTAssertNil(pin.zoomOnly(in:step(1.0,[],a)))
        _ = step(1.01,[7],a)
        for i in 1...8 { _ = step(1.01+Double(i)/25, [],a) }
        XCTAssertNil(pin.zoomOnly(in:step(1.37,[8],b))) // a new person after a long gap
        _ = step(1.41,[7],a)
        for i in 1...8 { _ = step(1.41+Double(i)/25, [],a) }
        XCTAssertNil(pin.zoomOnly(in:step(1.77,[8],a))) // known entrant from another track
        _ = step(1.81,[7],a)
        for i in 1...8 { _ = step(1.81+Double(i)/25, [],a) }
        XCTAssertNil(pin.zoomOnly(in:step(2.17,[9,10],a))) // two competing new detections
        let cache = RecordedFrameStore(pageSize:1,cacheLimit:1)
        cache.append([gap,step(1.04,[7],a)])
        XCTAssertEqual(pin.zoomOnly(in:cache.exact(at:0.04)?.frame)?.box,box)
    }
}
