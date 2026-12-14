import Foundation

struct MeetingSummary: Identifiable, Hashable, Sendable {
    let id, title, date: String
    let duration: Double?
    let hasTranscript: Bool
}

struct MeetingsClient: Sendable {
    enum Failure: LocalizedError {
        case address, unavailable, response(Int), invalid, noVideo, tooLarge, oversizedMetadata, timeBase, cleanup
        var errorDescription: String? {
            switch self {
            case .address: return "Use a local Meetings address such as http://127.0.0.1:8797."
            case .unavailable: return "Cannot reach Meetings. Start the local server and check its port, or open a local file."
            case .response(let status): return "Meetings returned HTTP \(status). Check local access and refresh the list."
            case .invalid: return "Unexpected Meetings response. Check the server address and refresh the list."
            case .oversizedMetadata: return "Meetings returned too much metadata. Open the original recording locally."
            case .timeBase: return "The transcript timing is inconsistent or unsupported. Check its time base in Meetings."
            case .cleanup: return "Could not remove a temporary Meetings download. Check local storage permissions."
            case .noVideo: return "No playable video is available for this meeting. Try opening a local video."
            case .tooLarge: return "This recording exceeds the 8 GiB download limit. Open the original file locally."
            }
        }
    }

    private struct Library: Decodable {
        struct Entry: Decodable {
            struct Has: Decodable { let video, transcript: Bool }
            let id, title, date: String
            let duration: Double?
            let has: Has
        }
        let meetings: [Entry]
    }

    private struct Detail: Decodable {
        struct Video: Decodable {
            let fileId, name: String
            let size: Int64
            let playable, isDefault: Bool
            let transcriptId: String?
            let offset: Double
            var ext: String { (name as NSString).pathExtension.lowercased() }
        }
        struct Track: Decodable { let id, timeBase: String; let offset: Double }
        struct Sync: Decodable { let offset: Double }
        let title: String
        let videos: [Video]
        let primaryTranscript: String?
        let transcripts: [Track]
        let sync: Sync?
    }

    static let metadataLimit = 8 * 1024 * 1024
    private static let limit: Int64 = 8 * 1024 * 1024 * 1024
    private let baseURL: String
    private let fetch: @Sendable (URL) async throws -> Data
    private let download: @Sendable (URL) async throws -> URL

    init(baseURL: String = "http://127.0.0.1:8797",
         fetch: @escaping @Sendable (URL) async throws -> Data = { try await Transport.fetch($0) },
         download: @escaping @Sendable (URL) async throws -> URL = { try await Transport.download($0) }) {
        self.baseURL = baseURL
        self.fetch = fetch
        self.download = download
    }

