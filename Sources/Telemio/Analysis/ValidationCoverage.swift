import Foundation

extension ResearchValidation {
    /// A reviewer annotates a tile in upright, normalized top-left coordinates.
    /// Geometry is used while scanning and never appears in the report.
    struct Tile: Decodable {
        let x, y, width, height: Double
        var valid: Bool {
            x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1 && y + height <= 1
        }
        func track(in frame: AnalysisFrame) -> Int? {
            guard valid else { return nil }
            let tile = CGRect(x: x, y: y, width: width, height: height)
            let candidates = frame.faces.filter {
                let overlap = tile.intersection($0.box)
                return !$0.box.isEmpty && !overlap.isNull &&
                    overlap.width * overlap.height >= 0.75 * $0.box.width * $0.box.height
            }
            return candidates.count == 1 ? candidates[0].id : nil
        }
    }

    /// Resolve each onset against the frame being displayed then. Late or
    /// ambiguous observations are never replaced with a future face.
    struct Alignment {
        private(set) var labels: [Label]
        private var index = 0
        private var previous: AnalysisFrame?

        init(_ labels: [Label]) { self.labels = labels.sorted { $0.start < $1.start } }

        mutating func append(_ frame: AnalysisFrame) {
            resolve(through: frame.time, current: frame)
            previous = frame
        }

        private mutating func resolve(through cutoff: Double, current: AnalysisFrame?) {
            while index < labels.count && labels[index].start <= cutoff {
                let time = labels[index].start
                if let at = current?.time == time ? current : previous, (0...0.15).contains(time - at.time) {
                    labels[index].sourceEpoch = at.sourceEpoch
                    if let tile = labels[index].tile { labels[index].track = tile.track(in: at) }
                }
                index += 1
            }
        }

        mutating func finish() { resolve(through: .infinity, current: nil) }
    }

    struct Condition: Codable {
        enum Kind: String, Codable, CaseIterable {
            case control, speech, speechOverlap, laughter, drinking, partialFace
            case occlusion, glare, crossing, lowLight, smallTile, oblique, cameraMotion, cut, noFace
        }
        let kind: Kind
        let start, end: Double
    }

    /// Independent human span locating one anonymous participant in upright
    /// normalized video coordinates. Optional `endTile` linearly interpolates
    /// moving boxes across `[start, end)`. Geometry never appears in reports.
    struct TrackAnnotation: Decodable {
        let participant: String
        let start, end: Double
        let tile: Tile
        var endTile: Tile? = nil
        var cutEpoch: Int? = nil

        var epoch: Int { cutEpoch ?? 0 }

        func rect(at time: Double) -> CGRect {
            let first = CGRect(x: tile.x, y: tile.y, width: tile.width, height: tile.height)
            guard let last = endTile, end > start else { return first }
            let alpha = min(1, max(0, (time - start) / (end - start)))
            return CGRect(
                x: tile.x + (last.x - tile.x) * alpha,
                y: tile.y + (last.y - tile.y) * alpha,
                width: tile.width + (last.width - tile.width) * alpha,
                height: tile.height + (last.height - tile.height) * alpha
            )
        }
    }

    struct TrackContinuitySummary: Encodable {
        var annotatedFrames = 0
        var visibleFrames = 0
        var usableFrames = 0
        var ambiguousFrames = 0
        var missedFrames = 0
        var annotatedSpans = 0
        var observedSpans = 0
        var distinctTracks = 0
        var comparableTransitions = 0
        var identitySwitches = 0
        var identitySwitchRate: Double?
        var fragmentation: Int?
        var visibilityCoverage: Double?
        var usableCoverage: Double?

        mutating func finalize() {
            if comparableTransitions > 0 {
                identitySwitchRate = Double(identitySwitches) / Double(comparableTransitions)
            }
            if observedSpans > 0 {
                fragmentation = max(0, distinctTracks - observedSpans)
            }
            if annotatedFrames > 0 {
                visibilityCoverage = Double(visibleFrames) / Double(annotatedFrames)
                usableCoverage = Double(usableFrames) / Double(annotatedFrames)
            }
        }
    }

