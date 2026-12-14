import AppKit
import CryptoKit
import Foundation

/// Opt-in, user-initiated update checker and verified in-app installer.
///
/// Privacy contract:
/// - Never performs automatic or background network requests.
/// - Sends no user data, meeting content, metrics, or device identifiers.
/// - Supports both Telemio's static `release.json` manifest (for VPS/CDN hosting)
///   and the GitHub Releases API (`s0br/Telemio`) as a zero-config default.
/// - Verifies SHA-256 digests, `CFBundleIdentifier`, `codesign --verify --strict`,
///   and matching Developer ID Team Identifier before replacing the installed app.
enum UpdateChecker {
    static let defaultFeedURL = URL(string: "https://api.github.com/repos/s0br/Telemio/releases?per_page=5")!
    static let expectedBundleID = "dev.lietome.app"

    struct AppVersion: Equatable, Comparable, Sendable, CustomStringConvertible {
        let major: Int
        let minor: Int
        let patch: Int
        /// `nil` means a stable release (ordered higher than any prerelease of the same major.minor.patch).
        let prerelease: String?
        let prereleaseNumber: Int?
        let build: Int?

        var description: String {
            var base = "\(major).\(minor).\(patch)"
            if let pre = prerelease {
                base += "-\(pre)"
                if let n = prereleaseNumber { base += ".\(n)" }
            }
            if let b = build { base += " (\(b))" }
            return base
        }

        init(major: Int, minor: Int, patch: Int, prerelease: String? = nil,
             prereleaseNumber: Int? = nil, build: Int? = nil) {
            self.major = major
            self.minor = minor
            self.patch = patch
            self.prerelease = prerelease
            self.prereleaseNumber = prereleaseNumber
            self.build = build
        }

        init?(parsing raw: String, build: Int? = nil) {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
            let parts = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let core = parts[0].split(separator: ".")
            guard core.count >= 2, core.count <= 3,
                  let maj = Int(core[0]), let min = Int(core[1]) else { return nil }
            let pat = core.count == 3 ? Int(core[2]) : 0
            guard let pat, maj >= 0, min >= 0, pat >= 0 else { return nil }

            var preName: String?
            var preNum: Int?
            if parts.count == 2, !parts[1].isEmpty {
                let preParts = parts[1].split(separator: ".", maxSplits: 1)
                preName = String(preParts[0]).lowercased()
                if preParts.count == 2 {
                    preNum = Int(preParts[1])
                }
            }
            self.major = maj
            self.minor = min
            self.patch = pat
            self.prerelease = preName
            self.prereleaseNumber = preNum
            self.build = build
        }

