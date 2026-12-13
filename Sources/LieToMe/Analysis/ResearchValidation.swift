import Foundation

/// Offline, full-clip comparison against a human observer's independently
/// timed onsets. No identity, transcript, recording or face geometry in output.
enum ResearchValidation {
    enum Category: String, Codable, CaseIterable {
        case blink, sustainedOpening, handNearFace, headNod, headShake, headMovement, yawn

        func accepts(_ event: MotionEvent) -> Bool {
            switch self {
            case .blink: event.label == "Blink"
            case .sustainedOpening, .yawn: event.label == "Sustained opening"
            case .handNearFace: event.label == "Left wrist near face" || event.label == "Right wrist near face"
            case .headNod: event.label.hasPrefix("Head nod cue")
            case .headShake: event.label.hasPrefix("Head shake cue")
            case .headMovement: Category.headNod.accepts(event) || Category.headShake.accepts(event)
            }
        }

        func available(in frame: AnalysisFrame) -> Bool {
            if self == .handNearFace {
                return frame.poses.contains {
                    $0.track != nil && $0.shoulderTilt != nil &&
                    ($0.joints[.leftWrist] != nil || $0.joints[.rightWrist] != nil)
                }
            }
            return frame.faces.contains {
                switch self {
                case .blink: $0.eye != nil || $0.dynamics?.eyeAsymmetry != nil
                case .sustainedOpening, .yawn: $0.mouth != nil
                case .headNod: $0.dynamics?.pitch != nil
                case .headShake: $0.dynamics?.yaw != nil
                case .headMovement: $0.dynamics?.pitch != nil || $0.dynamics?.yaw != nil
                case .handNearFace: false
                }
            }
        }
    }

    struct Label: Decodable {
        let category: Category
        let start: Double
        var track: Int? = nil
    }

    struct Window: Codable {
        let start, end: Double
        let track: Int
        let cycles: Double
    }

    struct Reference: Decodable {
        let events: [Label]
        var categories: [Category]? = nil
        var toleranceSeconds: Double? = nil
        var shoulderWindows: [Window]? = nil

        var requested: [Category] {
            let kinds = Set(categories ?? events.map(\.category))
            return Category.allCases.filter(kinds.contains)
        }

        func validate(duration: Double = .infinity) throws {
            let windows = shoulderWindows ?? []
            let kinds = Set(requested)
            guard !kinds.isEmpty || !windows.isEmpty else { throw Failure.empty }
            guard (0...2).contains(toleranceSeconds ?? 0.25),
                  events.allSatisfy({ kinds.contains($0.category) && $0.start.isFinite &&
                      $0.start >= 0 && $0.start < duration && ($0.track ?? 1) > 0 }) else { throw Failure.invalid }
            for kind in kinds {
                let labels = events.filter { $0.category == kind }
                if labels.contains(where: { $0.track != nil }) && labels.contains(where: { $0.track == nil }) {
                    throw Failure.track
                }
            }
            var end = 0.0
            for window in windows {
                guard window.start >= end, window.end <= duration, (24...25).contains(window.end - window.start),
                      window.track > 0, window.cycles.isFinite, (0...1000).contains(window.cycles) else {
                    throw Failure.window
                }
                end = window.end
            }
        }
    }

    enum Failure: String, LocalizedError {
        case local = "Choose local files and an annotation JSON file no larger than 4 MiB."
        case empty = "Specify event categories, labelled onsets or shoulder windows."
        case invalid = "Check category names, onset times, track IDs, video duration and the 0–2 s tolerance."
        case track = "Within each category either identify the track for every onset or omit all track IDs."
        case window = "Use sorted, non-overlapping 24–25 s windows inside the recording, a positive track ID and a nonnegative cycle count."
        var errorDescription: String? { rawValue }
    }

    struct Score: Encodable {
        let category: Category
        let status: String
        let referenceCount, availableFrames: Int
        let trackSpecific: Bool
        var predictions, matched, falsePositives, missed: Int?
        var precision, recall, meanAbsoluteOnsetErrorMS, signedOnsetBiasMS, p95AbsoluteOnsetErrorMS: Double?
        var comparison: String?
    }

