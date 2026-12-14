import Foundation

/// Read-only checks on two explicitly selected files. Neither the transcript,
/// its digest, speaker names nor free-form goal text appear in the report.
enum TranscriptValidation {
    enum Failure: Error { case invalid, tooLarge }

    static func run(_ args: [String]) throws -> Data {
        guard args.count == 3 else { throw Failure.invalid }
        let files = args.dropFirst().map { URL(fileURLWithPath: $0) }
        for file in files {
            let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard info.isRegularFile == true, let bytes = info.fileSize, (1...8_388_608).contains(bytes) else {
                throw Failure.invalid
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if args[0] == "--validate-links" {
            let input = try files.map { try JSONDecoder().decode(LinkInput.self, from: Data(contentsOf: $0)) }
            return try encoder.encode(links(reference: input[0], observed: input[1]))
        }
        let lines = try TranscriptParser.parse(files[0])
        guard !lines.isEmpty else { throw Failure.invalid }
        switch args[0] {
        case "--validate-captions":
            let observed = try TranscriptParser.parse(files[1])
            return try encoder.encode(captions(reference: lines, observed: observed))
        case "--validate-wording":
            let input = try JSONDecoder().decode(WordingInput.self, from: Data(contentsOf: files[1]))
            return try encoder.encode(wording(lines, labels: input))
        case "--validate-coaching":
            let input = try JSONDecoder().decode(GoalLabels.self, from: Data(contentsOf: files[1]))
            return try encoder.encode(coaching(lines, labels: input))
        default: throw Failure.invalid
        }
    }

    struct CaptionScore: Encodable {
        let schemaVersion = 1
        let kind = "captionValidation"
        var referenceWords = 0, observedWords = 0, wordErrors = 0
        var wordErrorRate: Double?
        var substitutions = 0, deletions = 0, insertions = 0
        var alignment: [SegmentDiff] = []
        var referenceCues = 0, observedCues = 0, alignedCues = 0
        var missingCues = 0, extraCues = 0, overlappingDuplicates = 0
        var missingFinalCue = false
        var unassignedSeconds = 0.0
        var onsetErrorMS, offsetErrorMS: RecordingMeasurements.Times?
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    // Exact edit distance with a rolling row. Bound pathological inputs instead
    // of truncating a long recording and returning a deceptively low error rate.
    private struct Edits {
        var substitutions = 0, deletions = 0, insertions = 0
        var total: Int { substitutions + deletions + insertions }
    }

    private static func distance(_ a: [String], _ b: [String]) throws -> Edits {
        var left = a[...], right = b[...]
        while !left.isEmpty && !right.isEmpty && left.first == right.first {
            left = left.dropFirst()
            right = right.dropFirst()
        }
        while !left.isEmpty && !right.isEmpty && left.last == right.last {
            left = left.dropLast()
            right = right.dropLast()
        }
        if left.isEmpty || right.isEmpty { return Edits(deletions: left.count, insertions: right.count) }
        guard left.count <= 64_000_000 / right.count else { throw Failure.tooLarge }
        var previous = (0...right.count).map { Edits(insertions: $0) }, next = previous
        for (i, x) in left.enumerated() {
            next[0] = Edits(deletions: i + 1)
            for (j, y) in right.enumerated() {
                // Ties prefer a diagonal operation, then a deletion.
                var best = previous[j]
                if x != y { best.substitutions += 1 }
                if previous[j+1].total + 1 < best.total {
                    best = previous[j+1]
                    best.deletions += 1
                }
                if next[j].total + 1 < best.total {
                    best = next[j]
                    best.insertions += 1
                }
                next[j+1] = best
            }
            swap(&previous, &next)
        }
        return previous[right.count]
    }

    static func captions(reference: [TranscriptLine], observed: [TranscriptLine]) throws -> CaptionScore {
        let ref = reference.sorted { $0.start < $1.start }
        let obs = observed.sorted { $0.start < $1.start }
        let a = ref.flatMap { words($0.text) }, b = obs.flatMap { words($0.text) }
        guard !a.isEmpty, a.count <= 150_000, b.count <= 150_000 else { throw Failure.invalid }
        var result = CaptionScore()
        result.referenceWords = a.count
        result.observedWords = b.count
        let edits = try distance(a, b)
        result.wordErrors = edits.total
        result.substitutions = edits.substitutions
        result.deletions = edits.deletions
        result.insertions = edits.insertions
        result.wordErrorRate = Double(result.wordErrors) / Double(a.count)
        result.referenceCues = ref.count
        result.observedCues = obs.count
        var unassignedEnd = 0.0, lastEnd: [[String]: Double] = [:]
        for line in obs {
            let key = words(line.text)
            if line.start < lastEnd[key, default: 0] { result.overlappingDuplicates += 1 }
            lastEnd[key] = max(lastEnd[key] ?? 0, line.end)
            if ["", "unknown", "unassigned", "unidentified"].contains(line.speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                result.unassignedSeconds += max(0, line.end - max(line.start, unassignedEnd))
                unassignedEnd = max(unassignedEnd, line.end)
            }
        }

        // Chronological one-to-one pairing by positive time overlap. The word
        // score remains independent of segmentation and of this pairing.
        var j = 0, onset: [Double] = [], offset: [Double] = []
        for (i, line) in ref.enumerated() {
            while j < obs.count && obs[j].end <= line.start {
                result.alignment.append(SegmentDiff(observed: j))
                j += 1
            }
            if j < obs.count && obs[j].start < line.end {
                result.alignment.append(SegmentDiff(reference: i, observed: j,
                    onsetDeltaMS: (obs[j].start - line.start) * 1000,
                    offsetDeltaMS: (obs[j].end - line.end) * 1000))
                onset.append(abs(line.start - obs[j].start) * 1000)
                offset.append(abs(line.end - obs[j].end) * 1000)
                j += 1
            } else {
                result.alignment.append(SegmentDiff(reference: i))
                if i == ref.count - 1 { result.missingFinalCue = true }
            }
        }
        for remaining in j..<obs.count { result.alignment.append(SegmentDiff(observed: remaining)) }
        result.alignedCues = onset.count
        result.extraCues = obs.count - onset.count
        result.missingCues = ref.count - onset.count
        result.onsetErrorMS = RecordingMeasurements.Times(onset)
        result.offsetErrorMS = RecordingMeasurements.Times(offset)
        return result
    }

    struct GoalLabels: Decodable {
        struct Check: Decodable {
            let through: Double
            let preset: Int
            let expected: SalesStage
            var owner: String?
            var deadline: String?
            var turns: [Int]?
            var corrected: Bool?
        }
        let schemaVersion: Int
        let sellers, buyers: [String]
        let checks: [Check]
    }

    struct GoalResult: Encodable {
        var preset: Int
        var checks = 0, abstentions = 0, exactStage = 0
        var matched = 0, extra = 0, missed = 0
        var ownerLabels = 0, ownerExact = 0, dateLabels = 0, dateExact = 0
        var evidenceLabels = 0, evidenceExact = 0, reviewed = 0, corrections = 0
        var precision, recall, correctionRate: Double?
        mutating func finish() {
            if matched + extra > 0 { precision = Double(matched) / Double(matched + extra) }
            if matched + missed > 0 { recall = Double(matched) / Double(matched + missed) }
            if reviewed > 0 { correctionRate = Double(corrections) / Double(reviewed) }
        }
    }

    struct CoachingScore: Encodable {
        let schemaVersion = 1
        let kind = "coachingValidation"
        var groups: [GoalResult]
    }

    static func coaching(_ lines: [TranscriptLine], labels: GoalLabels) throws -> CoachingScore {
        func keys(_ names: [String]) -> Set<String> {
            Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        }
        let sellers = keys(labels.sellers), buyers = keys(labels.buyers)
        let speakers = keys(lines.map(\.speaker))
        let turns = lines.sorted { $0.start < $1.start }
        let unknown: Set<String> = ["", "unknown", "speaker", "unknown speaker", "unassigned", "observer", "unidentified"]
        guard labels.schemaVersion == 1, (1...512).contains(labels.checks.count),
              !sellers.isEmpty, !buyers.isEmpty, sellers.isDisjoint(with: buyers),
              sellers.union(buyers).isDisjoint(with: unknown), sellers.union(buyers).isSubset(of: speakers),
              turns.count <= 2_000_000 / labels.checks.count else { throw Failure.invalid }
        var results: [GoalResult] = []
        for (index, goal) in MeetingCoach.goals.enumerated() {
            var row = GoalResult(preset: index), seen = Set<Double>()
            for label in labels.checks where label.preset == index {
                guard label.through.isFinite, label.through >= 0, seen.insert(label.through).inserted else { throw Failure.invalid }
                let state = MeetingCoach.snapshot(lines: turns, at: label.through, goal: goal,
                                                  mySpeaker: nil, sellers: sellers, buyers: buyers)
                let predicted = state.commitment
                let stage = predicted?.stage ?? .open
                row.checks += 1
                if stage == .open { row.abstentions += 1 }
                if stage == label.expected { row.exactStage += 1 }
                if stage == .accepted && label.expected == .accepted { row.matched += 1 }
                if stage == .accepted && label.expected != .accepted { row.extra += 1 }
                if stage != .accepted && label.expected == .accepted { row.missed += 1 }
                if let owner = label.owner {
                    row.ownerLabels += 1
                    if (predicted?.owner ?? "") == owner { row.ownerExact += 1 }
                }
                if let date = label.deadline {
                    row.dateLabels += 1
                    if (predicted?.deadline ?? "") == date { row.dateExact += 1 }
                }
                if let ids = label.turns {
                    guard ids.count <= turns.count, Set(ids).count == ids.count,
                          ids.allSatisfy({ turns.indices.contains($0) && turns[$0].end <= label.through }) else { throw Failure.invalid }
                    let evidence = predicted?.evidence ?? []
                    row.evidenceLabels += 1
                    if ids.map({ SalesAnchor(turns[$0]) }) == evidence,
                       evidence.allSatisfy({ $0.resolve(in: turns) != nil }) { row.evidenceExact += 1 }
                }
                if let corrected = label.corrected {
                    row.reviewed += 1
                    if corrected { row.corrections += 1 }
                }
            }
            if row.checks > 0 { row.finish(); results.append(row) }
        }
        guard results.reduce(0, { $0 + $1.checks }) == labels.checks.count else { throw Failure.invalid }
        return CoachingScore(groups: results)
    }
}

extension TranscriptValidation {
    /// Ordinals refer to chronological inputs. An absent ordinal is a miss or
    /// an extra. Signed errors use observation minus reference in milliseconds.
    struct SegmentDiff: Encodable {
        var reference: Int?
        var observed: Int?
        var onsetDeltaMS, offsetDeltaMS: Double?
        var speakerExact, linkExact: Bool?
    }

    struct Counts: Encodable {
        var matched = 0, extra = 0, missed = 0, abstained = 0
        var precision, recall: Double?

        mutating func finish() {
            if matched + extra > 0 { precision = Double(matched) / Double(matched + extra) }
            if matched + missed > 0 { recall = Double(matched) / Double(matched + missed) }
        }

        mutating func check(expected: Bool, supplied: Bool, exact: Bool) {
            if expected && supplied && exact { matched += 1; return }
            if expected { missed += 1 }
            if supplied { extra += 1 }
            if expected && !supplied { abstained += 1 }
        }
    }

    struct LinkInput: Decodable {
        struct Segment: Decodable {
            let start, end: Double
            let epoch: UInt64
            var speaker, track: Int?
        }
        let schemaVersion: Int
        var labelProvenance: String?
        var toleranceSeconds: Double?
        let links: [Segment]

        func validated() throws -> [Segment] {
            guard schemaVersion == 1, links.count <= 150_000 else { throw Failure.invalid }
            var lastEnd = 0.0
            let ordered = links.sorted { $0.start < $1.start }
            var prior: UInt64 = 0
            for item in ordered {
                guard item.start.isFinite, item.end.isFinite, item.end > item.start,
                      item.start >= lastEnd, item.epoch >= prior,
                      (item.speaker ?? 1) > 0, (item.track ?? 1) > 0,
                      item.track == nil || item.speaker != nil else { throw Failure.invalid }
                prior = item.epoch
                lastEnd = item.end
            }
            return ordered
        }
    }

    struct LinkScore: Encodable {
        let schemaVersion = 1
        let kind = "linkValidation"
        var realWorldStatus = "BLOCKED"
        var segments = Counts(), speakers = Counts(), links = Counts()
        var alignment: [SegmentDiff] = []
        var onsetErrorMS, offsetErrorMS: RecordingMeasurements.Times?
    }

    /// Compare one non-overlapping stream of labelled turns. Floor changes at
    /// scene cuts cannot join. Speaker and track IDs use the same local roster.
    static func links(reference: LinkInput, observed: LinkInput) throws -> LinkScore {
        let refs = try reference.validated(), obs = try observed.validated()
        let tolerance = reference.toleranceSeconds ?? 0.25
        guard (0...2).contains(tolerance) else { throw Failure.invalid }
        var result = LinkScore()
        if reference.labelProvenance == "independent_human_dual_blind", !refs.isEmpty {
            result.realWorldStatus = "REFERENCE_SUPPLIED"
        }
        var i = 0, j = 0, onsets = [Double](), offsets = [Double]()
        while i < refs.count || j < obs.count {
            let a = i < refs.count ? refs[i] : nil
            let b = j < obs.count ? obs[j] : nil
            if let a, let b, a.epoch == b.epoch, abs(a.start - b.start) <= tolerance + 1e-9,
               a.start < b.end, b.start < a.end {
                let onset = 1000 * (b.start - a.start), offset = 1000 * (b.end - a.end)
                onsets.append(abs(onset))
                offsets.append(abs(offset))
                let same = a.speaker == b.speaker
                let linked = same && a.track == b.track
                result.segments.matched += 1
                result.speakers.check(expected: a.speaker != nil, supplied: b.speaker != nil, exact: same)
                result.links.check(expected: a.track != nil, supplied: b.track != nil, exact: linked)
                result.alignment.append(SegmentDiff(reference: i, observed: j, onsetDeltaMS: onset, offsetDeltaMS: offset,
                    speakerExact: a.speaker == nil ? nil : same, linkExact: a.track == nil ? nil : linked))
                i += 1
                j += 1
            } else if let a, b.map({ a.epoch < $0.epoch || (a.epoch == $0.epoch && a.start <= $0.start) }) ?? true {
                result.segments.missed += 1
                if a.speaker != nil { result.speakers.missed += 1 }
                if a.track != nil { result.links.missed += 1 }
                result.alignment.append(SegmentDiff(reference: i))
                i += 1
            } else if let b {
                result.segments.extra += 1
                if b.speaker != nil { result.speakers.extra += 1 }
                if b.track != nil { result.links.extra += 1 }
                result.alignment.append(SegmentDiff(observed: j))
                j += 1
            }
        }
        result.segments.finish()
        result.speakers.finish()
        result.links.finish()
        result.onsetErrorMS = RecordingMeasurements.Times(onsets)
        result.offsetErrorMS = RecordingMeasurements.Times(offsets)
        return result
    }

    struct WordingInput: Decodable {
        struct Turn: Decodable {
            let turn: Int
            let labels: [ReactionLabel]
        }
        let schemaVersion: Int
        var labelProvenance: String?
        let wording: [Turn]
        var accepted: [Turn]?
    }

    struct WordingScore: Encodable {
        let schemaVersion = 1
        let kind = "wordingValidation"
        var realWorldStatus = "BLOCKED"
        var annotatedTurns = 0, reviewedTurns = 0, changedTurns = 0
        var expressed = Counts()
        var accepted: Counts?
    }

    /// The reference is separate from the user's accepted snapshot. Score
    /// only explicitly labelled turns, including explicit [] negatives.
    static func wording(_ lines: [TranscriptLine], labels: WordingInput) throws -> WordingScore {
        guard labels.schemaVersion == 1 else { throw Failure.invalid }
        func keyed(_ items: [WordingInput.Turn]) throws -> [Int: Set<ReactionLabel>] {
            var rows = [Int: Set<ReactionLabel>]()
            for row in items {
                let set = Set(row.labels)
                guard rows[row.turn] == nil, lines.indices.contains(row.turn),
                      set.count == row.labels.count else { throw Failure.invalid }
                rows[row.turn] = set
            }
            return rows
        }
        let expected = try keyed(labels.wording)
        let accepted = try keyed(labels.accepted ?? [])
        guard accepted.keys.allSatisfy({ expected[$0] != nil }) else { throw Failure.invalid }
        var result = WordingScore()
        if labels.labelProvenance == "independent_human_dual_blind", !expected.isEmpty {
            result.realWorldStatus = "REFERENCE_SUPPLIED"
        }
        result.annotatedTurns = expected.count
        result.reviewedTurns = accepted.count
        var reviewed = Counts()
        for (index, target) in expected {
            let extracted = ReactionExtractor.events(in: [lines[index]])
            let raw = Set(extracted.filter { !$0.resolved && $0.evidence == .expressed }.map(\.label))
            func add(_ observed: Set<ReactionLabel>, to counts: inout Counts) {
                counts.matched += observed.intersection(target).count
                counts.extra += observed.subtracting(target).count
                counts.missed += target.subtracting(observed).count
                if observed.isEmpty && !target.isEmpty { counts.abstained += 1 }
            }
            add(raw, to: &result.expressed)
            if let user = accepted[index] {
                if raw != user { result.changedTurns += 1 }
                add(user, to: &reviewed)
            }
        }
        result.expressed.finish()
        if !accepted.isEmpty {
            reviewed.finish()
            result.accepted = reviewed
        }
        return result
    }
}