        static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
            if lhs.major != rhs.major { return lhs.major < rhs.major }
            if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
            if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
            switch (lhs.prerelease, rhs.prerelease) {
            case (nil, nil):
                break
            case (.some, nil):
                // Prerelease < stable release of the same core version, UNLESS a newer
                // numeric build explicitly supersedes it (e.g., 0.6.0 build 17 vs 0.6.0-alpha.2 build 18).
                if let lb = lhs.build, let rb = rhs.build, lb != rb { return lb < rb }
                return true
            case (nil, .some):
                if let lb = lhs.build, let rb = rhs.build, lb != rb { return lb < rb }
                return false
            case (let lPre?, let rPre?):
                if lPre != rPre { return lPre < rPre }
                let ln = lhs.prereleaseNumber ?? 0
                let rn = rhs.prereleaseNumber ?? 0
                if ln != rn { return ln < rn }
            }
            if let lb = lhs.build, let rb = rhs.build, lb != rb {
                return lb < rb
            }
            return false
        }
    }

    struct Artifact: Equatable, Sendable {
        let filename: String
        let url: URL
        let sha256: String?
        let sha256URL: URL?
        let bytes: Int64?
    }

    struct ReleaseInfo: Equatable, Sendable {
        let version: AppVersion
        let tag: String
        let title: String
        let notes: String
        let releaseURL: URL
        let dmg: Artifact?
        let zip: Artifact?
        let publishedAt: String?

        /// Preferred artifact for automated in-app install (`.zip` extracts cleanly without mounting),
        /// falling back to `.dmg` if only a disk image is attached.
        var installableArtifact: Artifact? { zip ?? dmg }
        var downloadArtifact: Artifact? { dmg ?? zip }
    }

    enum State: Equatable, Sendable {
        case idle
        case checking
        case upToDate(current: AppVersion, latest: ReleaseInfo)
        case available(current: AppVersion, latest: ReleaseInfo)
        case downloading(latest: ReleaseInfo, progress: Double)
        case verifying(latest: ReleaseInfo)
        case installing(latest: ReleaseInfo)
        case downloadedToDownloads(path: String, message: String)
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .checking, .downloading, .verifying, .installing: return true
            default: return false
            }
        }
    }

    enum UpdateError: LocalizedError {
        case invalidFeedURL
        case unsafeURL(String)
        case network(String)
        case invalidManifest
        case noDownloadableArtifact
        case checksumMismatch(expected: String, actual: String)
        case extractionFailed(String)
        case invalidBundle(String)
        case signatureVerificationFailed(String)
        case teamMismatch

        var errorDescription: String? {
            switch self {
            case .invalidFeedURL: return "Invalid update feed URL."
            case .unsafeURL(let u): return "Refused non-HTTPS download URL: \(u)"
            case .network(let m): return "Could not check for updates: \(m)"
            case .invalidManifest: return "Update feed returned unrecognized release data."
            case .noDownloadableArtifact: return "Release has no macOS archive or DMG attached."
            case .checksumMismatch: return "SHA-256 checksum mismatch — download aborted for safety."
            case .extractionFailed(let m): return "Could not unpack update: \(m)"
            case .invalidBundle(let m): return "Downloaded app bundle failed validation: \(m)"
            case .signatureVerificationFailed(let m): return "Code signature verification failed: \(m)"
            case .teamMismatch: return "Downloaded app signing team does not match the installed app."
            }
        }
    }

    // MARK: - Current Installation Metadata

    static func currentVersion(bundle: Bundle = .main) -> AppVersion {
        let short = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.6.0"
        let buildRaw = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? ""
        let build = Int(buildRaw)
        return AppVersion(parsing: short, build: build) ?? AppVersion(major: 0, minor: 6, patch: 0, build: build)
    }

    static func configuredFeedURL(bundle: Bundle = .main,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["TELEMIO_UPDATE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty, let url = URL(string: override) {
            return url
        }
        if let configured = (bundle.object(forInfoDictionaryKey: "TelemioUpdateFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty, let url = URL(string: configured) {
            return url
        }
        return defaultFeedURL
    }

    static func isAllowedURL(_ url: URL, allowLoopback: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        if allowLoopback && scheme == "http" && (host == "127.0.0.1" || host == "localhost") {
            return true
        }
        return false
    }

    // MARK: - Manifest Parsing (Static release.json + GitHub Releases API)

    private struct StaticManifest: Decodable {
        struct FileEntry: Decodable {
            let filename: String
            let url: String
            let sha256: String?
            let bytes: Int64?
        }
        let version: String
        let build: Int?
        let tag: String?
        let title: String?
        let notes: String?
        let releaseURL: String?
        let publishedAt: String?
        let dmg: FileEntry?
        let zip: FileEntry?
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: String
            let size: Int64?
            let digest: String?

            enum CodingKeys: String, CodingKey {
                case name, size, digest
                case browserDownloadURL = "browser_download_url"
            }
        }
        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: String
        let draft: Bool?
        let prerelease: Bool?
        let publishedAt: String?
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case name, body, draft, prerelease, assets
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case publishedAt = "published_at"
        }
    }

    static func parseSHA256Text(_ text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let token = rawLine.trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace).first
            if let token, token.count == 64, token.allSatisfy({ $0.isHexDigit }) {
                return token.lowercased()
            }
        }
        return nil
    }

    private static func normalizeDigest(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        if s.hasPrefix("sha256:") { s.removeFirst("sha256:".count) }
        guard s.count == 64, s.allSatisfy(\.isHexDigit) else { return nil }
        return s
    }

    static func parseRelease(data: Data, allowLoopback: Bool = false) throws -> ReleaseInfo {
        let decoder = JSONDecoder()

        // 1. Static VPS / GitHub-attached `release.json` manifest.
        if let manifest = try? decoder.decode(StaticManifest.self, from: data),
           let version = AppVersion(parsing: manifest.tag ?? manifest.version, build: manifest.build)
            ?? AppVersion(parsing: manifest.version, build: manifest.build) {
            func makeArtifact(_ entry: StaticManifest.FileEntry?) -> Artifact? {
                guard let entry, let url = URL(string: entry.url),
                      isAllowedURL(url, allowLoopback: allowLoopback) else { return nil }
                return Artifact(filename: entry.filename, url: url,
                                sha256: normalizeDigest(entry.sha256), sha256URL: nil, bytes: entry.bytes)
            }
            let relURL = manifest.releaseURL.flatMap(URL.init(string:))
                ?? URL(string: "https://github.com/s0br/Telemio/releases")!
            let dmg = makeArtifact(manifest.dmg)
            let zip = makeArtifact(manifest.zip)
            guard dmg != nil || zip != nil else { throw UpdateError.noDownloadableArtifact }
            return ReleaseInfo(
                version: version,
                tag: manifest.tag ?? "v\(manifest.version)",
                title: manifest.title ?? "Telemio \(manifest.version)",
                notes: manifest.notes ?? "",
                releaseURL: relURL,
                dmg: dmg,
                zip: zip,
                publishedAt: manifest.publishedAt
            )
        }

        // 2. GitHub Releases API (array from `/releases` or single object from `/releases/latest`).
        let releases: [GitHubRelease]
        if let list = try? decoder.decode([GitHubRelease].self, from: data) {
            releases = list.filter { $0.draft != true }
        } else if let single = try? decoder.decode(GitHubRelease.self, from: data), single.draft != true {
            releases = [single]
        } else {
            throw UpdateError.invalidManifest
        }

        var parsed: [ReleaseInfo] = []
        for gh in releases {
            let buildSource = [gh.name, gh.body].compactMap { $0 }.joined(separator: "\n")
            guard let version = AppVersion(parsing: gh.tagName, build: extractBuildNumber(from: buildSource)),
                  let pageURL = URL(string: gh.htmlURL),
                  isAllowedURL(pageURL, allowLoopback: allowLoopback) else { continue }
            let byName = Dictionary(uniqueKeysWithValues: gh.assets.map { ($0.name, $0) })

            func assetArtifact(matching predicate: (GitHubRelease.Asset) -> Bool) -> Artifact? {
                guard let asset = gh.assets.first(where: predicate),
                      let url = URL(string: asset.browserDownloadURL),
                      isAllowedURL(url, allowLoopback: allowLoopback) else { return nil }
                let shaURL = byName[asset.name + ".sha256"]
                    .flatMap { URL(string: $0.browserDownloadURL) }
                    .flatMap { isAllowedURL($0, allowLoopback: allowLoopback) ? $0 : nil }
                return Artifact(filename: asset.name, url: url,
                                sha256: normalizeDigest(asset.digest), sha256URL: shaURL, bytes: asset.size)
            }

            let dmg = assetArtifact { $0.name.lowercased().hasSuffix(".dmg") }
            let zip = assetArtifact {
                let lower = $0.name.lowercased()
                return lower.hasSuffix("-mac.zip") || (lower.contains("telemio") && lower.hasSuffix(".zip") && !lower.contains("source"))
            }
            guard dmg != nil || zip != nil else { continue }
            parsed.append(ReleaseInfo(
                version: version,
                tag: gh.tagName,
                title: (gh.name?.isEmpty == false) ? gh.name! : gh.tagName,
                notes: gh.body ?? "",
                releaseURL: pageURL,
                dmg: dmg,
                zip: zip,
                publishedAt: gh.publishedAt
            ))
        }
        guard let newest = parsed.max(by: { $0.version < $1.version }) else {
            throw UpdateError.invalidManifest
        }
        return newest
    }

    private static func extractBuildNumber(from body: String?) -> Int? {
        guard let body else { return nil }
        guard let regex = try? NSRegularExpression(pattern: #"(?i)\bbuild[:\s#]+([0-9]{1,6})\b"#),
              let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
              let range = Range(match.range(at: 1), in: body) else { return nil }
        return Int(body[range])
    }

    // MARK: - Network Check

    static func checkForUpdates(feedURL: URL? = nil, current: AppVersion = currentVersion()) async throws -> State {
        let url = feedURL ?? configuredFeedURL()
        let allowLoopback = ProcessInfo.processInfo.environment["TELEMIO_UPDATE_URL"] != nil
        guard isAllowedURL(url, allowLoopback: allowLoopback) else { throw UpdateError.invalidFeedURL }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json, application/json", forHTTPHeaderField: "Accept")
        request.setValue("Telemio/\(current.major).\(current.minor).\(current.patch)", forHTTPHeaderField: "User-Agent")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw UpdateError.network(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw UpdateError.network("HTTP \(http.statusCode)")
        }

        let latest = try parseRelease(data: data, allowLoopback: allowLoopback)
        if current < latest.version {
            return .available(current: current, latest: latest)
        }
        return .upToDate(current: current, latest: latest)
    }

    // MARK: - Download, Verify & Atomic Install

    static func sha256Hex(ofFile url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verifyAppBundle(at appURL: URL, referenceAppURL: URL? = nil) throws {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String else {
            throw UpdateError.invalidBundle("Missing Info.plist or bundle identifier.")
        }
        guard bundleID == expectedBundleID else {
            throw UpdateError.invalidBundle("Unexpected bundle identifier \(bundleID).")
        }
        let verify = runProcess("/usr/bin/codesign", ["--verify", "--strict", appURL.path])
        guard verify.status == 0 else {
            throw UpdateError.signatureVerificationFailed(verify.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // If the currently installed app has a Developer ID TeamIdentifier, require the
        // replacement bundle to match the exact same signing team.
        if let ref = referenceAppURL, ref.pathExtension == "app",
           let installedTeam = signingTeamIdentifier(of: ref) {
            guard signingTeamIdentifier(of: appURL) == installedTeam else {
                throw UpdateError.teamMismatch
            }
        }
    }

    static func signingTeamIdentifier(of appURL: URL) -> String? {
        let info = runProcess("/usr/bin/codesign", ["-dv", "--verbose=4", appURL.path])
        guard info.status == 0 else { return nil }
        for line in info.output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("TeamIdentifier=") {
                let team = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespaces)
                return (team.isEmpty || team == "not set") ? nil : team
            }
        }
        return nil
    }

    /// Downloads the release artifact, verifies SHA-256 and bundle signature, and either
    /// atomically replaces the running `.app` + relaunches, or saves the verified installer
    /// to `~/Downloads` if the current location is not a writable `.app` bundle.
    static func downloadAndInstall(
        release: ReleaseInfo,
        onState: @escaping @Sendable (State) -> Void
    ) async throws -> State {
        let currentAppURL = Bundle.main.bundleURL.standardizedFileURL
        let canReplaceInPlace = currentAppURL.pathExtension == "app"
            && FileManager.default.isWritableFile(atPath: currentAppURL.deletingLastPathComponent().path)
            && !currentAppURL.path.hasPrefix("/Volumes/")

        guard let artifact = (canReplaceInPlace ? release.installableArtifact : release.downloadArtifact) else {
            throw UpdateError.noDownloadableArtifact
        }
        let allowLoopback = ProcessInfo.processInfo.environment["TELEMIO_UPDATE_URL"] != nil
        guard isAllowedURL(artifact.url, allowLoopback: allowLoopback) else {
            throw UpdateError.unsafeURL(artifact.url.absoluteString)
        }

        onState(.downloading(latest: release, progress: 0))

        let stageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TelemioUpdate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var keepStageForHelper = false
        defer { if !keepStageForHelper { try? FileManager.default.removeItem(at: stageRoot) } }

        let archiveURL = stageRoot.appendingPathComponent(artifact.filename)
        try await downloadFile(from: artifact.url, to: archiveURL, expectedBytes: artifact.bytes) { frac in
            onState(.downloading(latest: release, progress: frac))
        }

        onState(.verifying(latest: release))

        // Mandatory SHA-256 verification whenever manifest or sidecar provides a digest.
        var expectedSHA = artifact.sha256
        if expectedSHA == nil, let shaURL = artifact.sha256URL {
            if let (shaData, resp) = try? await URLSession.shared.data(from: shaURL),
               (resp as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? true,
               let text = String(data: shaData, encoding: .utf8) {
                expectedSHA = parseSHA256Text(text)
            }
        }
        if let expectedSHA {
            let actual = try sha256Hex(ofFile: archiveURL)
            guard actual == expectedSHA else {
                throw UpdateError.checksumMismatch(expected: expectedSHA, actual: actual)
            }
        }

        // Unpack and verify the `.app` bundle before replacing anything.
        let extractDir = stageRoot.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let stagedAppURL = try extractAppBundle(from: archiveURL, into: extractDir)
        try verifyAppBundle(at: stagedAppURL, referenceAppURL: canReplaceInPlace ? currentAppURL : nil)

        if canReplaceInPlace {
            onState(.installing(latest: release))
            try launchAtomicSwapAndRelaunch(stagedApp: stagedAppURL, targetApp: currentAppURL, stageRoot: stageRoot)
            keepStageForHelper = true
            await MainActor.run { NSApp.terminate(nil) }
            return .installing(latest: release)
        } else {
            // Running from a read-only mount or non-bundle CLI build: place verified installer in ~/Downloads.
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
            let dest = downloads.appendingPathComponent(artifact.filename)
            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: archiveURL, to: dest)
            await MainActor.run {
                NSWorkspace.shared.activateFileViewerSelecting([dest])
            }
            return .downloadedToDownloads(
                path: dest.path,
                message: "Verified \(artifact.filename) saved to Downloads. Open it and drag Telemio.app to Applications."
            )
        }
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let destination: URL
        let expectedBytes: Int64?
        let onProgress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?

        init(destination: URL, expectedBytes: Int64?, onProgress: @escaping @Sendable (Double) -> Void,
             continuation: CheckedContinuation<Void, Error>) {
            self.destination = destination
            self.expectedBytes = expectedBytes
            self.onProgress = onProgress
            self.continuation = continuation
        }

        private func finish(_ result: Result<Void, Error>) {
            let cont: CheckedContinuation<Void, Error>? = lock.withLock {
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(with: result)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            let total = max(expectedBytes ?? 0, totalBytesExpectedToWrite)
            guard total > 0 else { return }
            onProgress(min(0.99, Double(totalBytesWritten) / Double(total)))
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                finish(.failure(UpdateError.network("Download returned HTTP \(http.statusCode)")))
                return
            }
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: location, to: destination)
                onProgress(1.0)
                finish(.success(()))
            } catch {
                finish(.failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(.failure(UpdateError.network(error.localizedDescription)))
            }
        }
    }

    private static func downloadFile(from url: URL, to destination: URL, expectedBytes: Int64?,
                                     onProgress: @escaping @Sendable (Double) -> Void) async throws {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        request.setValue("TelemioUpdater/1.0", forHTTPHeaderField: "User-Agent")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let delegate = DownloadDelegate(destination: destination, expectedBytes: expectedBytes,
                                            onProgress: onProgress, continuation: cont)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: request)
            task.resume()
            session.finishTasksAndInvalidate()
        }
    }

    private static func extractAppBundle(from archiveURL: URL, into extractDir: URL) throws -> URL {
        let lower = archiveURL.lastPathComponent.lowercased()
        if lower.hasSuffix(".zip") {
            let res = runProcess("/usr/bin/ditto", ["-x", "-k", archiveURL.path, extractDir.path])
            guard res.status == 0 else { throw UpdateError.extractionFailed(res.output) }
        } else if lower.hasSuffix(".dmg") {
            let mountDir = extractDir.appendingPathComponent("mnt", isDirectory: true)
            try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
            let attach = runProcess("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly",
                                                         "-mountpoint", mountDir.path, archiveURL.path])
            guard attach.status == 0 else { throw UpdateError.extractionFailed(attach.output) }
            defer { _ = runProcess("/usr/bin/hdiutil", ["detach", mountDir.path, "-force"]) }
            let srcApp = mountDir.appendingPathComponent("Telemio.app")
            let dstApp = extractDir.appendingPathComponent("Telemio.app")
            guard FileManager.default.fileExists(atPath: srcApp.path) else {
                throw UpdateError.extractionFailed("DMG does not contain Telemio.app")
            }
            let copy = runProcess("/usr/bin/ditto", [srcApp.path, dstApp.path])
            guard copy.status == 0 else { throw UpdateError.extractionFailed(copy.output) }
        } else {
            throw UpdateError.extractionFailed("Unsupported archive format.")
        }
        let appURL = extractDir.appendingPathComponent("Telemio.app")
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            throw UpdateError.extractionFailed("Archive did not contain Telemio.app.")
        }
        return appURL
    }

    private static func launchAtomicSwapAndRelaunch(stagedApp: URL, targetApp: URL, stageRoot: URL) throws {
        let script = """
        #!/bin/sh
        set -eu
        pid="$1"
        staged="$2"
        target="$3"
        stage_root="$4"
        backup="${target}.previous.$$"
        i=0
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if [ -e "$target" ]; then
            mv "$target" "$backup"
        fi
        if ! mv "$staged" "$target" 2>/dev/null; then
            if ! /usr/bin/ditto "$staged" "$target"; then
                if [ -e "$backup" ]; then mv "$backup" "$target"; fi
                rm -rf "$stage_root"
                exit 1
            fi
        fi
        chmod 755 "$target" 2>/dev/null || true
        rm -rf "$backup" "$stage_root"
        open -n "$target"
        """
        let helperURL = stageRoot.appendingPathComponent("apply_update.sh")
        try script.write(to: helperURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helperURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [helperURL.path, String(ProcessInfo.processInfo.processIdentifier),
                          stagedApp.path, targetApp.path, stageRoot.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private static func runProcess(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
