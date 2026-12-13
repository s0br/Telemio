import Foundation

struct MeetingSummary: Identifiable, Hashable, Sendable {
    let id, title, date: String
    let duration: Double?
    let hasTranscript: Bool
}

struct MeetingsClient: Sendable {
    enum Failure: LocalizedError {
        case address, unavailable, response(Int), invalid, noVideo, tooLarge
        var errorDescription: String? {
            switch self {
            case .address: return "Use a local Meetings address such as http://127.0.0.1:8797."
            case .unavailable: return "Cannot reach Meetings. Start the local server and check its port, or open a local file."
            case .response(let status): return "Meetings returned HTTP \(status). Check local access and refresh the list."
            case .invalid: return "Unexpected Meetings response. Check the server address and refresh the list."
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

    private static let limit: Int64 = 8 * 1024 * 1024 * 1024
    private static let folder = URL.temporaryDirectory.appending(path: "Telemio-\(UUID())", directoryHint: .isDirectory)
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
            guard id.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9_.-]*\z"#, options: .regularExpression) != nil
            else { throw Failure.invalid }
            origin.path += "/" + id
        }
        guard let url = origin.url else { throw Failure.address }
        return url
    }

    private func get<T: Decodable>(_ path: String, id: String? = nil) async throws -> T {
        let data = try await fetch(endpoint(path, id: id))
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw Failure.invalid }
    }

    func list() async throws -> [MeetingSummary] {
        let library: Library = try await get("/api/library")
        return library.meetings.reversed().filter { $0.has.video }.map {
            MeetingSummary(id: $0.id, title: $0.title, date: $0.date,
                           duration: $0.duration, hasTranscript: $0.has.transcript)
        }
    }

    func recording(id: String) async throws -> Recording {
        let detail: Detail = try await get("/api/meetings", id: id)
        let videos = detail.videos.filter { $0.playable && ["mov", "mp4", "m4v"].contains($0.ext) }
        guard let video = videos.first(where: \.isDefault) ?? videos.first else { throw Failure.noVideo }
        guard video.size <= Self.limit else { throw Failure.tooLarge }
        var lines: [TranscriptLine] = []
        let trackID = video.transcriptId ?? detail.primaryTranscript
        if let track = detail.transcripts.first(where: { $0.id == trackID }) {
            // Both offsets describe zero on the same meeting timeline. Never use a guessed clock sync.
            let start = track.timeBase == "clock" ? detail.sync?.offset : video.offset
            if let start {
                let transcript: TranscriptParser.Transcript = try await get("/api/transcripts", id: track.id)
                lines = transcript.lines(shift: track.offset - start)
            }
        }
        try Task.checkCancellation()
        let temp = try await download(endpoint("/media", id: video.fileId))
        defer { try? FileManager.default.removeItem(at: temp) }
        try Task.checkCancellation()
        guard let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == video.size else { throw Failure.invalid }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = Self.folder.appending(path: UUID().uuidString).appendingPathExtension(video.ext)
        try FileManager.default.moveItem(at: temp, to: url)
        return Recording(title: detail.title, url: url, transcript: lines, sourceID: "meetings:" + id)
    }

    static func cleanup(_ recording: Recording) {
        guard recording.sourceID?.hasPrefix("meetings:") == true,
              recording.url.deletingLastPathComponent().path == folder.path else { return }
        try? FileManager.default.removeItem(at: recording.url)
    }

    private final class Transport: NSObject, URLSessionDownloadDelegate {
        private static let session: URLSession = {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.connectionProxyDictionary = [:]
            config.urlCredentialStorage = nil
            return URLSession(configuration: config, delegate: Transport(), delegateQueue: nil)
        }()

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

        static func fetch(_ url: URL) async throws -> Data {
            try await checked { try await session.data(from: url) }
        }

        static func download(_ url: URL) async throws -> URL {
            try await checked { try await session.download(from: url) }
        }

        private static func checked<T>(_ request: () async throws -> (T, URLResponse)) async throws -> T {
            do {
                let (value, response) = try await request()
                guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
                guard http.statusCode == 200 else {
                    if let file = value as? URL { try? FileManager.default.removeItem(at: file) }
                    throw Failure.response(http.statusCode)
                }
                return value
            } catch is URLError {
                try Task.checkCancellation()
                throw Failure.unavailable
            }
        }
    }
}
