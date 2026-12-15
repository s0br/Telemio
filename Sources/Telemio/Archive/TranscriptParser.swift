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
            lines = parseCaptions(raw)
        default: throw Failure.invalid
        }
        guard !lines.isEmpty else { throw Failure.invalid }
        return lines
    }

    @inline(__always)
    private static func trimString(_ s: String) -> String {
        var copy = s
        let trimmed: String? = copy.withUTF8 { buf in
            let n = buf.count
            for i in 0..<n where buf[i] >= 0x80 { return nil }
            var lo = 0
            var hi = n
            while lo < hi {
                let b = buf[lo]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) { lo &+= 1 } else { break }
            }
            while hi > lo {
                let b = buf[hi &- 1]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) { hi &-= 1 } else { break }
            }
            if lo == 0 && hi == n { return s }
            if lo == hi { return "" }
            return String(decoding: buf[lo..<hi], as: UTF8.self)
        }
        return trimmed ?? s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @inline(__always)
    private static func trimHorizontalSpaces(_ s: Substring) -> Substring {
        var isASCII = true
        for b in s.utf8 where b >= 0x80 { isASCII = false; break }
        if !isASCII {
            return Substring(s.trimmingCharacters(in: .whitespaces))
        }
        let utf8 = s.utf8
        var lo = utf8.startIndex
        var hi = utf8.endIndex
        while lo < hi && (utf8[lo] == 0x20 || utf8[lo] == 0x09) { lo = utf8.index(after: lo) }
        while hi > lo {
            let p = utf8.index(before: hi)
            if utf8[p] == 0x20 || utf8[p] == 0x09 { hi = p } else { break }
        }
        return s[lo..<hi]
    }

    private static func line(start: Double, end: Double, speaker: String, text: String) -> TranscriptLine? {
        let text = trimString(text)
        guard !text.isEmpty, start.isFinite, end.isFinite, end > max(0, start) else { return nil }
        return TranscriptLine(start: max(0, start), end: end,
                              speaker: trimString(speaker), text: text)
    }

    /// Parse `MM:SS.mmm` or `HH:MM:SS,mmm` directly from ASCII digits without regex/array allocations.
    private static func seconds(_ token: Substring) -> Double? {
        let utf8 = token.utf8
        guard !utf8.isEmpty else { return nil }
        var isASCII = true
        for b in utf8 where b >= 0x80 { isASCII = false; break }
        if !isASCII {
            let fields = token.replacingOccurrences(of: ",", with: ".").components(separatedBy: ":")
            guard fields.count == 2 || fields.count == 3,
                  let minutes = Int(fields[fields.count - 2]), (0..<60).contains(minutes),
                  let seconds = Double(fields.last ?? ""), (0..<60).contains(seconds),
                  let hours = Int(fields.count == 3 ? fields[0] : "0"), hours >= 0 else { return nil }
            return Double(hours) * 3600 + Double(minutes) * 60 + seconds
        }
        var colon1: String.UTF8View.Index?
        var colon2: String.UTF8View.Index?
        var i = utf8.startIndex
        let end = utf8.endIndex
        while i < end {
            if utf8[i] == 0x3A { // ':'
                if colon1 == nil { colon1 = i }
                else if colon2 == nil { colon2 = i }
                else { return nil } // > 2 colons
            }
            i = utf8.index(after: i)
        }
        guard let c1 = colon1 else { return nil }

        @inline(__always)
        func parseNonNegInt(_ lo: String.UTF8View.Index, _ hi: String.UTF8View.Index) -> Int? {
            guard lo < hi else { return nil }
            var idx = lo
            if utf8[idx] == 0x2B { idx = utf8.index(after: idx) } // optional '+'
            guard idx < hi else { return nil }
            var val = 0
            while idx < hi {
                let b = utf8[idx]
                guard b >= 48 && b <= 57 else { return nil }
                let (mul, ov1) = val.multipliedReportingOverflow(by: 10)
                let (add, ov2) = mul.addingReportingOverflow(Int(b &- 48))
                if ov1 || ov2 { return nil }
                val = add
                idx = utf8.index(after: idx)
            }
            return val
        }

        let hours: Int
        let minutes: Int
        let secStart: String.UTF8View.Index
        if let c2 = colon2 {
            guard let h = parseNonNegInt(utf8.startIndex, c1),
                  let m = parseNonNegInt(utf8.index(after: c1), c2) else { return nil }
            hours = h
            minutes = m
            secStart = utf8.index(after: c2)
        } else {
            hours = 0
            guard let m = parseNonNegInt(utf8.startIndex, c1) else { return nil }
            minutes = m
            secStart = utf8.index(after: c1)
        }
        guard minutes >= 0 && minutes < 60 && hours >= 0 && secStart < end else { return nil }

        // Fast exact parser for common `SS`, `SS.mmm`, `SS,mmm` (fallback to Double for exponents/etc.)
        var idx = secStart
        var intPart = 0
        var hasDigits = false
        var simple = true
        while idx < end {
            let b = utf8[idx]
            if b >= 48 && b <= 57 {
                hasDigits = true
                if intPart < 1_000_000 { intPart = intPart &* 10 &+ Int(b &- 48) } else { simple = false; break }
                idx = utf8.index(after: idx)
            } else {
                break
            }
        }
        let secs: Double
        if simple && idx == end && hasDigits {
            secs = Double(intPart)
        } else if simple && idx < end && (utf8[idx] == 0x2E || utf8[idx] == 0x2C) {
            let fracStart = utf8.index(after: idx)
            var fIdx = fracStart
            var fracInt: Int64 = 0
            var fracDigits = 0
            var okFrac = true
            while fIdx < end {
                let b = utf8[fIdx]
                if b >= 48 && b <= 57 {
                    hasDigits = true
                    if fracDigits < 15 {
                        fracInt = fracInt &* 10 &+ Int64(b &- 48)
                        fracDigits &+= 1
                    } else {
                        okFrac = false
                        break
                    }
                    fIdx = utf8.index(after: fIdx)
                } else {
                    okFrac = false
                    break
                }
            }
            if okFrac && hasDigits && fracDigits <= 6 {
                let scale: Double
                switch fracDigits {
                case 0: scale = 1.0
                case 1: scale = 10.0
                case 2: scale = 100.0
                case 3: scale = 1000.0
                case 4: scale = 10000.0
                case 5: scale = 100000.0
                default: scale = 1000000.0
                }
                secs = Double(intPart) + Double(fracInt) / scale
            } else {
                let sToken = String(token[secStart..<end]).replacingOccurrences(of: ",", with: ".")
                guard let parsed = Double(sToken) else { return nil }
                secs = parsed
            }
        } else {
            let sToken = String(token[secStart..<end]).replacingOccurrences(of: ",", with: ".")
            guard let parsed = Double(sToken) else { return nil }
            secs = parsed
        }
        guard secs >= 0 && secs < 60 else { return nil }
        return Double(hours) * 3600 + Double(minutes) * 60 + secs
    }

    /// Exact UTF-8 equivalent of `replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)`.
    @inline(__always)
    private static func stripAngleTags(_ text: String) -> String {
        var copy = text
        let hasOpen: Bool = copy.withUTF8 { buf in
            for b in buf where b == 0x3C { return true }
            return false
        }
        guard hasOpen else { return text }
        return copy.withUTF8 { buf in
            let n = buf.count
            var out: [UInt8] = []
            out.reserveCapacity(n)
            var i = 0
            while i < n {
                if buf[i] == 0x3C { // '<'
                    var j = i &+ 1
                    while j < n && buf[j] != 0x3E { j &+= 1 }
                    if j < n {
                        if j > i &+ 1 {
                            // Matched `<[^>]+>`: drop i...j
                            i = j &+ 1
                            continue
                        } else {
                            // Literal `<>` does not match `<[^>]+>`
                            out.append(0x3C)
                            i &+= 1
                            continue
                        }
                    } else {
                        // No closing '>' — copy remainder verbatim
                        out.append(contentsOf: buf[i..<n])
                        break
                    }
                }
                out.append(buf[i])
                i &+= 1
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    @inline(__always)
    private static func firstWhitespaceToken(_ s: Substring) -> Substring? {
        let utf8 = s.utf8
        var isASCII = true
        for b in utf8 where b >= 0x80 { isASCII = false; break }
        if !isASCII {
            return s.split(whereSeparator: \.isWhitespace).first
        }
        var lo = utf8.startIndex
        let end = utf8.endIndex
        while lo < end && (utf8[lo] == 0x20 || (utf8[lo] >= 0x09 && utf8[lo] <= 0x0D)) {
            lo = utf8.index(after: lo)
        }
        guard lo < end else { return nil }
        var hi = lo
        while hi < end && !(utf8[hi] == 0x20 || (utf8[hi] >= 0x09 && utf8[hi] <= 0x0D)) {
            hi = utf8.index(after: hi)
        }
        return s[lo..<hi]
    }

    private enum ArrowMatch {
        case none
        case one(left: Substring, right: Substring)
        case multiple
    }

    @inline(__always)
    private static func findArrow(_ s: Substring) -> ArrowMatch {
        let utf8 = s.utf8
        var i = utf8.startIndex
        let end = utf8.endIndex
        var arrowStart: String.UTF8View.Index?
        var arrowEnd: String.UTF8View.Index?
        while i < end {
            if utf8[i] == 0x2D { // '-'
                let i1 = utf8.index(after: i)
                if i1 < end && utf8[i1] == 0x2D {
                    let i2 = utf8.index(after: i1)
                    if i2 < end && utf8[i2] == 0x3E { // '>'
                        if arrowStart != nil { return .multiple }
                        arrowStart = i
                        arrowEnd = utf8.index(after: i2)
                        i = arrowEnd!
                        continue
                    }
                }
            }
            i = utf8.index(after: i)
        }
        guard let aStart = arrowStart, let aEnd = arrowEnd else { return .none }
        return .one(left: s[..<aStart], right: s[aEnd...])
    }

    @inline(__always)
    private static func containsUTF8BOM(_ s: String) -> Bool {
        var copy = s
        return copy.withUTF8 { buf in
            let n = buf.count
            guard n >= 3 else { return false }
            let base = buf.baseAddress!
            var i = 0
            let limit = n &- 2
            while i < limit {
                if base[i] == 0xEF && base[i &+ 1] == 0xBB && base[i &+ 2] == 0xBF { return true }
                i &+= 1
            }
            return false
        }
    }

    @inline(__always)
    private static func extractSpeakerPrefix(_ text: inout String) -> String {
        var copy = text
        let utf8 = copy.utf8
        if utf8.starts(with: [0x3C, 0x76, 0x20]) { // "<v "
            if let close = utf8.firstIndex(of: 0x3E) { // '>'
                let start = utf8.index(utf8.startIndex, offsetBy: 3)
                let spk = String(copy[start..<close])
                text = String(copy[utf8.index(after: close)...])
                return spk
            }
        }
        // Check for `": "` within first 40 Characters (for pure ASCII, 1 byte == 1 Character)
        let asciiColon: Int = copy.withUTF8 { buf in
            let n = buf.count
            guard let base = buf.baseAddress else { return -2 }
            let scanLimit = min(n, 42)
            for i in 0..<scanLimit where base[i] >= 0x80 { return -1 }
            let maxColon = min(n &- 1, 41)
            if maxColon > 0 {
                var i = 0
                while i < maxColon {
                    if base[i] == 0x3A && base[i &+ 1] == 0x20 { return i }
                    i &+= 1
                }
            }
            return -2
        }
        if asciiColon >= 0 {
            let colonIdx = utf8.index(utf8.startIndex, offsetBy: asciiColon)
            let afterIdx = utf8.index(colonIdx, offsetBy: 2)
            let spk = String(copy[..<colonIdx])
            text = String(copy[afterIdx...])
            return spk
        }
        if asciiColon == -2 { return "" }
        if let colon = text.range(of: ": "), text.distance(from: text.startIndex, to: colon.lowerBound) <= 40 {
            let spk = String(text[..<colon.lowerBound])
            text.removeSubrange(..<colon.upperBound)
            return spk
        }
        return ""
    }

    private static func parseCaptions(_ raw: String) -> [TranscriptLine] {
        let cleaned = containsUTF8BOM(raw) ? raw.replacingOccurrences(of: "\u{feff}", with: "") : raw
        var result: [TranscriptLine] = []
        var block: [Substring] = []
        block.reserveCapacity(8)
        var isSorted = true
        var lastStart = -Double.infinity

        func processBlock() {
            guard let first = block.first else { return }
            defer { block.removeAll(keepingCapacity: true) }
            if first == "NOTE" || first.hasPrefix("NOTE ") { return }
            var arrowIdx = -1
            var splitTimes: (left: Substring, right: Substring)?
            for idx in 0..<block.count {
                switch findArrow(block[idx]) {
                case .one(let l, let r):
                    arrowIdx = idx
                    splitTimes = (l, r)
                case .multiple:
                    return
                case .none:
                    continue
                }
                break
            }
            guard arrowIdx >= 0, let times = splitTimes,
                  let a = firstWhitespaceToken(times.left),
                  let b = firstWhitespaceToken(times.right),
                  let start = seconds(a), let end = seconds(b) else { return }

            var text: String
            let textStartIdx = arrowIdx &+ 1
            if textStartIdx >= block.count {
                text = ""
            } else if textStartIdx == block.count &- 1 {
                text = String(block[textStartIdx])
            } else {
                var totalLen = block.count &- textStartIdx &- 1
                for k in textStartIdx..<block.count { totalLen &+= block[k].utf8.count }
                text = ""
                text.reserveCapacity(totalLen)
                for k in textStartIdx..<block.count {
                    if k > textStartIdx { text.append(" ") }
                    text.append(contentsOf: block[k])
                }
            }
            let speaker = extractSpeakerPrefix(&text)
            text = stripAngleTags(text)
            if let parsed = line(start: start, end: end, speaker: speaker, text: text) {
                if parsed.start < lastStart { isSorted = false }
                lastStart = parsed.start
                result.append(parsed)
            }
        }

        // Split lines on newlines matching `.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)`
        let utf8 = cleaned.utf8
        var allASCII = true
        for b in utf8 where b >= 0x80 { allASCII = false; break }
        if allASCII {
            var lineStart = utf8.startIndex
            var i = lineStart
            let end = utf8.endIndex
            while i < end {
                let b = utf8[i]
                if b == 0x0A || b == 0x0D {
                    let row = trimHorizontalSpaces(cleaned[lineStart..<i])
                    if row.isEmpty {
                        if !block.isEmpty { processBlock() }
                    } else {
                        block.append(row)
                    }
                    if b == 0x0D {
                        let next = utf8.index(after: i)
                        if next < end && utf8[next] == 0x0A {
                            i = utf8.index(after: next)
                        } else {
                            i = next
                        }
                    } else {
                        i = utf8.index(after: i)
                    }
                    lineStart = i
                } else {
                    i = utf8.index(after: i)
                }
            }
            if lineStart <= end {
                let row = trimHorizontalSpaces(cleaned[lineStart..<end])
                if row.isEmpty {
                    if !block.isEmpty { processBlock() }
                } else {
                    block.append(row)
                }
            }
        } else {
            for rawRow in cleaned.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                let row = trimHorizontalSpaces(rawRow)
                if row.isEmpty {
                    if !block.isEmpty { processBlock() }
                } else {
                    block.append(row)
                }
            }
        }
        if !block.isEmpty { processBlock() }
        if !isSorted { result.sort { $0.start < $1.start } }
        return result
    }
}
