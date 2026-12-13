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
    let method = "Times in source seconds. Audio describes the mix. Pitch and level compare 300 ms medians to up to six preceding seconds. Quiet periods require measured level at or below −46 dBFS. Caption gaps do not establish silence. Track numbers are temporary. Nearby events do not identify a speaker or establish causation, agreement or emotion."

    init(_ matches: [CorrelationEngine.Match], query: CorrelationQuery) {
        self.matches = matches
        windowSeconds = query.seconds
        direction = query.direction.rawValue
        pitchThresholdPercent = query.pitch
        levelThresholdDB = query.level
        minimumIntervalSeconds = query.quiet
        ordered = query.ordered
        channels = query.required
        visualTrack = query.track
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    func csv() -> Data {
        func number(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "" }
            return String(format: "%.5f", value)
        }
        func quote(_ value: String) -> String {
            let prefix = value.first.map { "=+-@".contains($0) } == true ? "'" : ""
            return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var data = Data("sequence,anchor_s,source,kind,start_s,end_s,peak_s,label,track,reference,current,change,units\r\n".utf8)
        for (index, match) in matches.enumerated() {
            for cue in match.cues {
                let columns = [
                    String(index + 1), number(match.anchor), quote(cue.kind.family), quote(cue.kind.rawValue),
                    number(cue.start), number(cue.end), number(cue.peakTime), quote(cue.label), cue.track.map(String.init) ?? "",
                    number(cue.reference), number(cue.current), number(cue.change), quote(cue.units)
                ]
                data.append(contentsOf: (columns.joined(separator: ",") + "\r\n").utf8)
            }
        }
        return data
    }
}
