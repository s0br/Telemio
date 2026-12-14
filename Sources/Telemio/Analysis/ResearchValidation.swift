import Foundation

/// Offline, full-clip comparison against a human observer's independently
/// timed onsets. No identity, transcript, recording or face geometry in output.
enum ResearchValidation {
    enum Category: String, Codable, CaseIterable {
        case blink, sustainedOpening, handNearFace, headNod, headShake, headMovement, yawn

        func accepts(_ event: MotionEvent) -> Bool {
            switch self {
            case .blink: event.category == .blink
            case .sustainedOpening, .yawn: event.category == .sustainedOpening
            case .handNearFace: event.category == .handNearFace
            case .headNod: event.category == .headNod
            case .headShake: event.category == .headShake
            case .headMovement: event.category == .headNod || event.category == .headShake
            }
        }

        func eligible(_ face: FaceSample, pose: PostureSample?) -> Bool {
            switch self {
            case .blink: face.dynamics?.blinkEligible == true
            case .sustainedOpening, .yawn: face.quality >= 0.6 && face.mouth?.isFinite == true
            case .headNod: face.dynamics?.nodEligible == true
            case .headShake: face.dynamics?.shakeEligible == true
            case .headMovement: face.dynamics?.nodEligible == true || face.dynamics?.shakeEligible == true
            case .handNearFace:
                if let pose, let tilt = pose.shoulderTilt, abs(tilt) < 35,
                   let a = pose.joints[.leftShoulder], let b = pose.joints[.rightShoulder] {
                    face.box.midY < min(a.y, b.y) && abs(a.x - b.x) > 0 &&
                        (pose.joints[.leftWrist] != nil || pose.joints[.rightWrist] != nil)
                } else { false }
            }
        }
    }

    struct Label: Decodable {
        let category: Category
        let start: Double
        var track: Int? = nil
        var tile: Tile? = nil
        var participant: String? = nil
        var sourceEpoch: UInt64? = nil
        var peak, recovery: Double?
        enum CodingKeys: CodingKey { case category, start, track, tile, participant, peak, recovery }
    }

    struct Window: Codable {
        let start, end: Double
        let track: Int
        let cycles: Double
        // Independent normalized shoulder midpoint, never emitted in a report.
        struct Sample: Codable { let time, y: Double }
        var referenceTrace: [Sample]?
    }

    static let forbiddenProvenances: Set<String> = [
        "telemio", "telemio_output", "agent_consensus", "consensus",
        "ai_model", "model", "llm", "auto", "machine", "unverified"
    ]

