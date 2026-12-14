import Darwin
import Foundation

/// A single ordered writer (the video reader) and concurrent playback / pose readers.
/// Byte ranges in the anonymous file are reused FIFO. The PTS index survives geometry
/// eviction, so a missing measurement never changes which video frame we step to.
final class RecordedFrameStore: @unchecked Sendable {
    private struct Page {
        let offset: Int
        let size: Int
    }

    private let lock = NSLock()
    private let pageSize: Int
    private let cacheLimit: Int
    private let byteLimit: Int
    private let frameLimit: Int
    private var times = [Double]()
    private var cuts = [Bool]()
    private var pages = [Page]()
    private var firstPage = 0
    private var tail = [AnalysisFrame]()
    private var cache: [Int: [AnalysisFrame]] = [:]
    private var recency = [Int]()
    private var file: UnsafeMutablePointer<FILE>?
    private var writeOffset = 0
    private var highWater = 0
    private var unavailable = false
    private var truncated = false
    private var closed = false

    init(pageSize: Int = 32, cacheLimit: Int = 16, byteLimit: Int = 512 << 20,
         frameLimit: Int = 2_000_000) {
        self.pageSize = max(1, pageSize)
        self.cacheLimit = max(1, cacheLimit)
        self.byteLimit = max(0, byteLimit)
        self.frameLimit = max(0, frameLimit)
    }

    deinit { close() }

    var count: Int { lock.withLock { times.count } }
    var residentCount: Int { lock.withLock { cache.values.reduce(tail.count) { $0 + $1.count } } }
    var bytes: Int { lock.withLock { highWater } }
    var indexTruncated: Bool { lock.withLock { truncated } }
    var limited: Bool { lock.withLock { unavailable || truncated || firstPage > 0 } }

    func close() {
        lock.withLock {
            closed = true
            if let file { fclose(file) }
            file = nil
            times = []
            cuts = []
            pages = []
            cache = [:]
            recency = []
            tail = []
            highWater = 0
        }
    }