    /// For a fixed onset tolerance, matching the earliest eligible pair in
    /// chronological order maximizes the number of disjoint matches. Breaking
    /// ties by chronology is deliberate, not a minimum-error alignment.
    static func score(_ category: Category, reference: Reference, predictions: [MotionEvent],
                      availableFrames: Int, boxesOnly: Bool) -> Score {
        let labels = reference.events.filter { $0.category == category }
        let scoped = labels.first?.track != nil
        let supported = availableFrames > 0 && (!boxesOnly || category == .handNearFace)
        var result = Score(category: category, status: supported ? "scored" : "unsupported",
                           referenceCount: labels.count, availableFrames: availableFrames, trackSpecific: scoped)
        if category == .yawn { result.comparison = "Exploratory agreement of sustained mouth openings with manual yawn labels" }
        guard supported else { return result }
        let candidates = predictions.filter(category.accepts)
        let detected = Dictionary(grouping: candidates) { scoped ? $0.track : 0 }
        let tolerance = (reference.toleranceSeconds ?? 0.25) + 1e-9
        var errors: [Double] = []
        for (key, group) in Dictionary(grouping: labels, by: { $0.track ?? 0 }) {
            let times = (detected[key] ?? []).map(\.start).sorted()
            var i = 0
            for onset in group.map(\.start).sorted() {
                while i < times.count && times[i] < onset - tolerance { i += 1 }
                if i < times.count, times[i] <= onset + tolerance {
                    errors.append(1_000 * (times[i] - onset))
                    i += 1
                }
            }
        }
        result.predictions = candidates.count
        result.matched = errors.count
        result.falsePositives = candidates.count - errors.count
        result.missed = labels.count - errors.count
        if !candidates.isEmpty { result.precision = Double(errors.count) / Double(candidates.count) }
        if !labels.isEmpty { result.recall = Double(errors.count) / Double(labels.count) }
        if !errors.isEmpty {
            let absolute = errors.map { abs($0) }.sorted()
            result.signedOnsetBiasMS = errors.reduce(0, +) / Double(errors.count)
            result.meanAbsoluteOnsetErrorMS = absolute.reduce(0, +) / Double(errors.count)
            result.p95AbsoluteOnsetErrorMS = absolute[Int(ceil(0.95 * Double(errors.count))) - 1]
        }
        return result
    }

    struct ShoulderScore: Encodable {
        let window: Window
        let referenceCyclesPerMinute: Double
        let measuredCyclesPerMinute, absoluteError: Double?
    }

    /// One bounded history, cleared at every independent window boundary.
    struct ShoulderBench {
        let windows: [Window]
        private var history = ShoulderHistory()
        private(set) var results: [ShoulderScore] = []

        init(_ windows: [Window]) { self.windows = windows }

        private mutating func finishWindow() {
            let window = windows[results.count]
            let manual = 60 * window.cycles / (window.end - window.start)
            let measured = history.rate(for: window.track, at: window.end)
            results.append(ShoulderScore(window: window, referenceCyclesPerMinute: manual,
                                         measuredCyclesPerMinute: measured, absoluteError: measured.map { abs($0 - manual) }))
            history = ShoulderHistory()
        }

        mutating func append(_ frame: AnalysisFrame) {
            while results.count < windows.count && frame.time > windows[results.count].end { finishWindow() }
            guard results.count < windows.count else { return }
            let window = windows[results.count]
            guard frame.time >= window.start else { return }
            var input = frame
            input.poses = input.poses.filter { $0.time >= window.start && $0.track == window.track }
            history.append(input)
        }

        mutating func finish() {
            while results.count < windows.count { finishWindow() }
        }
    }

    private struct Report: Encodable {
        let frames: Int
        let boxesOnly: Bool
        let toleranceSeconds: Double
        let scores: [Score]
        let shoulderWindows: [ShoulderScore]
        let shoulderWindowsMeasured: Int
        let shoulderMeanAbsoluteError: Double?
        let interpretation = "Visible movements only. Shoulder cycles are not respiratory measurements. Manual yawn agreement is exploratory. Missing rates and undefined ratios are omitted."
    }

    static func run(video: URL, annotations: URL) async throws -> String {
        guard video.isFileURL, annotations.isFileURL,
              let size = try annotations.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...4_194_304).contains(size) else { throw Failure.local }
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: annotations))
        try reference.validate()
        let kinds = reference.requested
        var bench = ShoulderBench(reference.shoulderWindows ?? [])
        let pose = !bench.windows.isEmpty || kinds.contains(.handNearFace)
        var frames = 0, duration = 0.0, boxesOnly = false
        var available: [Category: Int] = [:]
        var predicted: [MotionEvent] = []
        try await Analyzer.scan(video, includePosture: pose) { batch in
            boxesOnly = boxesOnly || batch.boxesOnly
            duration = max(duration, batch.duration, batch.through)
            frames += batch.count
            predicted.append(contentsOf: batch.events.filter { e in kinds.contains { $0.accepts(e) } })
            for frame in batch.frames {
                for category in kinds where category.available(in: frame) { available[category, default: 0] += 1 }
                if pose { bench.append(frame) }
            }
        }
        try reference.validate(duration: duration)
        bench.finish()
        let scores = kinds.map { score($0, reference: reference, predictions: predicted,
                                       availableFrames: available[$0, default: 0], boxesOnly: boxesOnly) }
        let errors = bench.results.compactMap(\.absoluteError)
        let report = Report(frames: frames, boxesOnly: boxesOnly, toleranceSeconds: reference.toleranceSeconds ?? 0.25,
                            scores: scores, shoulderWindows: bench.results, shoulderWindowsMeasured: errors.count,
                            shoulderMeanAbsoluteError: errors.isEmpty ? nil : errors.reduce(0, +) / Double(errors.count))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(report), as: UTF8.self)
    }
}