    private func endpoint(_ route: String, id: String? = nil) throws -> URL {
        guard let parts = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parts.host?.lowercased(), ["localhost", "127.0.0.1", "[::1]"].contains(host),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              ["", "/"].contains(parts.path), (1...65535).contains(parts.port ?? 80) else { throw Failure.address }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host == "localhost" ? "127.0.0.1" : host
        origin.port = parts.port
        origin.path = route
        if let id {
            guard id.utf8.count <= 256, id.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9_.-]*\z"#, options: .regularExpression) != nil
            else { throw Failure.invalid }
            origin.path += "/" + id
        }
        guard let url = origin.url else { throw Failure.address }
        return url
    }

    private func get<T: Decodable>(_ path: String, id: String? = nil) async throws -> T {
        try Task.checkCancellation()
        let data = try await fetch(endpoint(path, id: id))
        try Task.checkCancellation()
        guard data.count <= Self.metadataLimit else { throw Failure.oversizedMetadata }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw Failure.invalid }
    }

    func list() async throws -> [MeetingSummary] {
        let library: Library = try await get("/api/library")
        guard Set(library.meetings.map(\.id)).count == library.meetings.count else { throw Failure.invalid }
        for item in library.meetings {
            _ = try endpoint("/api/meetings", id: item.id)
            guard item.title.utf8.count <= 4096, (item.duration ?? 0) >= 0 else { throw Failure.invalid }
        }
        return library.meetings.reversed().filter { $0.has.video }.map {
            MeetingSummary(id: $0.id, title: $0.title, date: $0.date,
                           duration: $0.duration, hasTranscript: $0.has.transcript)
        }
    }

    func scope(id: String) throws -> String {
        try SourceIdentity.meetingsScope(endpoint("/api/meetings", id: id), id: id)
    }

    func recording(id: String, expectedReview: String? = nil) async throws -> Recording {
        let scope = try scope(id: id)
        if let expectedReview {
            guard SourceIdentity.remoteID(expectedReview) == id, expectedReview.hasPrefix(scope + ":") else {
                throw SourceIdentity.Failure.service
            }
        }
        let detail: Detail = try await get("/api/meetings", id: id)
        let videos = detail.videos.filter { $0.playable && ["mov", "mp4", "m4v"].contains($0.ext) }
        guard let video = videos.first(where: \.isDefault) ?? videos.first else { throw Failure.noVideo }
        guard video.size > 0, detail.title.utf8.count <= 4096,
              Set(videos.map(\.fileId)).count == videos.count,
              videos.filter(\.isDefault).count <= 1,
              Set(detail.transcripts.map(\.id)).count == detail.transcripts.count else { throw Failure.invalid }
        guard video.size <= Self.limit else { throw Failure.tooLarge }
        var lines: [TranscriptLine] = []
        let trackID = video.transcriptId ?? detail.primaryTranscript
        if let trackID {
            guard let track = detail.transcripts.first(where: { $0.id == trackID }) else { throw Failure.invalid }
            // Unconfirmed wall clock sync leaves the video usable with no guessed captions.
            let shift: Double?
            switch track.timeBase {
            case "clock": shift = detail.sync.map { track.offset - $0.offset }
            case "offset": shift = track.offset - video.offset
            case "media" where track.offset == video.offset: shift = 0
            default: throw Failure.timeBase
            }
            if let shift {
                let transcript: TranscriptParser.Transcript = try await get("/api/transcripts", id: track.id)
                guard (transcript.timeBase ?? track.timeBase) == track.timeBase,
                      shift.isFinite, transcript.segments.allSatisfy({
                          $0.e > $0.s && ($0.s + shift).isFinite && ($0.e + shift).isFinite
                      }) else { throw Failure.timeBase }
                lines = transcript.lines(shift: shift)
            }
        }
        try Task.checkCancellation()
        let temp = try await download(endpoint("/media", id: video.fileId))
        guard temp.isFileURL else { throw Failure.invalid }
        do {
            try Task.checkCancellation()
            // A URL can retain cached file size after a failed download and retry.
            let attributes = try FileManager.default.attributesOfItem(atPath: temp.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.int64Value == video.size else { throw Failure.invalid }
            let kind: PrivateWorkspace.Payload = video.ext == "mp4" ? .mp4 : video.ext == "m4v" ? .m4v : .mov
            let workspace = try PrivateWorkspace(kind)
            try FileManager.default.moveItem(at: temp, to: workspace.file)
            try Task.checkCancellation()
            return Recording(title: detail.title, url: workspace.file, transcript: lines, sourceID: scope, workspace: workspace)
        } catch {
            guard Self.discardDownload(temp) else { throw Failure.cleanup }
            throw error
        }
    }

    /// Only remove the regular file supplied by the download task. A failed
    /// download must never recursively remove an unexpected directory.
    private static func discardDownload(_ url: URL) -> Bool {
        let files = FileManager.default
        guard url.isFileURL else { return false }
        do {
            let attributes = try files.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { return false }
            try files.removeItem(at: url)
            return true
        } catch CocoaError.fileReadNoSuchFile { return true }
        catch { return false }
    }

    @discardableResult
    static func cleanup(_ recording: Recording) -> Bool {
        guard recording.sourceID?.hasPrefix("meetings:") == true else { return true }
        guard let workspace = recording.workspace, recording.url == workspace.file else { return false }
        workspace.finish()
        return !FileManager.default.fileExists(atPath: workspace.directory.path)
    }

    static func metadata<Bytes: AsyncSequence>(_ bytes: Bytes, expected: Int64, limit: Int = metadataLimit) async throws -> Data
        where Bytes.Element == UInt8 {
        guard expected <= limit else { throw Failure.oversizedMetadata }
        var data = Data()
        for try await byte in bytes {
            if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
            guard data.count < limit else { throw Failure.oversizedMetadata }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard expected < 0 || Int64(data.count) == expected else { throw Failure.invalid }
        return data
    }

    final class Transport: NSObject, URLSessionDownloadDelegate {
        private static let session = URLSession(configuration: configuration(), delegate: Transport(), delegateQueue: nil)

        static func configuration() -> URLSessionConfiguration {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false,
                "SOCKSEnable": false, "ProxyAutoConfigEnable": false, "ProxyAutoDiscoveryEnable": false]
            config.urlCredentialStorage = nil
            return config
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            if max(totalBytesWritten, totalBytesExpectedToWrite) > MeetingsClient.limit { downloadTask.cancel() }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {}

        static func readMetadata<Bytes: AsyncSequence>(_ bytes: Bytes, response: URLResponse) async throws -> Data
            where Bytes.Element == UInt8 {
            guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
            guard http.statusCode == 200 else { throw Failure.response(http.statusCode) }
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")
            let length = encoding == nil || encoding == "identity" ? response.expectedContentLength : -1
            return try await MeetingsClient.metadata(bytes, expected: length)
        }

        static func fetch(_ url: URL) async throws -> Data {
            do {
                let (bytes, response) = try await session.bytes(from: url)
                return try await readMetadata(bytes, response: response)
            } catch is URLError {
                try Task.checkCancellation()
                throw Failure.unavailable
            }
        }

        static func download(_ url: URL) async throws -> URL {
            do {
                let (file, response) = try await session.download(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    guard MeetingsClient.discardDownload(file) else { throw Failure.cleanup }
                    throw Failure.response((response as? HTTPURLResponse)?.statusCode ?? 0)
                }
                return file
            } catch is URLError {
                try Task.checkCancellation()
                throw Failure.unavailable
            }
        }
    }
}