    // tmpfile unlinks the directory entry before returning. Verify that invariant
    // before writing anything. There is no pathname to back up or clean after a crash.
    private func openFile() -> UnsafeMutablePointer<FILE>? {
        guard let output = tmpfile() else { return nil }
        let fd = fileno(output)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_nlink == 0,
              fchmod(fd, S_IRUSR | S_IWUSR) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            fclose(output)
            return nil
        }
        return output
    }

    /// Called under the lock, after serialization on the writer. On I/O failure
    /// retain a bounded in-memory working set and keep indexing real timestamps.
    private func store(_ data: Data?) -> Page {
        let absent = Page(offset: 0, size: 0)
        guard let data, !data.isEmpty, data.count <= byteLimit else {
            unavailable = true
            return absent
        }
        if file == nil { file = openFile() }
        guard let file else { unavailable = true; return absent }
        if data.count > byteLimit - writeOffset {
            // A large page can force a second wrap while a suffix of the
            // previous lap still exists. Retire that suffix first so nothing
            // can hide an overwritten range at offset zero.
            while firstPage < pages.count {
                let old = pages[firstPage]
                if old.size > 0 && old.offset < writeOffset { break }
                firstPage += 1
            }
            writeOffset = 0
        }
        let end = writeOffset + data.count
        while firstPage < pages.count {
            let old = pages[firstPage]
            if old.size > 0 && (old.offset >= end || old.offset + old.size <= writeOffset) { break }
            firstPage += 1
        }
        let written = data.withUnsafeBytes {
            pwrite(fileno(file), $0.baseAddress, $0.count, off_t(writeOffset))
        }
        highWater = max(highWater, writeOffset + max(0, written))
        guard written == data.count else { unavailable = true; return absent }
        let page = Page(offset: writeOffset, size: data.count)
        writeOffset = end
        return page
    }

    private func remember(_ frames: [AnalysisFrame], at page: Int) {
        cache[page] = frames
        recency.removeAll { $0 == page }
        recency.append(page)
        if recency.count > cacheLimit { cache[recency.removeFirst()] = nil }
    }

    func append(_ frames: [AnalysisFrame], cuts cutTimes: [Double] = []) {
        let sceneChanges = Set(cutTimes)
        var encoder: PropertyListEncoder?
        for frame in frames where frame.time.isFinite && frame.time >= 0 {
            let full: [AnalysisFrame]? = lock.withLock {
                guard !closed, times.last.map({ frame.time > $0 }) ?? true else { return nil }
                guard times.count < frameLimit else { truncated = true; return nil }
                times.append(frame.time)
                cuts.append(sceneChanges.contains(frame.time))
                tail.append(frame)
                return tail.count == pageSize ? tail : nil
            }
            guard let full else { continue }
            let activeEncoder: PropertyListEncoder
            if let existing = encoder {
                activeEncoder = existing
            } else {
                let created = PropertyListEncoder()
                created.outputFormat = .binary
                created.userInfo[.replayGeometry] = true
                encoder = created
                activeEncoder = created
            }
            let data: Data? = autoreleasepool {
                guard let raw = try? activeEncoder.encode(full) else { return nil }
                return try? (raw as NSData).compressed(using: .lzfse) as Data
            }
            lock.withLock {
                guard !closed else { return }
                remember(full, at: pages.count)
                let page = store(data)
                pages.append(page)
                tail = []
            }
        }
    }

    private func read(_ index: Int) -> [AnalysisFrame]? {
        var data: Data?
        var expectedPTS: Double?
        let hit: [AnalysisFrame]? = lock.withLock {
            guard !closed else { return nil }
            if index == pages.count { return tail }
            if let frames = cache[index] {
                remember(frames, at: index)
                return frames
            }
            guard index >= firstPage, pages.indices.contains(index), let file else { return nil }
            let page = pages[index]
            expectedPTS = times[index * pageSize]
            guard page.size > 0 else { return nil }
            var raw = Data(count: page.size)
            let n = raw.withUnsafeMutableBytes {
                pread(fileno(file), $0.baseAddress, $0.count, off_t(page.offset))
            }
            if n == page.size { data = raw } else { unavailable = true }
            return nil
        }
        if let hit { return hit }
        guard let data else { return nil }
        let decoder = PropertyListDecoder()
        decoder.userInfo[.replayGeometry] = true
        guard let raw = try? (data as NSData).decompressed(using: .lzfse) as Data,
              let frames = try? decoder.decode([AnalysisFrame].self, from: raw),
              frames.count == pageSize, frames.first?.time == expectedPTS else {
            lock.withLock { unavailable = true }
            return nil
        }
        lock.withLock { if !closed { remember(frames, at: index) } }
        return frames
    }

    private func upperBound(_ time: Double) -> Int {
        var low = 0, high = times.count
        while low < high {
            let middle = low + (high - low) / 2
            if times[middle] <= time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func pastEnd(at time: Double) -> Int { lock.withLock { upperBound(time) } }

    func timestamp(_ index: Int) -> Double? {
        lock.withLock { times.indices.contains(index) ? times[index] : nil }
    }

    func exact(at time: Double) -> (frame: AnalysisFrame, cut: Bool)? {
        let entry: (Int, Bool)? = lock.withLock {
            let index = upperBound(time) - 1
            guard times.indices.contains(index), times[index] == time else { return nil }
            return (index, cuts[index])
        }
        guard let (index, cut) = entry, let page = read(index / pageSize) else { return nil }
        return (page[index % pageSize], cut)
    }

    /// Walk backwards and stop at the first unavailable page. Never fill a
    /// missing current sample with a plausible-looking older observation.
    func nearby(at time: Double, seconds: Double = 3, maxFrames: Int = 512, maxAge: Double = 0.35) -> [AnalysisFrame] {
        guard time.isFinite, seconds > 0, maxFrames > 0 else { return [] }
        let range: Range<Int> = lock.withLock {
            let end = upperBound(time)
            guard end > 0, time - times[end - 1] < maxAge,
                  !truncated || time <= times[end - 1] || end < times.count else { return 0..<0 }
            return max(upperBound(time - seconds), end - maxFrames)..<end
        }
        guard !range.isEmpty else { return [] }
        var chunks: [ArraySlice<AnalysisFrame>] = []
        var end = range.upperBound
        while end > range.lowerBound {
            let page = (end - 1) / pageSize
            let offset = page * pageSize
            let start = max(offset, range.lowerBound)
            guard let frames = read(page), end - offset <= frames.count else { break }
            chunks.append(frames[(start - offset)..<(end - offset)])
            end = start
        }
        return chunks.reversed().flatMap { $0 }
    }
}
