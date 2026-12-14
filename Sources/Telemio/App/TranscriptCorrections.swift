import Foundation

/// Apply one reviewed operation atomically. Split timestamps and both text
/// fragments are user-confirmed. Overlaps with unrelated speakers are legal.
enum TranscriptCorrection {
    case replace(Int, TranscriptLine)
    case split(Int, at: Double, first: String, second: String)
    case mergeWithNext(Int)
    case speakers(Set<Int>, String)

    enum Failure: String, LocalizedError {
        case unavailable = "That caption changed. Choose it again."
        case interval = "Enter finite seconds within the recording, with end after start."
        case empty = "Each caption needs text."
        case differentSpeakers = "Only consecutive turns with the same speaker can be merged."
        case split = "Place the split strictly between the start and end times."
        var errorDescription: String? { rawValue }
    }

    func applying(to cues: [TranscriptLine], duration: Double) throws -> [TranscriptLine] {
        var result = cues
        func cue(_ i: Int) throws -> TranscriptLine {
            guard cues.indices.contains(i) else { throw Failure.unavailable }
            return cues[i]
        }
        func text(_ value: String) throws -> String {
            let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { throw Failure.empty }
            return clean
        }
        switch self {
        case let .replace(index, new):
            let old = try cue(index)
            guard new.start.isFinite, new.end.isFinite, new.start >= 0, new.end > new.start,
                  duration <= 0 || new.end <= duration || new.end == old.end else { throw Failure.interval }
            result[index] = .init(start: new.start, end: new.end,
                                  speaker: new.speaker.trimmingCharacters(in: .whitespacesAndNewlines),
                                  text: try text(new.text))
        case let .split(index, time, first, second):
            let old = try cue(index)
            guard time.isFinite, old.start < time, time < old.end else { throw Failure.split }
            result[index] = .init(start: old.start, end: time, speaker: old.speaker, text: try text(first))
            result.insert(.init(start: time, end: old.end, speaker: old.speaker, text: try text(second)), at: index + 1)
        case let .mergeWithNext(index):
            let a = try cue(index), b = try cue(index + 1)
            guard a.speaker == b.speaker else { throw Failure.differentSpeakers }
            result[index] = .init(start: a.start, end: max(a.end, b.end), speaker: a.speaker,
                                  text: try text(a.text + " " + b.text))
            result.remove(at: index + 1)
        case let .speakers(indices, label):
            guard !indices.isEmpty else { throw Failure.unavailable }
            let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
            for index in indices {
                let old = try cue(index)
                result[index] = .init(start: old.start, end: old.end, speaker: name, text: old.text)
            }
        }
        return result.sorted { $0.start < $1.start }
    }
}

/// In-memory, source-scoped edits. A large transcript still gets one undo,
/// while small ones retain at most twenty steps and 20,000 prior cues.
struct TranscriptUndo {
    struct State {
        let lines: [TranscriptLine]
        let revised: Bool
        let me: String
        let sellers, buyers: Set<String>
    }
    private var history: [State] = []
    var isEmpty: Bool { history.isEmpty }
    mutating func record(_ state: State) {
        history.append(state)
        while history.count > 1 && (history.count > 20 || history.reduce(0, { $0 + $1.lines.count }) > 20_000) {
            history.removeFirst()
        }
    }
    mutating func undo() -> State? { history.popLast() }
}

struct TranscriptPreview {
    let revision: UUID
    let count: Int
    let data: Data
}

/// Only unassigned, nonoverlapping, sufficiently covered cues are proposed.
/// Use the same support thresholds as the Voice Lab. These group numbers are
/// temporary suggestions and are never copied into the speaker field.
struct TranscriptGroups: Sendable {
    let indices: [Int: [Int]]
    let badges: [Int: Int]
    let revision: UUID
    let samples: Int

    init(lines: [TranscriptLine], turns: [AcousticTurn], revision: UUID, samples: Int) {
        self.revision = revision
        self.samples = samples
        let labels = Dictionary(uniqueKeysWithValues: Set(turns.compactMap(\.cluster)).map { ($0, String($0)) })
        let proposed = AcousticTurns.propose(lines: lines, turns: turns, names: labels)
        var groups: [Int: [Int]] = [:], byCue: [Int: Int] = [:]
        for index in lines.indices where lines[index].speaker.isEmpty {
            guard let number = Int(proposed[index].speaker) else { continue }
            groups[number, default: []].append(index)
            byCue[index] = number
        }
        self.indices = groups
        self.badges = byCue
    }
}

extension Session {
    /// One reversible change covers a complete batch, including any explicit
    /// role edit. Untouched speakers keep their previously reviewed roles.
    @discardableResult
    func assignTranscriptBatch(_ indices: Set<Int>, name: String, role: MeetingRole?, revision: UUID) -> Bool {
        guard canEditTranscript, revision == transcriptRevision else {
            message = "The transcript changed. Review the selection again."
            return false
        }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count <= 80, clean.rangeOfCharacter(from: .controlCharacters) == nil,
              !clean.isEmpty || role == nil else {
            message = "Use a speaker name on one line, up to 80 characters."
            return false
        }
        do {
            let revised = try TranscriptCorrection.speakers(indices, clean).applying(to: lines, duration: duration)
            let edit = revised != lines
            guard edit || role.map({ self.role(of: clean) != $0 }) == true else { return true }
            let affected = Set(indices.map { lines[$0].speaker }).subtracting([""])
            let remaining = Set(revised.map(\.speaker))
            replaceTranscript(revised, resetRoles: false, manual: edit)
            for name in affected.subtracting(remaining) { assign(name, to: .unassigned) }
            if let role { assign(clean, to: role) }
            message = "Reviewed \(indices.count) turns. Undo restores names and roles."
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    /// Called only after checking the speech generation and selected audio ID.
    /// A second pass can recover missing words but never overwrite human edits.
    func mergeSpeechGaps(_ result: [TranscriptLine]) {
        guard canEditTranscript, mode == .recording else { return }
        let joined = LocalTranscriber.fillingGaps(in: lines, using: result, duration: duration)
        let count = joined.count - lines.count
        guard count > 0 else { message = "No new captions in uncovered intervals."; return }
        replaceTranscript(joined, resetRoles: false, manual: false)
        message = "Added \(count) unassigned captions. Previous words, names and roles were kept."
    }
}
