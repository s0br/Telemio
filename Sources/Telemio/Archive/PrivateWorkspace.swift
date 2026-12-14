import Darwin
import Foundation

/// A private directory with a single known payload. The owner holds a kernel
/// lock for its entire lifetime. Process termination releases the lock even
/// when cancellation handlers and deinitializers do not run.
final class PrivateWorkspace: Sendable {
    enum Payload: String, CaseIterable, Sendable {
        case pcm = "audio.mov", mp4 = "meeting.mp4", mov = "meeting.mov", m4v = "meeting.m4v"
        case conversion = "movie.mp4", archive = "pending.json"
    }

    private static let prefix = ".Telemio-work-"
    private static let marker = ".lease"
    let directory: URL
    let file: URL
    private let lease: FileHandle
    private let lock = NSLock()

    init(_ payload: Payload, in parent: URL = .temporaryDirectory) throws {
        let name = Self.prefix + UUID().uuidString
        let folder = parent.appending(path: name, directoryHint: .isDirectory)
        guard parent.isFileURL, mkdir(folder.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let marker = folder.appending(path: Self.marker)
        do {
            let fd = open(marker.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard flock(fd, LOCK_EX | LOCK_NB) == 0, lstat(folder.path, &info) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            try handle.write(contentsOf: Self.signature(name, info, payload))
            directory = folder
            file = folder.appending(path: payload.rawValue)
            lease = handle
        } catch {
            _ = unlink(marker.path)
            _ = rmdir(folder.path)
            throw error
        }
    }

    private static func signature(_ name: String, _ info: stat, _ payload: Payload) -> Data {
        Data("Telemio-v1\n\(name)\n\(info.st_dev):\(info.st_ino)\n\(payload.rawValue)\n".utf8)
    }

    func finish() {
        lock.withLock {
            try? lease.close()
            Self.discardIfAbandoned(directory)
        }
    }

    deinit { finish() }

    static func recover() {
        sweep(in: .temporaryDirectory)
        for name in ["Telemio", "LieToMe"] {
            sweep(in: URL.applicationSupportDirectory.appending(path: name))
        }
    }

    /// Never crawl arbitrary directories. A conversion folder is checked
    /// only when the user explicitly selects it as an output location.
    static func sweep(in parent: URL) {
        var info = stat()
        guard parent.isFileURL, lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return }
        for name in names where name.hasPrefix(prefix) {
            let suffix = String(name.dropFirst(prefix.count))
            guard UUID(uuidString: suffix)?.uuidString == suffix else { continue }
            discardIfAbandoned(parent.appending(path: name, directoryHint: .isDirectory))
        }
    }

    private static func discardIfAbandoned(_ folder: URL) {
        let dir = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { return }
        let fd = openat(dir, marker, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var tag = stat()
        guard fstat(fd, &tag) == 0, tag.st_mode & S_IFMT == S_IFREG,
              tag.st_uid == geteuid(), tag.st_mode & 0o777 == 0o600, tag.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0,
              let bytes = try? handle.read(upToCount: 256),
              let payload = Payload.allCases.first(where: { signature(folder.lastPathComponent, info, $0) == bytes }),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              Set(names).isSubset(of: [marker, payload.rawValue]) else { return }

        // Use descriptor-relative operations and never remove recursively.
        // Unexpected children, links or foreign ownership leave the folder intact.
        if names.contains(payload.rawValue) {
            var data = stat()
            guard fstatat(dir, payload.rawValue, &data, AT_SYMLINK_NOFOLLOW) == 0,
                  data.st_mode & S_IFMT == S_IFREG, data.st_uid == geteuid(), data.st_nlink == 1,
                  unlinkat(dir, payload.rawValue, 0) == 0 else { return }
        }
        var current = stat()
        guard lstat(folder.path, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
              unlinkat(dir, marker, 0) == 0 else { return }
        _ = rmdir(folder.path)
    }
}

/// A failed or partial stage must leave the last readable archive untouched.
enum PrivateArchive {
    static func write(_ data: Data, to destination: URL,
                      stage: @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .withoutOverwriting) }) throws {
        var prior = stat()
        let expected: SourceIdentity.Stamp?
        if lstat(destination.path, &prior) == 0 {
            guard prior.st_mode & S_IFMT == S_IFREG, prior.st_uid == geteuid(), prior.st_nlink == 1 else {
                throw CocoaError(.fileWriteNoPermission)
            }
            expected = try SourceIdentity.Stamp(destination)
        } else {
            guard errno == ENOENT else { throw CocoaError(.fileWriteNoPermission) }
            expected = nil
        }
        let scratch = try PrivateWorkspace(.archive, in: destination.deletingLastPathComponent())
        defer { scratch.finish() }
        try stage(data, scratch.file)
        let fd = open(scratch.file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_size == data.count, fchmod(fd, 0o600) == 0,
              try file.readToEnd() == data, fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
        if let expected {
            guard try SourceIdentity.Stamp(destination) == expected else { throw SourceIdentity.Failure.unavailable }
            guard rename(scratch.file.path, destination.path) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        } else {
            guard renamex_np(scratch.file.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                throw CocoaError(.fileWriteFileExists)
            }
        }
    }
}

extension PrivateArchive {
    /// A dangling symlink, foreign owner or truncated file is a failure, not
    /// an empty archive that the next save can silently replace.
    static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw HistoryFailure.invalid }
        guard lstat(url.deletingLastPathComponent().path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw HistoryFailure.invalid
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw HistoryFailure.invalid }
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw HistoryFailure.invalid
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw HistoryFailure.invalid
        }
        return true
    }

    static func read(_ url: URL, maxBytes: Int) throws -> Data? {
        guard try exists(url) else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw HistoryFailure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let initial = try SourceIdentity.Stamp(descriptor: fd)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_nlink == 1, info.st_uid == geteuid(),
              initial.bytes > 0, initial.bytes <= UInt64(maxBytes) else { throw HistoryFailure.invalid }
        var bytes = Data()
        while bytes.count < Int(initial.bytes) {
            guard let chunk = try handle.read(upToCount: min(1 << 20, Int(initial.bytes) - bytes.count)), !chunk.isEmpty
            else { throw HistoryFailure.invalid }
            bytes.append(chunk)
        }
        guard try SourceIdentity.Stamp(url) == initial else { throw HistoryFailure.invalid }
        return bytes
    }
}
