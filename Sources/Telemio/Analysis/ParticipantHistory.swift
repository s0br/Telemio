import Foundation

/// Source-time index for the inspector. A single ordered writer feeds this
/// alongside the frame store. A scrub reads only one track's display values,
/// without paging in face meshes or retaining any media.
final class ParticipantHistory: @unchecked Sendable {
    // 16 bytes including exact PTS. Half precision is for the graph only.
    // Keep the calibrated values and box positions mutually exclusive.
    fileprivate struct Sample: Sendable {
        let time: Double
        let a, b, c: Float16
        let boxOnly, startsRun: Bool

        init(_ face: FaceSample, time: Double, startsRun: Bool) {
            self.time = time
            self.startsRun = startsRun
            boxOnly = HUDSignal.boxOnly(face)
            if boxOnly {
                a = Float16(HUDSignal.centerX.value(face) ?? .nan)
                b = Float16(HUDSignal.width.value(face) ?? .nan)
                c = .nan
            } else if face.hasLandmarks {
                a = Float16(HUDMetric.brow.value(face) ?? .nan)
                b = Float16(HUDMetric.eye.value(face) ?? .nan)
                c = Float16(HUDMetric.mouth.value(face) ?? .nan)
            } else {
                a = .nan
                b = .nan
                c = .nan
            }
        }

        func value(_ signal: HUDSignal) -> Double? {
            let value: Float16
            switch (boxOnly, signal) {
            case (false, .calibrated(.brow)), (true, .centerX): value = a
            case (false, .calibrated(.eye)), (true, .width): value = b
            case (false, .calibrated(.mouth)): value = c
            default: return nil
            }
            return value.isFinite ? Double(value) : nil
        }
    }

    struct Window: Sendable {
        let start, end: Double
        let events: [MotionEvent]
        let limited: Bool
        fileprivate let samples: [Sample]
        var isEmpty: Bool { samples.isEmpty }
        fileprivate let columns: Int

        func segments(for metric: HUDMetric) -> [[CGPoint]] {
            segments(for: .calibrated(metric))
        }

        /// Ordered extrema per horizontal pixel preserve short movements. Never
        /// interpolate through a gap or synthesize a sample at a bin boundary.
        func segments(for signal: HUDSignal) -> [[CGPoint]] {
            guard end > start, !samples.isEmpty else { return [] }
            var paths: [[CGPoint]] = []
            var line: [CGPoint] = []
            var bucket = -1
            var low = CGPoint.zero, high = CGPoint.zero, last = CGPoint.zero
            func emit(_ point: CGPoint) {
                if line.last?.x != point.x { line.append(point) }
            }
            func flush() {
                guard bucket >= 0 else { return }
                if low.x <= high.x { emit(low); emit(high) }
                else { emit(high); emit(low) }
                bucket = -1
            }
            func finish() {
                guard !line.isEmpty else { return }
                flush()
                emit(last)
                paths.append(line)
                line = []
            }
            for sample in samples {
                if sample.startsRun { finish() }
                guard let value = sample.value(signal) else { finish(); continue }
                let point = CGPoint(x: sample.time, y: value)
                let x = min(columns - 1, Int((sample.time - start) / (end - start) * Double(columns)))
                if line.isEmpty { line.append(point) }
                if bucket != x {
                    flush()
                    bucket = x
                    low = point
                    high = point
                } else {
                    if value < low.y { low = point }
                    if value > high.y { high = point }
                }
                last = point
            }
            finish()
            return paths
        }
    }

    /// Bound per-page cost independently of track churn or meeting length.
    /// A live page is exactly one frame so expiry releases every old sample.
    private final class Page {
        let start, scene: Double
        let epoch: UInt64
        var end: Double
        var frames = 0, count = 0
        var tracks: [Int: [Sample]] = [:]
        var events: [MotionEvent] = []
        var lostEvents = false

        init(_ frame: AnalysisFrame, scene: Double) {
            start = frame.time
            end = frame.time
            epoch = frame.sourceEpoch ?? 0
            self.scene = scene
        }
    }

    private let lock = NSLock()
    private let live: Bool
    private let pageLimit: Int
    private var pages: [Page] = []
    private var visible = Set<Int>()
    private var discardedThrough = -Double.infinity
    private var closed = false

    init(live: Bool = false, pageLimit: Int? = nil) {
        self.live = live
        self.pageLimit = max(1, pageLimit ?? (live ? 2048 : 512))
    }

    func close() {
        lock.withLock {
            closed = true
            pages = []
            visible = []
            discardedThrough = -.infinity
        }
    }

