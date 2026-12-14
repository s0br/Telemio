import Foundation

/// An immutable text preview. No audio buffers, landmarks, spectral features,
/// unreviewed quotes or note fields are serialized into either model request.
struct AssistantSignals: Sendable {
    struct Row: Identifiable, Sendable {
        let id: Int
        let time, end: Double
        let text: String
    }
    let text: String
    let rows: [Row]

    init?(lines: [TranscriptLine], completeSelection: Bool, events: [MotionEvent],
          voice: [VoicePoint], milestones: [Milestone], through cutoff: Double, seconds: Int, live: Bool) {
        guard cutoff.isFinite, cutoff >= 0, seconds >= 0 else { return nil }
        let span = Double(seconds == 0 ? 300 : min(300, seconds))
        let lower = max(0, cutoff - span)
        // Omitting one line can manufacture a caption gap or misattribute a
        // goal marker. In a partial selection use only audio and movement.
        let eligible = completeSelection ? lines.filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= lower && $0.end >= $0.start && $0.end <= cutoff
        } : []
        let ends = Set(eligible.map(\.end))
        let context = CorrelationEngine.context(
            lines: eligible, events: events, voice: voice,
            milestones: milestones.filter { ends.contains($0.time) },
            through: cutoff, span: span, live: live
        )
        var preview = context.components(separatedBy: "\n")
        guard let header = preview.first, !header.isEmpty else { return nil }
        preview.removeFirst()
        var rows: [Row] = []
        for entry in preview.prefix(32) {
            // Only expose seek targets parsed from the local preview. Never
            // trust an arbitrary timestamp in the model's response.
            guard entry.hasPrefix("["), let divider = entry.firstIndex(of: "–"),
                  let time = Double(entry[entry.index(after: entry.startIndex)..<divider]),
                  let marker = entry.range(of: " s] ", range: divider..<entry.endIndex),
                  let end = Double(entry[entry.index(after: divider)..<marker.lowerBound]),
                  time.isFinite, end.isFinite, time >= lower - 0.001, end >= time,
                  end <= cutoff + 0.001 else { continue }
            let id = rows.count + 1
            rows.append(Row(id: id, time: min(max(time, lower), cutoff), end: min(max(end, lower), cutoff), text: "[S\(id)] " + entry))
        }
        guard !rows.isEmpty else { return nil }
        let text = ([header] + rows.map(\.text)).joined(separator: "\n")
        guard text.utf8.count <= 16_384 else { return nil }
        self.text = text
        self.rows = rows
    }

    func citations(_ answer: String) -> [Row] {
        rows.filter { answer.contains("[S\($0.id)]") }
    }
}
