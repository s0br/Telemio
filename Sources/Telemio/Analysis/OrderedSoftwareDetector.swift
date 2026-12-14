import CoreVideo
import Foundation
import QuartzCore

/// Each worker owns its Core Image detector. Only the calling reader updates
/// temporal state, in PTS order, including the optional second-scale check.
final class OrderedSoftwareDetector {
    private final class Slot: @unchecked Sendable {
        let detector = SoftwareFaceBoxes()
        let ready = DispatchGroup()
        var result: Result<DetectorOutput,Error>?
        func launch(_ input: DetectorInput, on queue: DispatchQueue, countAsParallel: Bool) {
            queue.async(group: ready) { [self] in
                result = Result {
                    try autoreleasepool {
                        let start = CACurrentMediaTime()
                        let raw = try detector.detect(input.image, orientation: input.orientation, pass: .candidates)
                        return DetectorOutput(faces: raw, detectorMS: (CACurrentMediaTime()-start)*1000, optimized: countAsParallel, software: true)
                    }
                }
            }
        }
    }
    private let queue = DispatchQueue(label: "Telemio.recording.boxes", qos: .userInitiated, attributes: .concurrent)
    private var pending: [(DetectorInput, Slot)] = []
    private var idle: [Slot] = []
    private var continuity = SoftwareFaceBoxes.Continuity()
    private let count: Int
    private var capacity: Int
    private var first = true
    typealias Accept = (DetectorInput, DetectorOutput) throws -> Void

    init(workers: Int) {
        count = max(1, min(6, workers))
        capacity = count
    }
    func push(_ item: DetectorInput, accept: Accept) throws {
        try Task.checkCancellation()
        capacity = min(capacity, RecordedDetectorPipeline.frameBudget(
            bytesPerRow: CVPixelBufferGetBytesPerRow(item.image),
            height: CVPixelBufferGetHeight(item.image), requested: count))
        while pending.count >= capacity { try consume(accept) }
        let slot = idle.popLast() ?? Slot()
        slot.launch(item, on: queue, countAsParallel: capacity > 1)
        pending.append((item, slot))
        // Show frame zero without waiting for a full window.
        if first { first = false; try consume(accept) }
    }

    func finish(accept: Accept) throws {
        while !pending.isEmpty { try consume(accept) }
    }

    private func consume(_ accept: Accept) throws {
        let (input, slot) = pending.removeFirst()
        slot.ready.wait()
        defer { slot.result = nil; idle.append(slot) }
        try Task.checkCancellation()
        guard let value = slot.result else { throw CocoaError(.coderInvalidValue) }
        var output = try value.get()
        let start = CACurrentMediaTime()
        let checks = continuity.hasAdditionalBox(in: output.faces)
            ? try slot.detector.detect(input.image, orientation: input.orientation, pass: .corroboration) : []
        output.faces = continuity.filter(output.faces, corroboratedBy: checks)
        output.detectorMS += (CACurrentMediaTime()-start)*1000
        try accept(input, output)
    }
}
