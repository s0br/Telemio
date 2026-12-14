import Foundation

/// A local report of the visible matches. Only enumerated measurement labels and
/// numbers are exported. Raw transcript, queries, source names and notes stay out.
struct CorrelationReport: Encodable, Sendable {
    let matches: [CorrelationEngine.Match]
    let windowSeconds: Double
    let direction: String
    let pitchThresholdPercent: Double
    let levelThresholdDB: Double
    let minimumIntervalSeconds: Double
    let ordered: Bool
    let channels: [CorrelationEngine.Kind]
    let visualTrack: Int?
    let overlap: Bool
    let captionRole: SearchRole?
    let audioSource: SearchAudio?
    let fromSeconds, toSeconds: Double?
    let method = "Times in source seconds. Audio identifies the input stream. Pitch and level compare 300 ms medians to up to six preceding seconds. Quiet periods require measured level at or below −46 dBFS. Caption gaps do not establish silence. Track numbers are temporary. Nearby events do not identify a speaker or establish causation, agreement or emotion."

    init(_ matches: [CorrelationEngine.Match], query: CorrelationQuery, includeReactions: Bool = false) {
        // A reaction time is itself sensitive. Omit the complete matching
        // sequence, including its anchor, unless the user specifically opts in.
        self.matches = includeReactions ? matches : matches.filter { match in
            !match.cues.contains { $0.kind == .reaction }
        }
        windowSeconds = query.seconds
        direction = query.direction.rawValue
        pitchThresholdPercent = query.pitch
        levelThresholdDB = query.level
        minimumIntervalSeconds = query.quiet
        ordered = query.ordered
        channels = query.required.filter { includeReactions || $0 != .reaction }
        visualTrack = query.track
        overlap = query.simultaneous
        captionRole = query.role
        audioSource = query.audio
        fromSeconds = query.interval?.lowerBound
        toSeconds = query.interval?.upperBound
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    func csv() -> Data {
        func number(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "" }
            return String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        func quote(_ value: String) -> String {
            let prefix = value.trimmingCharacters(in: .whitespacesAndNewlines).first.map { "=+-@".contains($0) } == true ? "'" : ""
            return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let includeReactions = matches.contains { $0.cues.contains { $0.reaction != nil } }
        let extra = includeReactions ? ",reaction_label,reaction_evidence,resolved" : ""
        var data = Data(("sequence,anchor_s,source,kind,start_s,end_s,peak_s,label,track,reference,current,change,units,source_epoch,category,confirmation_s,recovery_s,origin,audio_source,recording_track,caption_role" + extra + "\r\n").utf8)
        for (index, match) in matches.enumerated() {
            for cue in match.cues {
                var columns = [
                    String(index + 1), number(match.anchor), quote(cue.kind.family), quote(cue.kind.rawValue),
                    number(cue.start), number(cue.end), number(cue.peakTime), quote(cue.label), cue.track.map(String.init) ?? "",
                    number(cue.reference), number(cue.current), number(cue.change), quote(cue.units),
                    cue.sourceEpoch.map(String.init) ?? "", cue.category?.rawValue ?? "",
                    number(cue.confirmation), number(cue.recovery), quote(cue.origin),
                    cue.audio?.rawValue ?? "", cue.recordingTrack.map(String.init) ?? "", cue.role?.rawValue ?? ""
                ]
                if includeReactions {
                    columns += [cue.reaction?.label.rawValue ?? "", cue.reaction?.evidence.rawValue ?? "",
                                cue.reaction.map { $0.resolved ? "true" : "false" } ?? ""]
                }
                data.append(contentsOf: (columns.joined(separator: ",") + "\r\n").utf8)
            }
        }
        return data
    }
}