    /// The lock protects pages, ordering, and close against a late analysis
    /// batch. A seek only changes the read cursor. Older writes are ignored.
    func append(_ frames: [AnalysisFrame], cuts: [Double] = [], events: [MotionEvent] = []) {
        let cutTimes = Set(cuts)
        lock.withLock {
            guard !closed else { return }
            let previousEnd = pages.last?.end ?? -.infinity
            for frame in frames where frame.time.isFinite && frame.time >= 0 {
                let previous = pages.last
                let time = frame.time
                guard time > (previous?.end ?? -.infinity) else { continue }
                let cut = previous?.epoch != (frame.sourceEpoch ?? 0) || cutTimes.contains(time)
                let page: Page
                if let previous, !live, !cut, previous.frames < 256,
                   previous.count + frame.faces.count <= 1536, previous.tracks.count < 64 {
                    page = previous
                } else {
                    page = Page(frame, scene: cut ? time : (previous?.scene ?? time))
                    pages.append(page)
                }
                let gap = cut || time - (previous?.end ?? time) > 0.3
                var present = Set<Int>()
                for face in frame.faces.prefix(32) where face.id > 0 && present.insert(face.id).inserted {
                    let sample = Sample(face, time: time, startsRun: gap || !visible.contains(face.id))
                    page.tracks[face.id, default: []].append(sample)
                    page.count += 1
                }
                visible = present
                page.end = time
                page.frames += 1

                var retire = max(0, pages.count - pageLimit)
                if live {
                    while retire < pages.count && pages[retire].end < time - 30 { retire += 1 }
                }
                if retire > 0 {
                    discardedThrough = pages[retire - 1].end
                    pages.removeFirst(retire)
                }
            }
            guard let end = pages.last?.end, end > previousEnd else { return }
            for event in events where event.confirmation > previousEnd {
                index(event, through: end)
            }
        }
    }

    /// The optional second recording pass reuses the original source epoch
    /// and track IDs. Replacing or disabling the pass leaves facial cues intact.
    func replacePostureEvents(_ events: [MotionEvent]) {
        lock.withLock {
            guard !closed, !live, let end = pages.last?.end else { return }
            for page in pages {
                page.events.removeAll { $0.modality == .posture }
                if page.events.count < 256 { page.lostEvents = false }
            }
            for event in events where event.modality == .posture {
                index(event, through: end)
            }
        }
    }

    private func index(_ event: MotionEvent, through end: Double) {
        guard event.isConfirmed(through: end), event.start > discardedThrough else { return }
        // Expire live cues with their onset, even if confirmation came later.
        let i = firstPage(at: live ? event.start : event.confirmation)
        guard pages.indices.contains(i) else { return }
        let page = pages[i]
        guard event.sourceEpoch == page.epoch, event.start >= page.scene else { return }
        guard page.events.count < 256 else { page.lostEvents = true; return }
        page.events.append(event)
    }