    static func validParticipant(_ value: String) -> Bool {
        guard (1...32).contains(value.count) else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z") ||
            (scalar >= "0" && scalar <= "9") || scalar == "_" || scalar == "-"
        }
    }

    struct Reference: Decodable {
        let events: [Label]
        var categories: [Category]? = nil
        var toleranceSeconds: Double? = nil
        var shoulderWindows: [Window]? = nil
        var conditions: [Condition]? = nil
        var reviewers: Reviewers? = nil
        var trackAnnotations: [TrackAnnotation]? = nil
        var labelProvenance: String? = nil

        var requested: [Category] {
            let kinds = Set(categories ?? events.map(\.category))
            return Category.allCases.filter(kinds.contains)
        }

        func validate(duration: Double = .infinity) throws {
            let windows = shoulderWindows ?? []
            let tracks = trackAnnotations ?? []
            let kinds = Set(requested)
            guard !kinds.isEmpty || !windows.isEmpty || !tracks.isEmpty else { throw Failure.empty }
            if let provenance = labelProvenance {
                let normalized = provenance.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !normalized.isEmpty, !ResearchValidation.forbiddenProvenances.contains(normalized) else {
                    throw Failure.invalid
                }
            }
            guard (0...2).contains(toleranceSeconds ?? 0.25),
                  events.allSatisfy({ kinds.contains($0.category) && $0.start.isFinite &&
                      $0.start >= 0 && $0.start < duration && ($0.track ?? 1) > 0 &&
                      ($0.participant.map(ResearchValidation.validParticipant) ?? true) }) else { throw Failure.invalid }
            for event in events {
                if let peak = event.peak {
                    guard peak.isFinite, peak >= event.start, peak <= duration else { throw Failure.invalid }
                }
                if let recovery = event.recovery {
                    guard recovery.isFinite, recovery >= (event.peak ?? event.start), recovery <= duration else {
                        throw Failure.invalid
                    }
                }
            }
            var previousEnd = 0.0
            for condition in conditions ?? [] {
                guard condition.start >= previousEnd, condition.end > condition.start,
                      condition.end <= duration, condition.end.isFinite else { throw Failure.invalid }
                previousEnd = condition.end
            }
            var trackEndByParticipant: [String: Double] = [:]
            for span in tracks {
                guard ResearchValidation.validParticipant(span.participant),
                      span.start.isFinite, span.end.isFinite, span.start >= 0,
                      span.end > span.start, span.end <= duration,
                      span.tile.valid, span.endTile?.valid ?? true, span.epoch >= 0 else {
                    throw Failure.invalid
                }
                if let prev = trackEndByParticipant[span.participant], span.start < prev {
                    throw Failure.invalid
                }
                trackEndByParticipant[span.participant] = span.end
            }
            if let reviewers {
                try Reference(events: reviewers.first, categories: requested).validate(duration: duration)
                try Reference(events: reviewers.second, categories: requested).validate(duration: duration)
            }
            for kind in kinds {
                let labels = events.filter { $0.category == kind }
                if labels.contains(where: { $0.tile != nil }) &&
                    !labels.allSatisfy({ $0.tile?.valid == true && $0.track == nil }) { throw Failure.tile }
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
                var last = -Double.infinity
                for point in window.referenceTrace ?? [] {
                    guard point.time.isFinite, point.time > last, point.time >= window.start,
                          point.time <= window.end, (0...1).contains(point.y) else { throw Failure.window }
                    last = point.time
                }
                end = window.end
            }
        }
    }

    enum Failure: String, LocalizedError {
        case local = "Choose local files and an annotation JSON file no larger than 4 MiB."
        case empty = "Specify event categories, labelled onsets or shoulder windows."
        case invalid = "Check category names, onset times, track IDs, video duration and the 0–2 s tolerance."
        case tile = "Supply one normalized tile per label in a category, without track numbers."
        case track = "Within each category either identify the track for every onset or omit all track IDs."
        case window = "Use sorted, non-overlapping 24–25 s windows inside the recording, a positive track ID and a nonnegative cycle count."
        var errorDescription: String? { rawValue }
    }

    struct EventDiff: Encodable {
        var referenceOnset, observedOnset: Double?
        var onsetDeltaMS, peakDeltaMS, recoveryDeltaMS, confirmationDelayMS: Double?

        init(_ reference: Label?, _ prediction: MotionEvent?) {
            referenceOnset = reference?.start
            observedOnset = prediction?.onset
            guard let prediction else { return }
            confirmationDelayMS = 1000 * (prediction.confirmation - prediction.onset)
            guard let reference else { return }
            onsetDeltaMS = 1000 * (prediction.onset - reference.start)
            if let peak = reference.peak, let actual = prediction.peakTime,
               actual.isFinite, actual >= prediction.onset, actual <= prediction.end {
                peakDeltaMS = 1000 * (actual - peak)
            }
            if let recovery = reference.recovery, let actual = prediction.recovery,
               actual.isFinite, actual >= prediction.onset {
                recoveryDeltaMS = 1000 * (actual - recovery)
            }
        }
    }

    struct Score: Encodable {
        let category: Category
        var status: String
        let referenceCount, availableFrames: Int
        let trackSpecific: Bool
        var predictions, matched, falsePositives, missed, abstentions: Int?
        var precision, recall, f1, errorRate1MinusF1: Double?
        var meanAbsoluteOnsetErrorMS, signedOnsetBiasMS, p95AbsoluteOnsetErrorMS: Double?
        var p50AbsoluteOnsetErrorMS, falsePositivesPerEligibleMinute: Double?
        var coverage: Coverage?
        var unmappedLabels: Int?
        var comparison: String?
        var alignment: [EventDiff]?
    }

    /// For a fixed onset tolerance, matching the earliest eligible pair in
    /// chronological order maximizes the number of disjoint matches. Breaking
    /// ties by chronology is deliberate, not a minimum-error alignment.
    static func score(_ category: Category, reference: Reference, predictions: [MotionEvent],
                      availableFrames: Int, boxesOnly: Bool, coverage: Coverage? = nil) -> Score {
        let labels = reference.events.filter { $0.category == category }
        let scoped = labels.first?.track != nil || labels.first?.tile != nil
        let supported = availableFrames > 0 && (coverage?.calibratedSeconds ?? 1) > 0 &&
            (!boxesOnly || category == .handNearFace)
        var result = Score(category: category, status: supported ? "scored" : "unsupported",
                           referenceCount: labels.count, availableFrames: availableFrames, trackSpecific: scoped)
        if category == .yawn { result.comparison = "Exploratory agreement of sustained mouth openings with manual yawn labels" }
        result.coverage = coverage
        result.abstentions = coverage?.abstainedTrackFrames
        let unmapped = labels.filter { $0.tile != nil && $0.track == nil }.count
        if unmapped > 0 {
            result.unmappedLabels = unmapped
            result.status = "unmapped"
            return result
        }
        guard supported else { return result }
        guard !labels.isEmpty || reference.categories?.contains(category) == true else {
            result.status = "unlabelled"
            return result
        }
        let candidates = predictions.filter { category.accepts($0) && $0.isConfirmed(through: .infinity) }
        let detected = Dictionary(grouping: candidates) {
            MatchKey(epoch: $0.sourceEpoch, track: scoped ? $0.track : 0)
        }
        let expected = Dictionary(grouping: labels) {
            MatchKey(epoch: $0.sourceEpoch ?? 0, track: $0.track ?? 0)
        }
        let tolerance = (reference.toleranceSeconds ?? 0.25) + 1e-9
        var errors: [Double] = [], diffs: [EventDiff] = []
        let keys = Set(expected.keys).union(detected.keys).sorted {
            $0.epoch == $1.epoch ? $0.track < $1.track : $0.epoch < $1.epoch
        }
        for key in keys {
            let found = (detected[key] ?? []).sorted { $0.start < $1.start }
            var i = 0
            for label in (expected[key] ?? []).sorted(by: { $0.start < $1.start }) {
                while i < found.count && found[i].start < label.start - tolerance {
                    diffs.append(EventDiff(nil, found[i]))
                    i += 1
                }
                if i < found.count, found[i].start <= label.start + tolerance {
                    errors.append(1_000 * (found[i].start - label.start))
                    diffs.append(EventDiff(label, found[i]))
                    i += 1
                } else { diffs.append(EventDiff(label, nil)) }
            }
            for prediction in found.dropFirst(i) { diffs.append(EventDiff(nil, prediction)) }
        }
        result.alignment = diffs.sorted {
            ($0.referenceOnset ?? $0.observedOnset ?? 0) < ($1.referenceOnset ?? $1.observedOnset ?? 0)
        }
        result.predictions = candidates.count
        result.matched = errors.count
        result.falsePositives = candidates.count - errors.count
        result.missed = labels.count - errors.count
        if let seconds = coverage?.calibratedSeconds, seconds > 0 {
            result.falsePositivesPerEligibleMinute = 60 * Double(candidates.count - errors.count) / seconds
        }
        if !candidates.isEmpty { result.precision = Double(errors.count) / Double(candidates.count) }
        if !labels.isEmpty { result.recall = Double(errors.count) / Double(labels.count) }
        if result.precision != nil && result.recall != nil {
            let value = Double(2 * errors.count) / Double(candidates.count + labels.count)
            result.f1 = value
            result.errorRate1MinusF1 = 1 - value
        }
        if !errors.isEmpty {
            let absolute = errors.map { abs($0) }.sorted()
            result.signedOnsetBiasMS = errors.reduce(0, +) / Double(errors.count)
            result.meanAbsoluteOnsetErrorMS = absolute.reduce(0, +) / Double(errors.count)
            result.p50AbsoluteOnsetErrorMS = absolute[(absolute.count - 1) / 2]
            result.p95AbsoluteOnsetErrorMS = absolute[Int(ceil(0.95 * Double(errors.count))) - 1]
        }
        return result
    }

    struct MatchKey: Hashable {
        let epoch: UInt64
        let track: Int
    }

    struct ShoulderScore: Encodable {
        let window: Window
        let referenceCyclesPerMinute: Double
        let measuredCyclesPerMinute, absoluteError: Double?
        let assessment: ShoulderHistory.Assessment
        var cut = false
        var trace: TraceComparison?
    }

    /// One bounded history, cleared at every independent window boundary.
    struct ShoulderBench {
        let windows: [Window]
        private var history = ShoulderHistory()
        private var epoch: UInt64?
        private var crossedCut = false
        private var trace = TraceComparator()
        private(set) var results: [ShoulderScore] = []

        init(_ windows: [Window]) { self.windows = windows }

        private mutating func finishWindow() {
            let window = windows[results.count]
            let manual = 60 * window.cycles / (window.end - window.start)
            let assessment = history.assessment(for: window.track, at: window.end)
            var redacted = window
            redacted.referenceTrace = nil
            let measured = assessment.cyclesPerMinute
            results.append(ShoulderScore(window: redacted, referenceCyclesPerMinute: manual,
                                         measuredCyclesPerMinute: measured, absoluteError: measured.map { abs($0 - manual) },
                                         assessment: assessment, cut: crossedCut,
                                         trace: trace.report(for: window, cut: crossedCut)))
            epoch = nil
            crossedCut = false
            trace = TraceComparator()
            history = ShoulderHistory()
        }

        mutating func append(_ frame: AnalysisFrame) {
            while results.count < windows.count && frame.time > windows[results.count].end { finishWindow() }
            guard results.count < windows.count else { return }
            let window = windows[results.count]
            guard frame.time >= window.start else { return }
            if let epoch, epoch != frame.sourceEpoch {
                crossedCut = true
                history = ShoulderHistory()
            }
            epoch = frame.sourceEpoch
            guard !crossedCut else { return }
            var input = frame
            input.poses = input.poses.filter { $0.time >= window.start && $0.track == window.track }
            history.append(input)
            if let points = window.referenceTrace {
                for pose in input.poses where pose.isStable && pose.matchedFace(in: input) != nil {
                    guard let left = pose.joints[.leftShoulder], let right = pose.joints[.rightShoulder] else { continue }
                    trace.append(time: pose.time, y: (left.y + right.y) * 0.5, reference: points)
                }
            }
        }

        mutating func finish() {
            while results.count < windows.count { finishWindow() }
        }
    }

    private struct Report: Encodable {
        let realWorldStatus: String
        let frames: Int
        let boxesOnly: Bool
        let toleranceSeconds: Double
        let scores: [Score]
        let conditions: [ConditionReport]
        let participantScores: [ParticipantReport]?
        let trackContinuity: TrackContinuityReport?
        let reviewerAgreement: [Agreement]?
        let shoulderWindows: [ShoulderScore]
        let shoulderWindowsMeasured: Int
        let shoulderMeanAbsoluteError: Double?
        let interpretation = "Visible movements only. Shoulder cycles are not respiratory measurements. Manual yawn agreement is exploratory. Missing rates and undefined ratios are omitted."
    }

    static func run(video: URL, annotations: URL) async throws -> String {
        guard video.isFileURL, let data = try ValidationInput.read(annotations) else { throw Failure.local }
        let reference = try JSONDecoder().decode(Reference.self, from: data)
        try reference.validate()
        let kinds = reference.requested
        var bench = ShoulderBench(reference.shoulderWindows ?? [])
        let pose = !bench.windows.isEmpty || kinds.contains(.handNearFace)
        var frames = 0, duration = 0.0, boxesOnly = false
        var alignment = Alignment(reference.events)
        var counters = kinds.map(CoverageCounter.init)
        let windows = reference.conditions ?? []
        var byCondition = windows.map { _ in kinds.map(CoverageCounter.init) }
        let trackSpans = reference.trackAnnotations
        var continuity = trackSpans.map(TrackContinuityCounter.init)
        var byConditionContinuity = windows.map { _ in trackSpans.map(TrackContinuityCounter.init) }
        let participantNames = trackSpans.map { Array(Set($0.map(\.participant))).sorted() } ?? []
        var byParticipant: [String: [CoverageCounter]] = [:]
        if !participantNames.isEmpty && !kinds.isEmpty {
            for name in participantNames { byParticipant[name] = kinds.map(CoverageCounter.init) }
        }
        var window = 0
        var predicted: [MotionEvent] = []
        try await Analyzer.scan(video, includePosture: pose) { batch in
            boxesOnly = boxesOnly || batch.boxesOnly
            duration = max(duration, batch.duration, batch.through)
            frames += batch.count
            predicted.append(contentsOf: batch.events.filter { e in kinds.contains { $0.accepts(e) } })
            for frame in batch.frames {
                alignment.append(frame)
                for i in counters.indices { counters[i].append(frame) }
                let resolved = continuity?.append(frame) ?? [:]
                if !byParticipant.isEmpty {
                    for name in participantNames {
                        let filteredFaces: [FaceSample]
                        let filteredPoses: [PostureSample]
                        if let trackID = resolved[name] {
                            filteredFaces = frame.faces.filter { $0.id == trackID }
                            filteredPoses = frame.poses.filter { $0.track == trackID }
                        } else {
                            filteredFaces = []
                            filteredPoses = []
                        }
                        let scopedFrame = AnalysisFrame(time: frame.time, faces: filteredFaces,
                                                        poses: filteredPoses, sourceEpoch: frame.sourceEpoch)
                        for i in kinds.indices { byParticipant[name]![i].append(scopedFrame) }
                    }
                }
                while window < windows.count, frame.time >= windows[window].end { window += 1 }
                if window < windows.count, frame.time >= windows[window].start {
                    for i in kinds.indices { byCondition[window][i].append(frame) }
                    byConditionContinuity[window]?.append(frame)
                }
                if pose { bench.append(frame) }
            }
        }
        try reference.validate(duration: duration)
        bench.finish()
        alignment.finish()
        func evaluate(_ counters: [CoverageCounter], labels sourceLabels: [Label],
                      predictions sourcePredictions: [MotionEvent]) -> [Score] {
            let aligned = Reference(events: sourceLabels, categories: kinds,
                                    toleranceSeconds: reference.toleranceSeconds)
            return counters.map {
                let coverage = $0.report
                return score($0.category, reference: aligned, predictions: sourcePredictions,
                             availableFrames: coverage.availableFrames, boxesOnly: boxesOnly, coverage: coverage)
            }
        }
        func evaluateWindow(_ counters: [CoverageCounter], interval: Condition? = nil) -> [Score] {
            func inWindow(_ time: Double) -> Bool {
                guard let interval else { return true }
                return time >= interval.start && time < interval.end
            }
            return evaluate(counters,
                            labels: alignment.labels.filter { inWindow($0.start) },
                            predictions: predicted.filter { inWindow($0.onset) })
        }
        let scores = evaluateWindow(counters)
        let conditions = windows.indices.map { i in
            ConditionReport(window: windows[i],
                            scores: evaluateWindow(byCondition[i], interval: windows[i]),
                            trackContinuity: byConditionContinuity[i]?.report)
        }
        let participantScores: [ParticipantReport]? = (!byParticipant.isEmpty && continuity != nil) ? participantNames.map { name in
            let keys = continuity?.participantMatchKeys[name] ?? []
            let pLabels = alignment.labels.filter { label in
                if let p = label.participant { return p == name }
                if let track = label.track { return keys.contains(MatchKey(epoch: label.sourceEpoch ?? 0, track: track)) }
                return false
            }
            let pPredictions = predicted.filter { keys.contains(MatchKey(epoch: $0.sourceEpoch, track: $0.track)) }
            return ParticipantReport(participant: name,
                                     scores: evaluate(byParticipant[name] ?? [], labels: pLabels, predictions: pPredictions))
        } : nil
        let agreement = reference.reviewers.map { pair in
            kinds.map { pair.agreement(for: $0, tolerance: reference.toleranceSeconds ?? 0.25) }
        }
        let errors = bench.results.compactMap(\.absoluteError)
        let independent = reference.labelProvenance == "independent_human_dual_blind" && reference.reviewers != nil
        let report = Report(realWorldStatus: independent ? "REFERENCE_SUPPLIED" : "BLOCKED", frames: frames, boxesOnly: boxesOnly, toleranceSeconds: reference.toleranceSeconds ?? 0.25,
                            scores: scores, conditions: conditions, participantScores: participantScores,
                            trackContinuity: continuity?.report, reviewerAgreement: agreement,
                            shoulderWindows: bench.results, shoulderWindowsMeasured: errors.count,
                            shoulderMeanAbsoluteError: errors.isEmpty ? nil : errors.reduce(0, +) / Double(errors.count))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(report), as: UTF8.self)
    }
}

/// Read from a single handle. URL resource values may still describe an earlier
/// version of a label file that the reviewer has since replaced.
enum ValidationInput {
    static func read(_ url: URL) throws -> Data? {
        guard url.isFileURL else { return nil }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 4 * 1024 * 1024
        var result = Data()
        while let part = try file.read(upToCount: min(65536, limit + 1 - result.count)), !part.isEmpty {
            result.append(part)
            guard result.count <= limit else { return nil }
        }
        return result.isEmpty ? nil : result
    }
}
