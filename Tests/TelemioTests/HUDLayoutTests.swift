import XCTest
import SwiftUI
@testable import Telemio

final class HUDLayoutTests: XCTestCase {
    private let windows = [CGSize(width: 980, height: 690), CGSize(width: 1280, height: 800),
                           CGSize(width: 1440, height: 900)]

    private func grid(_ count: Int, time: Double = 0, dx: CGFloat = 0) -> AnalysisFrame {
        let columns = count == 1 ? 1 : count == 16 ? 4 : 3
        let rows = (count + columns - 1) / columns
        let w = 1 / CGFloat(columns), h = 1 / CGFloat(rows)
        var faces: [FaceSample] = []
        for i in 0..<count {
            let box = CGRect(x: (CGFloat(i % columns) + 0.34) * w + dx, y: (CGFloat(i / columns) + 0.22) * h,
                             width: w * 0.32, height: h * 0.50)
            let points = (0..<76).map { j in
                CGPoint(x: box.minX + box.width * (0.1 + CGFloat(j % 10) * 0.08),
                        y: box.minY + box.height * (0.1 + CGFloat(j / 10) * 0.1))
            }
            faces.append(FaceSample(id: count - i, box: box, points: points, quality: 1,
                                    brow: 4.0, eye: -16.0, mouth: 22.0))
        }
        return AnalysisFrame(time: time, faces: faces)
    }

    func testGridLayoutsProtectAllFacesLiveStripsAndOtherLabels() throws {
        for window in windows {
            for count in [1, 5, 7, 16] {
                for goal in [false, true] {
                    for details in [false, true] {
                        let frame = grid(count)
                        let regions = LiveHUDRegions(size: window, goals: goal, captions: true, streams: 2)
                        let audio = try XCTUnwrap(regions.audio)
                        let layout = HUDLayout()
                        let bounds = CGRect(x: 0, y: 0, width: window.width, height: window.height - regions.bottomInset)
                        // The selected track appears last in the source. It must have first choice.
                        let selected = count == 1 ? 1 : count - 1
                        let items = layout.layout(frame: frame, history: [], size: window, selected: selected,
                                                  details: details, bottomInset: regions.bottomInset, protected: [audio])
                        let first = try XCTUnwrap(items.first)
                        XCTAssertEqual(first.face.id, selected)
                        XCTAssertNotNil(first.panel)
                        XCTAssertEqual(!first.rows.isEmpty, details)
                        XCTAssertTrue(items.dropFirst().allSatisfy { $0.rows.isEmpty })
                        var blocked = [audio] + frame.faces.map {
                            $0.box.applying(CGAffineTransform(scaleX: window.width, y: window.height))
                        }
                        for rect in items.compactMap(\.panel) + items.compactMap(\.badge) {
                            XCTAssertTrue(bounds.contains(rect))
                            XCTAssertFalse(blocked.contains { rect.intersects($0) })
                            blocked.append(rect)
                        }
                    }
                }
            }
        }
    }

    func testStableTrackingAndLargeMovesRevalidateEveryPanel() throws {
        let size = windows[1]
        let layout = HUDLayout()
        func draw(_ time: Double, _ shift: CGFloat) -> [HUDLayout.Item] {
            layout.layout(frame: grid(7, time: time, dx: shift / size.width), history: [], size: size,
                          selected: 6, details: true)
        }
        let first = draw(0, 0)
        let jitter = draw(0.05, 1)
        XCTAssertEqual(first.map(\.panel), jitter.map(\.panel))
        let moved = draw(0.10, 80)
        XCTAssertNotEqual(moved.first?.panel, first.first?.panel)
        for rect in moved.compactMap(\.panel) {
            XCTAssertFalse(moved.contains { $0.box.intersects(rect) })
        }
        let rewind = draw(0, 0)
        XCTAssertEqual(first.map(\.panel), rewind.map(\.panel))
        let small = layout.layout(frame: grid(1), history: [], size: .init(width: 130, height: 70),
                                  selected: 1, details: true, bottomInset: 70)
        XCTAssertTrue(small.isEmpty)
    }