    private func firstPage(at time: Double) -> Int {
        var low = 0, high = pages.count
        while low < high {
            let mid = low + (high - low) / 2
            if pages[mid].end < time { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    /// Pass a viewport's upper edge as time and its playhead as anchor.
    /// Anchor resolves any track-id reuse across cuts. An empty interval in
    /// front of the playhead keeps earlier observations inspectable.
    func window(track: Int, at time: Double, seconds: Double = 30,
                columns: Int = 300, anchor: Double? = nil) -> Window {
        let end = time.isFinite ? max(0, time) : 0
        let start = seconds.isFinite && seconds > 0 ? max(0, end - seconds) : end
        let position = anchor ?? end
        let pivot = position.isFinite ? min(end, max(start, position)) : end
        let columns = min(4096, max(1, columns))
        return lock.withLock {
            var samples = [Sample]()
            var cues = [MotionEvent]()
            var scene: Double?
            var limited = start <= discardedThrough
            if track > 0, end > start, !closed {
                let first = firstPage(at: start)
                for page in pages[first...] {
                    guard page.start <= end else { break }
                    guard let rows = page.tracks[track], let head = rows.first,
                          head.time <= end, let tail = rows.last, tail.time >= start else { continue }
                    if scene != nil && head.time > pivot { break }
                    scene = page.scene
                }
                if let scene {
                    for page in pages[first...] {
                        guard page.start <= end, page.scene <= scene else { break }
                        guard page.scene == scene else { continue }
                        if let rows = page.tracks[track] {
                            for row in rows where row.time >= start && row.time <= end { samples.append(row) }
                        }
                        if page.lostEvents { limited = true }
                        for event in page.events where event.track == track && event.start >= start &&
                            event.isConfirmed(through: end) { cues.append(event) }
                    }
                }
            }
            cues.sort { $0.start < $1.start }
            return Window(start: start, end: end, events: cues, limited: limited,
                          samples: samples, columns: columns)
        }
    }
}

// The export path does not change the cost or precision of append/window.
// A snapshot copies page references under the lock. All bucketing and disk
// work runs after release. Live samples never enter a persistence snapshot.
extension ParticipantHistory {
    struct ArchiveChunk: Sendable {
        let track: Int
        let scene: Double
        fileprivate let rows: [Sample]
        var start: Double { rows.first?.time ?? 0 }
        var finish: Double { rows.last?.time ?? 0 }

        /// Each bin retains original timestamps for first, last, min and max
        /// on all channels. Changes in validity or a missing face split a run,
        /// including when the gap is shorter than the current bucket.
        func encoded(strideMS: Int) throws -> Data {
            var data = Data()
            var first = 0
            while first < rows.count {
                let row = rows[first]
                let bin = floor(row.time * 1000 / Double(strideMS))
                var minA = first, minB = first, minC = first
                var maxA = first, maxB = first, maxC = first
                var i = first + 1
                while i < rows.count {
                    let next = rows[i]
                    guard !next.startsRun, row.boxOnly == next.boxOnly,
                          row.a.isFinite == next.a.isFinite, row.b.isFinite == next.b.isFinite,
                          row.c.isFinite == next.c.isFinite, floor(next.time * 1000 / Double(strideMS)) == bin
                    else { break }
                    if next.a < rows[minA].a { minA = i }
                    if next.b < rows[minB].b { minB = i }
                    if next.c < rows[minC].c { minC = i }
                    if next.a > rows[maxA].a { maxA = i }
                    if next.b > rows[maxB].b { maxB = i }
                    if next.c > rows[maxC].c { maxC = i }
                    i += 1
                }
                let keep = [first, minA, minB, minC, maxA, maxB, maxC, i - 1].sorted()
                var last = -1
                for j in keep where j != last {
                    rows[j].encode(into: &data)
                    last = j
                }
                first = i
            }
            return try (data as NSData).compressed(using: .lzfse) as Data
        }

        static func decode(_ bytes: Data, track: Int, scene: Double, start: Double, finish: Double) throws -> Self {
            let data = try (bytes as NSData).decompressed(using: .lzfse) as Data
            guard !data.isEmpty, data.count <= 256 * 15, data.count % 15 == 0 else { throw HistoryFailure.invalid }
            var rows: [Sample] = []
            for index in stride(from: 0, to: data.count, by: 15) {
                let row = Sample(data: data, at: index)
                guard row.time.isFinite, row.time >= 0, row.time > (rows.last?.time ?? -.infinity)
                else { throw HistoryFailure.invalid }
                rows.append(row)
            }
            guard rows.first?.time == start, rows.last?.time == finish else { throw HistoryFailure.invalid }
            return Self(track: track, scene: scene, rows: rows)
        }
    }

    func archiveChunks() -> [ArchiveChunk] {
        let snapshot: [ArchiveChunk] = lock.withLock {
            guard !closed, !live else { return [] }
            return pages.flatMap { page in
                page.tracks.map { ArchiveChunk(track: $0.key, scene: page.scene, rows: $0.value) }
            }
        }
        var chunks = [ArchiveChunk]()
        for chunk in snapshot {
            guard chunk.finish - chunk.start > 76 else {
                chunks.append(chunk)
                continue
            }
            // Sparse frame times and long absences can stretch one page
            // over many minutes. Bound the indexed lookback independently.
            var first = 0
            for i in chunk.rows.indices where chunk.rows[i].time - chunk.rows[first].time > 76 {
                chunks.append(ArchiveChunk(track: chunk.track, scene: chunk.scene, rows: Array(chunk.rows[first..<i])))
                first = i
            }
            chunks.append(ArchiveChunk(track: chunk.track, scene: chunk.scene, rows: Array(chunk.rows[first...])))
        }
        return chunks
    }

    static func archivedWindow(_ chunks: [ArchiveChunk], start: Double, end: Double, columns: Int,
                               anchor: Double?) -> Window {
        let pivot = min(end, max(start, anchor ?? end))
        let scene = chunks.last(where: { $0.start <= pivot })?.scene ?? chunks.first?.scene
        var rows: [Sample] = []
        for chunk in chunks where chunk.scene == scene {
            rows.append(contentsOf: chunk.rows.filter { $0.time >= start && $0.time <= end })
        }
        // A cached preview is always marked limited. It never becomes the
        // source of truth for newly detected events or speaker attribution.
        return Window(start: start, end: end, events: [], limited: true, samples: rows, columns: columns)
    }
}

fileprivate extension ParticipantHistory.Sample {
    func encode(into bytes: inout Data) {
        withUnsafeBytes(of: time.bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
        for value in [a,b,c] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
        }
        bytes.append((boxOnly ? 1 : 0) | (startsRun ? 2 : 0))
    }

    init(data: Data, at base: Int) {
        func read<T: FixedWidthInteger>(_ offset: Int) -> T {
            var value: T = 0
            _ = withUnsafeMutableBytes(of: &value) { data.copyBytes(to: $0, from: offset ..< offset + $0.count) }
            return T(littleEndian: value)
        }
        time = Double(bitPattern: read(base))
        a = Float16(bitPattern: read(base+8))
        b = Float16(bitPattern: read(base+10))
        c = Float16(bitPattern: read(base+12))
        boxOnly = data[base+14] & 1 == 1
        startsRun = data[base+14] & 2 == 2
    }
}
