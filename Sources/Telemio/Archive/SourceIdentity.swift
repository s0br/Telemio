import Darwin
import Foundation
import CryptoKit

/// IDs contain no path. Identical local bytes share a review. A Meetings review
/// also requires the same loopback service and meeting ID, even for identical media.
enum SourceIdentity {
    enum Failure: LocalizedError {
        case changed, service, collision, unavailable
        var errorDescription: String? {
            switch self {
            case .changed: return "The recording differs from the saved review. Choose the original media."
            case .service: return "Open the original local Meetings service before reopening this review."
            case .collision: return "The open recording already has a review. Neither review was changed."
            case .unavailable: return "The source or review is unavailable. Refresh and try again."
            }
        }
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validRemote(_ id: String) -> Bool {
        id.utf8.count <= 256 && id.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9_.-]*\z"#, options: .regularExpression) != nil
    }

    static func meetingsScope(_ endpoint: URL, id: String) throws -> String {
        guard let scheme = endpoint.scheme, let host = endpoint.host, validRemote(id) else { throw Failure.service }
        let port = endpoint.port ?? (scheme == "https" ? 443 : 80)
        return "meetings:v2:" + digest("\(scheme)://\(host):\(port)") + ":" + id
    }

    static func remoteID(_ source: String) -> String? {
        let fields = source.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 5, fields[0] == "meetings", fields[1] == "v2",
              fields[2].count == 64, fields[2].allSatisfy(\.isHexDigit), validRemote(String(fields[3])),
              fields[4].count == 64, fields[4].allSatisfy(\.isHexDigit) else { return nil }
        return String(fields[3])
    }

    static func canLink(_ old: String, to current: String) -> Bool {
        if old.hasPrefix("file:"), old.dropFirst(5).count == 64, old.dropFirst(5).allSatisfy(\.isHexDigit) {
            return current.hasPrefix("file:v2:") && current.dropFirst(8).count == 64 && current.dropFirst(8).allSatisfy(\.isHexDigit)
        }
        guard let remote = remoteID(current) else { return false }
        return old == "meetings:" + remote
    }

    struct Stamp: Equatable, Sendable {
        private let inode: ino_t
        private let device: dev_t
        let bytes: UInt64
        private let modified, changed, modifiedNS, changedNS: Int

        init(_ url: URL) throws {
            var info = stat()
            guard url.isFileURL, fstatat(AT_FDCWD, url.path, &info, 0) == 0 else { throw Failure.unavailable }
            try self.init(info)
        }

        init(descriptor: Int32) throws {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw Failure.unavailable }
            try self.init(info)
        }

        private init(_ info: stat) throws {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw Failure.unavailable }
            inode = info.st_ino
            device = info.st_dev
            bytes = UInt64(info.st_size)
            modified = info.st_mtimespec.tv_sec
            modifiedNS = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNS = info.st_ctimespec.tv_nsec
        }
    }

    struct Verified: Sendable {
        let id: String
        let stamp: Stamp
    }

    static func verify(_ recording: Recording, expected: String? = nil) async throws -> Verified {
        let job = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let stamp = try Stamp(recording.url)
            let file = try FileHandle(forReadingFrom: recording.url)
            defer { try? file.close() }
            guard try Stamp(descriptor: file.fileDescriptor) == stamp else { throw Failure.changed }
            var hash = SHA256()
            var total: UInt64 = 0
            while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
                total += UInt64(data.count)
            }
            guard total == stamp.bytes, try Stamp(descriptor: file.fileDescriptor) == stamp,
                  try Stamp(recording.url) == stamp else { throw Failure.changed }
            let scope = recording.sourceID ?? "file:v2"
            guard scope == "file:v2" || scope.hasPrefix("meetings:v2:") else { throw Failure.service }
            let id = scope + ":" + hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard scope == "file:v2" || remoteID(id) != nil else { throw Failure.service }
            if let expected, expected != id { throw Failure.changed }
            try Task.checkCancellation()
            return Verified(id: id, stamp: stamp)
        }
        return try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }

    static func transcript(_ lines: [TranscriptLine]) -> Data? {
        guard !lines.isEmpty else { return nil }
        var hash = SHA256()
        for line in lines {
            let header = "\(line.start.bitPattern):\(line.end.bitPattern):\(line.speaker.utf8.count):\(line.text.utf8.count):"
            hash.update(data: Data(header.utf8))
            hash.update(data: Data(line.speaker.utf8))
            hash.update(data: Data(line.text.utf8))
        }
        return Data(hash.finalize())
    }
}