    struct ParticipantContinuity: Encodable {
        let participant: String
        let summary: TrackContinuitySummary
    }

    struct TrackContinuityReport: Encodable {
        let overall: TrackContinuitySummary
        let participants: [ParticipantContinuity]
    }

    /// Identity-aware tracking continuity evaluator. Never turns missing frames
    /// or ambiguous overlaps into zero-error transitions or true negatives.
    struct TrackContinuityCounter {
        private struct SpanKey: Hashable {
            let participant: String
            let cutEpoch: Int
        }

        private let annotations: [TrackAnnotation]
        private var annotatedSpans = Set<SpanKey>()
        private var spanTracks: [SpanKey: Set<Int>] = [:]
        private var lastTrack: [SpanKey: Int] = [:]
        private var rows: [String: TrackContinuitySummary] = [:]
        private(set) var participantMatchKeys: [String: Set<MatchKey>] = [:]

        init(_ annotations: [TrackAnnotation]) {
            self.annotations = annotations
            for participant in Set(annotations.map(\.participant)) {
                rows[participant] = TrackContinuitySummary()
            }
        }

        @discardableResult
        mutating func append(_ frame: AnalysisFrame) -> [String: Int] {
            let active = annotations.filter { frame.time >= $0.start && frame.time < $0.end }
            guard !active.isEmpty else { return [:] }
            var candidates: [[FaceSample]] = []
            candidates.reserveCapacity(active.count)
            var trackClaims: [Int: Int] = [:]
            for span in active {
                let rect = span.rect(at: frame.time)
                let matched = frame.faces.filter { face in
                    let overlap = rect.intersection(face.box)
                    return !face.box.isEmpty && !overlap.isNull &&
                        overlap.width * overlap.height >= 0.75 * face.box.width * face.box.height
                }
                candidates.append(matched)
                if matched.count == 1 {
                    trackClaims[matched[0].id, default: 0] += 1
                }
            }
            var resolved: [String: Int] = [:]
            let epoch = frame.sourceEpoch ?? 0
            for (span, matched) in zip(active, candidates) {
                let key = SpanKey(participant: span.participant, cutEpoch: span.epoch)
                annotatedSpans.insert(key)
                var row = rows[span.participant] ?? TrackContinuitySummary()
                row.annotatedFrames += 1
                if matched.isEmpty {
                    row.missedFrames += 1
                } else if matched.count > 1 || (trackClaims[matched[0].id] ?? 0) > 1 {
                    row.ambiguousFrames += 1
                } else {
                    let face = matched[0]
                    row.visibleFrames += 1
                    if face.hasLandmarks && (0.5...1).contains(face.quality) {
                        row.usableFrames += 1
                    }
                    spanTracks[key, default: []].insert(face.id)
                    if let previous = lastTrack[key] {
                        row.comparableTransitions += 1
                        if previous != face.id { row.identitySwitches += 1 }
                    }
                    lastTrack[key] = face.id
                    resolved[span.participant] = face.id
                    participantMatchKeys[span.participant, default: []].insert(MatchKey(epoch: epoch, track: face.id))
                }
                rows[span.participant] = row
            }
            return resolved
        }

        var report: TrackContinuityReport {
            let names = rows.keys.sorted()
            var overall = TrackContinuitySummary()
            var perParticipant: [ParticipantContinuity] = []
            for name in names {
                var summary = rows[name] ?? TrackContinuitySummary()
                let participantAnnotated = annotatedSpans.filter { $0.participant == name }
                let participantObserved = spanTracks.filter { $0.key.participant == name && !$0.value.isEmpty }
                summary.annotatedSpans = participantAnnotated.count
                summary.observedSpans = participantObserved.count
                summary.distinctTracks = participantObserved.values.reduce(0) { $0 + $1.count }
                summary.finalize()
                perParticipant.append(ParticipantContinuity(participant: name, summary: summary))

                overall.annotatedFrames += summary.annotatedFrames
                overall.visibleFrames += summary.visibleFrames
                overall.usableFrames += summary.usableFrames
                overall.ambiguousFrames += summary.ambiguousFrames
                overall.missedFrames += summary.missedFrames
                overall.annotatedSpans += summary.annotatedSpans
                overall.observedSpans += summary.observedSpans
                overall.distinctTracks += summary.distinctTracks
                overall.comparableTransitions += summary.comparableTransitions
                overall.identitySwitches += summary.identitySwitches
            }
            overall.finalize()
            return TrackContinuityReport(overall: overall, participants: perParticipant)
        }
    }

