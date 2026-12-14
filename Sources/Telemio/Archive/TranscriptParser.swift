import Foundation

enum TranscriptParser {
    enum Failure: LocalizedError {
        case invalid, unsynced
        var errorDescription: String? {
            switch self {
            case .invalid: return "No usable captions. Choose a local SRT, WebVTT or Meetings transcript JSON file."
            case .unsynced: return "This transcript uses wall-clock time. Sync it to the recording in Meetings first."
            }
        }
    }

    struct Transcript: Codable {
        struct Segment: Codable {
            let s, e: Double
            let t: String
            let sp: String?
            let spk: Int?
            let q: String?
        }
        let timeBase: String?
        let segments: [Segment]

        func lines(shift: Double = 0) -> [TranscriptLine] {
            segments.compactMap { cue -> TranscriptLine? in
                guard cue.q == nil else { return nil }
                let speaker = cue.sp ?? cue.spk.map { "Speaker \($0)" } ?? ""
                return line(start: cue.s + shift, end: cue.e + shift, speaker: speaker, text: cue.t)
            }.sorted { $0.start < $1.start }
        }
    }

    static func export(_ lines: [TranscriptLine]) throws -> Data {
        let segments = lines.compactMap { cue -> Transcript.Segment? in
            guard let valid = line(start: cue.start, end: cue.end, speaker: cue.speaker, text: cue.text) else { return nil }
            return Transcript.Segment(s: valid.start, e: valid.end, t: valid.text,
                                      sp: valid.speaker.isEmpty ? nil : valid.speaker, spk: nil, q: nil)
        }
        guard !segments.isEmpty else { throw Failure.invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Transcript(timeBase: "media", segments: segments))
    }

    static func parse(_ url: URL) throws -> [TranscriptLine] {
        guard url.isFileURL else { throw Failure.invalid }
        let lines: [TranscriptLine]
        switch url.pathExtension.lowercased() {
        case "json":
            let data = try Data(contentsOf: url)
            guard let transcript = try? JSONDecoder().decode(Transcript.self, from: data) else { throw Failure.invalid }
            guard transcript.timeBase != "clock" else { throw Failure.unsynced }
            guard ["offset", "media"].contains(transcript.timeBase ?? "media") else { throw Failure.invalid }
            lines = transcript.lines()
        case "vtt", "srt":
            let raw = try String(contentsOf: url, encoding: .utf8)
            let rows = raw.replacingOccurrences(of: "\u{feff}", with: "")
                .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
            lines = captions(rows)
        default: throw Failure.invalid
        }
        guard !lines.isEmpty else { throw Failure.invalid }
        return lines
    }

    private static func line(start: Double, end: Double, speaker: String, text: String) -> TranscriptLine? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, start.isFinite, end.isFinite, end > max(0, start) else { return nil }
        return TranscriptLine(start: max(0, start), end: end,
                              speaker: speaker.trimmingCharacters(in: .whitespacesAndNewlines), text: text)
    }

    private static func seconds(_ token: Substring) -> Double? {
        let fields = token.replacingOccurrences(of: ",", with: ".").components(separatedBy: ":")
        guard fields.count == 2 || fields.count == 3,
              let minutes = Int(fields[fields.count - 2]), (0..<60).contains(minutes),
              let seconds = Double(fields.last ?? ""), (0..<60).contains(seconds),
              let hours = Int(fields.count == 3 ? fields[0] : "0"), hours >= 0 else { return nil }
        return Double(hours) * 3600 + Double(minutes) * 60 + seconds
    }

    private static func captions(_ rows: [String]) -> [TranscriptLine] {
        let blocks = rows.map { $0.trimmingCharacters(in: .whitespaces) }.split(whereSeparator: \.isEmpty)
        return blocks.compactMap { block -> TranscriptLine? in
            guard let first = block.first, first != "NOTE", !first.hasPrefix("NOTE "),
                  let i = block.firstIndex(where: { $0.contains("-->") }) else { return nil }
            let times = block[i].components(separatedBy: "-->")
            guard times.count == 2,
                  let a = times[0].split(whereSeparator: \.isWhitespace).first,
                  let b = times[1].split(whereSeparator: \.isWhitespace).first,
                  let start = seconds(a), let end = seconds(b) else { return nil }
            var text = block[(i + 1)...].joined(separator: " ")
            var speaker = ""
            if text.hasPrefix("<v "), let close = text.firstIndex(of: ">") {
                speaker = String(text[..<close].dropFirst(3))
                text.removeSubrange(...close)
            } else if let colon = text.range(of: ": "), text.distance(from: text.startIndex, to: colon.lowerBound) <= 40 {
                speaker = String(text[..<colon.lowerBound])
                text.removeSubrange(..<colon.upperBound)
            }
            text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            return line(start: start, end: end, speaker: speaker, text: text)
        }.sorted { $0.start < $1.start }
    }
}
