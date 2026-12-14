import XCTest
@testable import Telemio

final class UpgradeTests: XCTestCase {
    func testReviewLocationPreservesEarlierArchiveWithoutDuplicatingData() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = root.appending(path: "LieToMe")
        let current = root.appending(path: "Telemio")
        XCTAssertEqual(ReviewStore.reviewDirectory(in: root), current)
        try ReviewStore(directory: previous).save(Review(sourceID: "old", title: "Earlier"))
        let upgraded = ReviewStore(directory: ReviewStore.reviewDirectory(in: root))
        XCTAssertEqual(try upgraded.history().map(\.id), ["old"])
        try upgraded.save(Review(sourceID: "next", title: "Later"))
        XCTAssertEqual(try ReviewStore(directory: previous).history().count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: current.path))

        try ReviewStore(directory: current).save(Review(sourceID: "new", title: "Current"))
        let preferred = ReviewStore(directory: ReviewStore.reviewDirectory(in: root))
        XCTAssertEqual(try preferred.history().map(\.id), ["new"])
        XCTAssertEqual(try ReviewStore(directory: previous).history().count, 2)
    }

    func testUpdateVersionComparisonOrdersSemverAlphaAndBuildNumbers() throws {
        let v060a1 = try XCTUnwrap(UpdateChecker.AppVersion(parsing: "v0.6.0-alpha.1", build: 17))
        let v060a2 = try XCTUnwrap(UpdateChecker.AppVersion(parsing: "v0.6.0-alpha.2", build: 18))
        let v060b17 = try XCTUnwrap(UpdateChecker.AppVersion(parsing: "0.6.0", build: 17))
        let v060b18 = try XCTUnwrap(UpdateChecker.AppVersion(parsing: "0.6.0", build: 18))
        let v061 = try XCTUnwrap(UpdateChecker.AppVersion(parsing: "v0.6.1"))

        XCTAssertTrue(v060a1 < v060a2)
        XCTAssertTrue(v060a1 < v060b17)
        XCTAssertTrue(v060b17 < v060a2)
        XCTAssertTrue(v060b17 < v060b18)
        XCTAssertTrue(v060b18 < v061)
        XCTAssertFalse(v061 < v060b18)
    }

    func testUpdateManifestParsesStaticVPSFeedAndGitHubReleases() throws {
        let sha = String(repeating: "a", count: 64)
        let staticJSON = """
        {
          "version": "0.6.1",
          "build": 18,
          "tag": "v0.6.1",
          "title": "Telemio 0.6.1",
          "notes": "CoreML + Metal speedups",
          "releaseURL": "https://github.com/s0br/Telemio/releases/tag/v0.6.1",
          "dmg": {
            "filename": "Telemio-0.6.1-arm64.dmg",
            "url": "https://telemio.app/downloads/Telemio-0.6.1-arm64.dmg",
            "sha256": "\(sha)",
            "bytes": 12000000
          },
          "zip": {
            "filename": "Telemio-Mac.zip",
            "url": "https://telemio.app/downloads/Telemio-Mac.zip",
            "sha256": "\(sha)",
            "bytes": 11000000
          }
        }
        """.data(using: .utf8)!
        let parsedStatic = try UpdateChecker.parseRelease(data: staticJSON)
        XCTAssertEqual(parsedStatic.tag, "v0.6.1")
        XCTAssertEqual(parsedStatic.version.build, 18)
        XCTAssertEqual(parsedStatic.dmg?.sha256, sha)
        XCTAssertEqual(parsedStatic.installableArtifact?.filename, "Telemio-Mac.zip")
        XCTAssertEqual(parsedStatic.downloadArtifact?.filename, "Telemio-0.6.1-arm64.dmg")

        let ghJSON = """
        [
          {
            "tag_name": "v0.3.0-alpha.1",
            "name": "Old",
            "body": "Old release",
            "html_url": "https://github.com/s0br/Telemio/releases/tag/v0.3.0-alpha.1",
            "draft": false,
            "prerelease": true,
            "assets": [
              {"name": "Telemio-Mac.zip", "browser_download_url": "https://github.com/s0br/Telemio/releases/download/v0.3.0-alpha.1/Telemio-Mac.zip", "size": 5000000}
            ]
          },
          {
            "tag_name": "v0.6.0-alpha.2",
            "name": "Telemio 0.6.0 Alpha 2",
            "body": "Build 18 — faster CoreML pipeline",
            "html_url": "https://github.com/s0br/Telemio/releases/tag/v0.6.0-alpha.2",
            "draft": false,
            "prerelease": true,
            "assets": [
              {"name": "Telemio-0.6.0-arm64.dmg", "browser_download_url": "https://github.com/s0br/Telemio/releases/download/v0.6.0-alpha.2/Telemio-0.6.0-arm64.dmg", "size": 10000000, "digest": "sha256:\(sha)"},
              {"name": "Telemio-Mac.zip", "browser_download_url": "https://github.com/s0br/Telemio/releases/download/v0.6.0-alpha.2/Telemio-Mac.zip", "size": 9500000},
              {"name": "Telemio-Mac.zip.sha256", "browser_download_url": "https://github.com/s0br/Telemio/releases/download/v0.6.0-alpha.2/Telemio-Mac.zip.sha256", "size": 84}
            ]
          }
        ]
        """.data(using: .utf8)!
        let parsedGH = try UpdateChecker.parseRelease(data: ghJSON)
        XCTAssertEqual(parsedGH.tag, "v0.6.0-alpha.2")
        XCTAssertEqual(parsedGH.version.build, 18)
        XCTAssertEqual(parsedGH.dmg?.sha256, sha)
        XCTAssertEqual(parsedGH.zip?.sha256URL?.lastPathComponent, "Telemio-Mac.zip.sha256")
        XCTAssertEqual(UpdateChecker.parseSHA256Text("\(sha)  Telemio-Mac.zip\n"), sha)
        XCTAssertFalse(UpdateChecker.isAllowedURL(URL(string: "http://example.com/release.json")!))
        XCTAssertTrue(UpdateChecker.isAllowedURL(URL(string: "https://example.com/release.json")!))
    }

    func testUpdateVerificationRejectsWrongBundleIdentifier() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeApp = root.appending(path: "Telemio.app/Contents")
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": "com.example.impostor"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: fakeApp.appending(path: "Info.plist"))
        XCTAssertThrowsError(try UpdateChecker.verifyAppBundle(at: root.appending(path: "Telemio.app")))
    }
}