    struct TrackCoverage: Encodable {
        let track: Int
        var visibleFrames = 0
        var eligibleFrames = 0
        var abstainedFrames = 0
        var distinctPoseObservations = 0
        var calibratedSeconds = 0.0
    }

    struct Coverage: Encodable {
        var frames = 0
        var availableFrames = 0
        var noFaceFrames = 0
        var visibleTrackFrames = 0
        var eligibleTrackFrames = 0
        var abstainedTrackFrames = 0
        var calibratedSeconds = 0.0
        var distinctPoseObservations = 0
        var usableCoverage: Double? = nil
        var tracks: [TrackCoverage] = []
    }

    struct CoverageCounter {
        let category: Category
        private var counts: [Int: TrackCoverage] = [:]
        private var previous: [Int: Double] = [:]
        private var poseTimes: [Int: Double] = [:]
        private var epoch: UInt64?
        private var totals = Coverage()

        init(_ category: Category) { self.category = category }

        mutating func append(_ frame: AnalysisFrame) {
            totals.frames += 1
            if frame.faces.isEmpty { totals.noFaceFrames += 1 }
            if frame.sourceEpoch != epoch {
                previous = [:]
                poseTimes = [:]
                epoch = frame.sourceEpoch
            }
            var eligible = false
            var current: [Int: Double] = [:]
            for face in frame.faces {
                var row = counts[face.id] ?? TrackCoverage(track: face.id)
                row.visibleFrames += 1
                totals.visibleTrackFrames += 1
                let matches = frame.poses.filter { $0.track == face.id }
                let pose = matches.count == 1 && (0...0.201).contains(frame.time - matches[0].time) &&
                    (0.5...1).contains(face.quality) && face.box.width > 0 && face.box.height > 0 &&
                    frame.faces.filter({ $0.id == face.id }).count == 1 ? matches[0] : nil
                if let pose, poseTimes[face.id] != pose.time {
                    poseTimes[face.id] = pose.time
                    row.distinctPoseObservations += 1
                    totals.distinctPoseObservations += 1
                }
                if category.eligible(face, pose: pose) {
                    eligible = true
                    row.eligibleFrames += 1
                    totals.eligibleTrackFrames += 1
                    let time = category == .handNearFace ? pose?.time ?? frame.time : frame.time
                    let maxGap = category == .blink ? 0.115 : (category == .handNearFace ? 0.35 : 0.25)
                    if let last = previous[face.id], (0...maxGap).contains(time - last) {
                        row.calibratedSeconds += time - last
                        totals.calibratedSeconds += time - last
                    }
                    current[face.id] = time
                } else {
                    row.abstainedFrames += 1
                    totals.abstainedTrackFrames += 1
                }
                counts[face.id] = row
            }
            previous = current
            if eligible { totals.availableFrames += 1 }
        }

        var report: Coverage {
            var report = totals
            if report.frames > 0 {
                report.usableCoverage = Double(report.availableFrames) / Double(report.frames)
            }
            report.tracks = counts.values.sorted { $0.track < $1.track }
            return report
        }
    }

    struct ParticipantReport: Encodable {
        let participant: String
        let scores: [Score]
    }

    struct ConditionReport: Encodable {
        let window: Condition
        let scores: [Score]
        var trackContinuity: TrackContinuityReport? = nil
    }
}

extension ResearchValidation {
    struct Agreement: Encodable {
        let category: Category
        let firstCount, secondCount: Int
        var matched: Int?
        var onsetF1, meanAbsoluteDifferenceMS: Double?
        var peakDifferenceMS, recoveryDifferenceMS: RecordingMeasurements.Times?
    }