    func testFittedHitTargetsAtBothScalesAndHiddenHUD() {
        for window in windows {
            for scale: CGFloat in [1, 2] {
                for aspect: CGFloat in [16/9, 9/16] {
                    let size = CGSize(width: window.width * scale, height: window.height * scale)
                    let viewport = HUDViewport.fit(aspect: aspect, in: size)
                    XCTAssertEqual(viewport.midX, size.width / 2, accuracy: 0.001)
                    XCTAssertEqual(viewport.midY, size.height / 2, accuracy: 0.001)
                    for count in [1, 5, 7, 16] {
                        let faces = grid(count).faces
                        // Stage sends the displayed sample directly, independently of HUD visibility.
                        for face in faces {
                            let center = CGPoint(x: viewport.minX + face.box.midX * viewport.width,
                                                 y: viewport.minY + face.box.midY * viewport.height)
                            XCTAssertEqual(HUDViewport.track(at: center, in: viewport, faces: faces), face.id)
                        }
                        XCTAssertNil(HUDViewport.track(at: .zero, in: viewport, faces: faces))
                    }
                }
            }
        }
    }

    func testAudioReservationForSmallWindowsAndCaptionsWithoutGoals() throws {
        let size = CGSize(width: 320, height: 300)
        let regions = LiveHUDRegions(size: size, goals: true, captions: true, streams: 2)
        XCTAssertTrue(regions.stacked)
        XCTAssertFalse(regions.showGoal)
        XCTAssertGreaterThan(regions.bottomInset, 0)
        let panel = try XCTUnwrap(regions.audio)
        XCTAssertLessThan(panel.maxY, size.height - regions.bottomInset)
        XCTAssertNil(LiveHUDRegions(size: size, goals: false, captions: false, streams: 0).audio)
        let face = FaceSample(id: 1, box: CGRect(x: 0, y: 0, width: 0.25, height: 0.3),
                              points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
        let moved = LiveHUDRegions(size: windows[0], goals: true, captions: true, streams: 2, faces: [face])
        XCTAssertGreaterThan(try XCTUnwrap(moved.audio).minX, windows[0].width * 0.25)
    }

    func testMeshReusesIndicesOnlyDuringContinuousCoverageAndSuppressesWeakReadings() throws {
        let cache = HUDLayout()
        let points = try XCTUnwrap(grid(1).faces.first).points.map { CGPoint(x: $0.x * 800, y: $0.y * 450) }
        func mesh(_ time: Double, _ points: [CGPoint]) -> HUDMesh {
            _ = cache.layout(frame: grid(1, time: time), history: [], size: windows[0], selected: 1, details: true)
            return cache.mesh(for: 1, points: points, width: 256)
        }
        let original = mesh(0, points)
        XCTAssertFalse(original.edges.isEmpty)
        XCTAssertEqual(mesh(0.03, points).builtAt, 0)
        XCTAssertEqual(mesh(0.07, Array(points.prefix(52))).builtAt, 0.07)
        XCTAssertEqual(mesh(2, points).builtAt, 2)
        let weak = FaceSample(id: 1, box: .zero, points: [.zero], quality: 0.2, brow: 80, eye: 50, mouth: 25)
        XCTAssertTrue(HUDSignal.channels(weak, history: [], now: 0).isEmpty)
        XCTAssertNil(HUDMetric.brow.value(weak))
    }

    @MainActor
    func testRenderAtRetinaScaleLeavesReservedPixelsTransparent() throws {
        let size = windows[0]
        let audio = CGRect(x: 200, y: 20, width: 180, height: 90)
        for count in [1, 5, 7, 16] {
            let frame = grid(count)
            let start = CACurrentMediaTime()
            let renderer = ImageRenderer(content: FaceHUD(frame: frame, history: [frame], selected: 1,
                showDetails: true, bottomInset: 145, protected: [audio]).frame(width: size.width, height: size.height))
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            let elapsed = (CACurrentMediaTime() - start) * 1_000
            print("HUD renderer sample tracks=\(count) scale=2 elapsedMS=\(elapsed)")
            XCTAssertEqual(image.width, 1960)
            XCTAssertEqual(image.height, 1380)
            let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 4 * image.width, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var drawn = 0, collisions = 0
            for y in stride(from: 1, to: image.height, by: 3) {
                for x in stride(from: 1, to: image.width, by: 3) where data[(y * image.width + x) * 4 + 3] > 0 {
                    drawn += 1
                    let point = CGPoint(x: CGFloat(x)/2, y: CGFloat(y)/2)
                    if point.y > size.height - 144 || audio.insetBy(dx: 1, dy: 1).contains(point) { collisions += 1 }
                }
            }
            XCTAssertGreaterThan(drawn, 0)
            XCTAssertEqual(collisions, 0)
        }
    }
}
