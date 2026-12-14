#if DEBUG
import Combine
import Foundation
import ImageIO
import CoreGraphics

/// The scenario protocol has no path, endpoint, arbitrary script or operating-system action.
/// Every input is a closed command on the five-second private QA fixture.
enum ScenarioFailure: String, Error {
    case invalidCommand, staleGeneration, invalidSequence, invalidState, unavailable, timeout, assertion, fixture
}

struct ScenarioCommand: Decodable {
    enum Operation: String, Decodable {
        case open, play, pause, seek, select, assign, correct, react, loop, search, goal, save
        case relink, reopen, replace, stop
    }

    let schemaVersion: Int
    let sequence: Int
    let generation: Int
    let op: Operation
    let index: Int?
    let value: String?
    let seconds: Double?

    static func parse(_ data: Data, sequence: Int, generation: Int) throws -> Self {
        guard data.count <= 2048,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let item = try? JSONDecoder().decode(Self.self, from: data),
              item.schemaVersion == 1 else { throw ScenarioFailure.invalidCommand }
        guard item.sequence == sequence, (1...128).contains(sequence) else { throw ScenarioFailure.invalidSequence }
        guard item.generation == generation else { throw ScenarioFailure.staleGeneration }
        var fields: Set<String> = ["schemaVersion", "sequence", "generation", "op"]
        let valid: Bool
        switch item.op {
        case .open, .replace:
            fields.insert("value")
            valid = item.value == (item.op == .open ? "pattern" : "alternate")
        case .seek:
            fields.insert("seconds")
            valid = item.seconds.map { $0.isFinite && (0..<5).contains($0) } == true
        case .select:
            fields.insert("index")
            valid = item.index.map { (0...10000).contains($0) } == true
        case .assign:
            fields.formUnion(["index", "value"])
            valid = item.index.map { (0..<4).contains($0) } == true
                && item.value.flatMap(MeetingRole.init(rawValue:)) != nil
        case .correct:
            fields.insert("index")
            valid = item.index == 2
        case .react, .loop:
            fields.insert("value")
            valid = item.value.flatMap(ReactionLabel.init(rawValue:)) != nil
        case .search:
            fields.insert("value")
            valid = ["Friday", "budget", "pilot", "setup"].contains(item.value ?? "")
        case .goal:
            fields.insert("value")
            valid = item.value.flatMap(GoalRule.init(rawValue:)) != nil
        default:
            valid = true
        }
        guard valid, fields == Set(object.keys) else { throw ScenarioFailure.invalidCommand }
        return item
    }
}

enum ScenarioAssertions {
    static func require(_ condition: Bool) throws {
        guard condition else { throw ScenarioFailure.assertion }
    }

    /// Input is the fixed 10 fps fixture. Use the requested presentation time,
    /// never the app's own frame index, as the independent reference.
    static func checkSeek(request: Double, playhead: Double, frame: Double?) throws {
        guard (0..<5).contains(request), playhead.isFinite, (frame?.isFinite == true) else {
            throw ScenarioFailure.assertion
        }
        let expected = floor(request * 10 + 1e-9) / 10
        guard let frame, abs(playhead - request) <= 0.002, abs(frame - expected) <= 0.002 else {
            throw ScenarioFailure.assertion
        }
    }

    /// Decode the actual saved bytes and inspect a small luminance grid.
    /// A blank image with the right dimensions or an unchanged window cannot
    /// stand in for opening a new inspector. This is not a visual approval.
    static func snapshot(_ png: Data, minWidth: Int, minHeight: Int, previous: [Int]? = nil) throws -> [Int] {
        let w = 96, h = 64
        guard png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width >= minWidth, image.height >= minHeight,
              let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 4*w,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = bitmap.data else { throw ScenarioFailure.assertion }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var samples: [Int] = []
        for offset in stride(from: 0, to: w*h*4, by: 4) {
            samples.append((Int(pixels[offset]) + 2*Int(pixels[offset + 1]) + Int(pixels[offset + 2])) / 4)
        }
        try checkPixels(samples, previous: previous)
        return samples
    }

    static func checkPixels(_ samples: [Int], previous: [Int]?) throws {
        guard let darkest = samples.min(), let lightest = samples.max(),
              lightest - darkest >= 40, samples.filter({ $0 >= darkest + 18 }).count >= 24 else {
            throw ScenarioFailure.assertion
        }
        if let previous {
            guard previous.count == samples.count,
                  zip(samples, previous).filter({ abs($0.0 - $0.1) > 12 }).count >= 18 else {
                throw ScenarioFailure.assertion
            }
        }
    }

    /// Synchronize with published changes. Subscribe before the first check,
    /// and always resume on the main actor after the observed setter completes.
    @MainActor
    static func until(_ session: Session, timeoutMS: Int = 15_000, _ condition: () -> Bool) async throws {
        try Task.checkCancellation()
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = session.objectWillChange.sink { _ in signal.yield(()) }
        let deadline = Task {
            try await Task.sleep(for: .milliseconds(timeoutMS))
            signal.finish()
        }
        defer {
            deadline.cancel()
            observation.cancel()
            signal.finish()
        }
        if condition() { return }
        for await _ in changes {
            try Task.checkCancellation()
            if condition() { return }
        }
        try Task.checkCancellation()
        throw ScenarioFailure.timeout
    }
}
#endif