    /// Agreement compares two blind sets independently of machine detections.
    /// The main events array remains the adjudicated reference for scoring.
    struct Reviewers: Decodable {
        let first, second: [Label]

        func agreement(for category: Category, tolerance: Double) -> Agreement {
            let a = first.filter { $0.category == category }.sorted { $0.start < $1.start }
            let b = second.filter { $0.category == category }.sorted { $0.start < $1.start }
            var result = Agreement(category: category, firstCount: a.count, secondCount: b.count)
            guard !a.isEmpty || !b.isEmpty else { return result }
            if let x = a.first, let y = b.first {
                guard (x.track != nil) == (y.track != nil), (x.tile != nil) == (y.tile != nil) else { return result }
            }
            func sameTile(_ lhs: Tile?, _ rhs: Tile?) -> Bool {
                guard let lhs, let rhs else { return lhs == nil && rhs == nil }
                let x = CGRect(x: lhs.x, y: lhs.y, width: lhs.width, height: lhs.height)
                let y = CGRect(x: rhs.x, y: rhs.y, width: rhs.width, height: rhs.height)
                let common = x.intersection(y)
                let area = common.width * common.height
                return !common.isNull && area >= 0.5 * (x.width * x.height + y.width * y.height - area)
            }
            var used = Set<Int>()
            var error = 0.0, index = 0
            var peaks: [Double] = [], recoveries: [Double] = []
            for label in a {
                while index < b.count && b[index].start < label.start - tolerance - 1e-9 { index += 1 }
                for i in index..<b.count {
                    guard b[i].start <= label.start + tolerance + 1e-9 else { break }
                    guard !used.contains(i), label.track == b[i].track, label.participant == b[i].participant,
                          sameTile(label.tile, b[i].tile) else { continue }
                    if let x = label.peak, let y = b[i].peak { peaks.append(1000 * abs(x - y)) }
                    if let x = label.recovery, let y = b[i].recovery { recoveries.append(1000 * abs(x - y)) }
                    used.insert(i)
                    error += 1000 * abs(label.start - b[i].start)
                    break
                }
            }
            result.peakDifferenceMS = RecordingMeasurements.Times(peaks)
            result.recoveryDifferenceMS = RecordingMeasurements.Times(recoveries)
            result.matched = used.count
            result.onsetF1 = Double(2 * used.count) / Double(a.count + b.count)
            if !used.isEmpty { result.meanAbsoluteDifferenceMS = error / Double(used.count) }
            return result
        }
    }
}

extension ResearchValidation {
    struct TraceComparison: Encodable {
        let referenceSamples, matchedSamples: Int
        let coverage, meanAbsoluteMidpointError, meanAbsoluteTimeErrorMS: Double?
    }

    /// Streaming chronological one-to-one join. A reused pose cannot cover
    /// multiple reference samples. Missing values never become zero error.
    struct TraceComparator {
        private var lastTime = -Double.infinity
        private var next = 0, matched = 0
        private var displacement = 0.0, timing = 0.0

        mutating func append(time: Double, y: Double, reference: [Window.Sample]) {
            guard time.isFinite, time > lastTime, (0...1).contains(y) else { return }
            lastTime = time
            let bound = 0.100000001
            while next < reference.count && reference[next].time < time - bound { next += 1 }
            guard next < reference.count, reference[next].time <= time + bound else { return }
            displacement += abs(reference[next].y - y)
            timing += 1000 * abs(reference[next].time - time)
            next += 1
            matched += 1
        }

        func report(for window: Window, cut: Bool) -> TraceComparison? {
            guard let points = window.referenceTrace, !points.isEmpty else { return nil }
            let n = cut ? 0 : matched
            return TraceComparison(referenceSamples: points.count, matchedSamples: n,
                coverage: Double(n) / Double(points.count),
                meanAbsoluteMidpointError: n == 0 ? nil : displacement / Double(n),
                meanAbsoluteTimeErrorMS: n == 0 ? nil : timing / Double(n))
        }
    }
}
