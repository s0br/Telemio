import Vision

/// One reader per live session. Its output is an unverified draft for human review.
final class CaptionReader {
    private let request = VNRecognizeTextRequest()
    private var previous = ""
    private(set) var cleared = false

    init() {
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.012
        // Vision's origin is bottom left. Leave space for the meeting controls.
        request.regionOfInterest = CGRect(x: 0.04, y: 0.095, width: 0.92, height: 0.24)
    }

    func read(_ buffer: CVPixelBuffer) throws -> String? {
        try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([request])
        guard let observations = request.results else { cleared = false; return nil }
        let lines = observations.compactMap { observation -> Line? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return Line(text: candidate.string, box: observation.boundingBox, confidence: candidate.confidence)
        }
        // An unreadable observation is not evidence that the caption vanished.
        return draft(from: lines, blank: observations.isEmpty)
    }

    struct Line {
        let text: String
        let box: CGRect
        let confidence: Float
    }

    private static let controls = [
        "turn on captions", "turn off captions", "captions are", "caption settings",
        "present now", "raise hand", "lower hand", "leave call", "more options",
        "in call messages", "meeting details", "turn on microphone", "turn off microphone",
        "turn on camera", "turn off camera", "you are presenting", "stop sharing",
        "telemio", "talk time", "sales coach", "buyer signals", "suggested question",
        "brow height", "eye opening", "mouth opening", "no milestones yet"
    ]

    func draft(from lines: [Line], blank: Bool? = nil) -> String? {
        cleared = blank ?? lines.isEmpty
        if cleared {
            previous = ""
            return nil
        }
        // Skip short tile labels and peripheral UI. Keep at most the last two
        // adjacent lines in one column, without assigning the text to a speaker.
        let candidates = lines.filter { line in
            guard line.confidence >= 0.65, line.box.width >= 0.10,
                  line.text.contains(where: \.isLetter),
                  line.text.split(whereSeparator: \.isWhitespace).count >= 2 else { return false }
            let text = line.text.lowercased()
            return !Self.controls.contains(where: text.contains)
        }.sorted { $0.box.midY < $1.box.midY }
        guard let last = candidates.first else { return nil }
        var quote = last.text
        if let above = candidates.dropFirst().first {
            let gap = above.box.midY - last.box.midY
            let height = max(above.box.height, last.box.height)
            if above.text.split(whereSeparator: \.isWhitespace).count >= 3,
               gap > 0.5 * height, gap < 2 * height,
               abs(above.box.minX - last.box.minX) < 0.05 || abs(above.box.midX - last.box.midX) < 0.05 {
                quote = above.text + " " + quote
            }
        }
        let words = quote.split(whereSeparator: \.isWhitespace)
        guard words.count >= 3 else { return nil }
        let clean = words.joined(separator: " ")
        // OCR often changes a comma, a curly apostrophe or spacing on a
        // static caption. Compare normalized tokens, preserving the original draft.
        let key = words.map {
            String($0).lowercased()
                .replacingOccurrences(of: "’", with: "'")
                .trimmingCharacters(in: .punctuationCharacters)
        }.filter { !$0.isEmpty }.joined(separator: " ")
        guard !key.isEmpty else { return nil }
        guard previous != key, !previous.hasSuffix(" " + key) else { return nil }
        previous = key
        return clean
    }
}
