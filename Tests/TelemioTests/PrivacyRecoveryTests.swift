import Foundation
import XCTest
@testable import Telemio

final class PrivacyRecoveryTests: XCTestCase {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let fm = FileManager.default
    private var archive: URL { root.appending(path: "reviews.json") }

    override func setUpWithError() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    func testRecoveryRequiresAppMarkerAndReleasedKernelLock() throws {
        for kind in PrivateWorkspace.Payload.allCases {
            let live = try PrivateWorkspace(kind, in: root)
            try Data([1, 2]).write(to: live.file)
            PrivateWorkspace.sweep(in: root)
            XCTAssertEqual(try Data(contentsOf: live.file), Data([1, 2]), "In-use \(kind)")
            // A foreign child blocks removal even after the lease is released.
            let extra = live.directory.appending(path: "original.mov")
            try Data([99]).write(to: extra)
            live.finish()
            XCTAssertEqual(try Data(contentsOf: extra), Data([99]))
            XCTAssertTrue(fm.fileExists(atPath: live.file.path))
            try fm.removeItem(at: extra)
            PrivateWorkspace.sweep(in: root)
            XCTAssertFalse(fm.fileExists(atPath: live.directory.path))
        }
    }

    func testRecoveryRejectsCopiedWorkspaceSymlinksAndHardlinks() throws {
        let original = root.appending(path: "user.mov")
        try Data([8]).write(to: original)
        let live = try PrivateWorkspace(.mov, in: root)
        try Data([88]).write(to: live.file)
        let copy = root.appending(path: ".Telemio-work-" + UUID().uuidString)
        try fm.copyItem(at: live.directory, to: copy)
        let alias = root.appending(path: ".Telemio-work-" + UUID().uuidString)
        try fm.createSymbolicLink(at: alias, withDestinationURL: live.directory)
        let weak = try PrivateWorkspace(.mov, in: root)
        try fm.createSymbolicLink(at: weak.file, withDestinationURL: original)
        let linked = try PrivateWorkspace(.mov, in: root)
        try fm.linkItem(at: original, to: linked.file)
        weak.finish()
        linked.finish()
        PrivateWorkspace.sweep(in: root)
        XCTAssertEqual(try Data(contentsOf: original), Data([8]))
        XCTAssertEqual(try Data(contentsOf: copy.appending(path: "meeting.mov")), Data([88]))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: weak.file.path), original.path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: alias.path), live.directory.path)
        XCTAssertTrue(fm.fileExists(atPath: linked.file.path))
        live.finish()
    }

    func testInterruptedLegacyRelinkNeverPublishesPartialOrMalformedData() throws {
        let store = ReviewStore(directory: root)
        let legacy = "file:" + SourceIdentity.digest("legacy")
        let target = "file:v2:" + SourceIdentity.digest("selected")
        try store.save(Review(sourceID: legacy, title: "legacy"))
        let previous = try XCTUnwrap(store.history().first)
        let bytes = try Data(contentsOf: archive)
        for kind in 0...2 {
            let failing = ReviewStore(directory: root, write: { data, staging in
                switch kind {
                case 0:
                    try data.prefix(3).write(to: staging)
                    throw CocoaError(.fileWriteOutOfSpace)
                case 1: try data.prefix(3).write(to: staging)
                default: try Data(repeating: 0, count: data.count).write(to: staging)
                }
            })
            XCTAssertThrowsError(try failing.relink(previous, to: target))
            XCTAssertEqual(try Data(contentsOf: archive), bytes)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["reviews.json"])
            XCTAssertEqual(try store.history().first?.sourceID, legacy)
        }
        try store.relink(previous, to: target)
        XCTAssertEqual(try store.history().first?.sourceID, target)
        XCTAssertEqual(try fm.attributesOfItem(atPath: archive.path)[.posixPermissions] as? Int, 0o600)
    }

    func testUnavailableDirectoryLinksAndBrokenArchiveDoNotOverwriteOriginal() throws {
        let unavailable = root.appending(path: "occupied")
        try Data([0]).write(to: unavailable)
        let item = Review(sourceID: "review", title: "title")
        XCTAssertThrowsError(try ReviewStore(directory: unavailable).save(item))
        XCTAssertEqual(try Data(contentsOf: unavailable), Data([0]))
        let store = ReviewStore(directory: root)
        try fm.createSymbolicLink(at: archive, withDestinationURL: unavailable)
        XCTAssertThrowsError(try store.save(item))
        XCTAssertEqual(try Data(contentsOf: unavailable), Data([0]))
        try fm.removeItem(at: archive)
        let damaged = [Data(), Data("[".utf8), try JSONEncoder().encode([item, item])]
        for bytes in damaged {
            try bytes.write(to: archive)
            XCTAssertThrowsError(try store.save(item))
            XCTAssertThrowsError(try store.delete(id: item.id))
            XCTAssertEqual(try Data(contentsOf: archive), bytes)
        }
    }

    func testArchiveChangedOrCreatedDuringStagingWins() throws {
        let destination = archive
        let incoming = Data("updated by another window".utf8)
        for _ in 0...1 {
            XCTAssertThrowsError(try PrivateArchive.write(Data([1]), to: destination) { data, staged in
                try data.write(to: staged)
                try incoming.write(to: destination, options: .atomic)
            })
            XCTAssertEqual(try Data(contentsOf: destination), incoming)
        }
    }

    func testDisabledStoreNeverPersistsPreviewAndDefaultMetricsSessions() throws {
        XCTAssertTrue(try ReviewStore.disabled.history().isEmpty)
        XCTAssertThrowsError(try ReviewStore.disabled.save(.init(sourceID: "private", title: "preview")))
        XCTAssertThrowsError(try ReviewStore.disabled.delete(id: "private"))
        XCTAssertTrue(try ReviewStore.disabled.history().isEmpty)
    }

    func testSameSizeEditRestoringModificationDateInvalidatesStamp() async throws {
        let url = root.appending(path: "source.mov")
        try Data([1, 2, 3]).write(to: url)
        let time = Date(timeIntervalSince1970: 1_710_000_000)
        try fm.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        let previous = try await SourceIdentity.verify(.local(url))
        try Task.checkCancellation()
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data([1, 2, 4]))
        try handle.close()
        try fm.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        XCTAssertNotEqual(try SourceIdentity.Stamp(url), previous.stamp)
        do {
            _ = try await SourceIdentity.verify(.local(url), expected: previous.id)
            XCTFail("Changed media reopened")
        } catch SourceIdentity.Failure.changed {}
    }

    func testUnleasedMeetingCannotRemoveUserMedia() throws {
        let file = root.appending(path: "meeting.mov")
        try Data([42]).write(to: file)
        MeetingsClient.cleanup(Recording(title: "user", url: file, sourceID: "meetings:legacy"))
        XCTAssertEqual(try Data(contentsOf: file), Data([42]))
    }
}
