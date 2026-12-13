import Foundation
@testable import LieToMe

struct Rehearsal {
    static let duration = 42.0
    static let centers: [CGPoint] = [
        CGPoint(x: 0.245, y: 0.24), CGPoint(x: 0.745, y: 0.24),
        CGPoint(x: 0.16, y: 0.74), CGPoint(x: 0.49, y: 0.74), CGPoint(x: 0.823, y: 0.74)
    ]

    static func build() -> Analyzer.Batch {
        let engine = MotionEngine()
        var result = Analyzer.Batch()
        for tick in 0...Int(duration * 20) {
            let t = Double(tick) / 20
            let faces = centers.enumerated().map { i, c -> Detection in
                let box = CGRect(x: c.x - 0.066, y: c.y - 0.147, width: 0.132, height: 0.294)
                let u = t + Double(i) * 2.7
                let brow = 0.34 + 0.12 * pow(max(0, cos(u * 1.26)), 10)
                let eye = 0.17 - 0.075 * pow(max(0, sin(u * 1.77)), 16)
                let mouth = 0.07 + 0.06 * pow(max(0, cos(u * 2.12)), 6)
                return Detection(box: box, points: [], quality: 1, brow: brow, eye: eye, mouth: mouth)
            }
            let packet = engine.process(faces, at: t)
            result.frames.append(packet.frame)
            result.events += packet.events
        }
        result.duration = duration
        result.through = duration
        result.maxFaces = 5
        result.count = result.frames.count
        return result
    }
}

extension Rehearsal {
    static let lines = [
        TranscriptLine(start: 0, end: 4, speaker: "Sam", text: "Where should we begin?"),
        TranscriptLine(start: 22.1, end: 25, speaker: "Daniel", text: "That's over our budget."),
        TranscriptLine(start: 25.1, end: 28, speaker: "Priya", text: "Our budget is $2,500 this quarter."),
        TranscriptLine(start: 28.1, end: 31, speaker: "Maya", text: "Can we pilot this with one team first?"),
        TranscriptLine(start: 31.2, end: 35.5, speaker: "Sam", text: "That works. Who will coordinate the kickoff?"),
        TranscriptLine(start: 36, end: 41.2, speaker: "Alex", text: "I'll schedule the pilot kickoff on Monday.")
    ]
}
