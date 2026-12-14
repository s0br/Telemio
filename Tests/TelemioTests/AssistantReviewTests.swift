import SwiftUI
import XCTest
@testable import Telemio

/// Exercise the review sheet without launching a desktop session. No network,
/// real accounts, or system credentials are part of these fixtures.
final class AssistantReviewTests: XCTestCase {
    @MainActor
    func testLocalPanelFitsSameSheetBeforeAndAfterFirstCompletedCaption() throws {
        let suite = "TelemioTests.AssistantReview.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // The local branch never schedules an account lookup. The isolated
        // defaults also keep the user's destination and model settings intact.
        defaults.set(true, forKey: "assistant.localEngine")
        defaults.set("8123", forKey: "assistant.localPort")
        defaults.set("fixture", forKey: "assistant.localAlias")
        guard defaults.bool(forKey: "assistant.localEngine") else {
            return XCTFail("Could not isolate the local review settings")
        }
        let line = TranscriptLine(start: 0.5, end: 2, speaker: "Lee",
                                  text: "Can we discuss the timeline for the pilot?")
        let crowded = (0..<320).map { i in
            TranscriptLine(start: Double(i) / 10, end: Double(i + 1) / 10, speaker: "Lee",
                           text: "Synthetic turn \(i)")
        }
        for (lines, time, live) in [([line], 1.0, true), ([line], 2.0, false), (crowded, 32.0, false)] {
            let panel = AssistantPanel(lines: lines, time: time, allowLogin: !live, canSeek: !live,
                onSeek: { _ in XCTFail("Opening the review must not move the playhead") },
                live: live, revision: UUID(), onAccept: { _, _ in
                    XCTFail("Opening the review must not accept annotations")
                    return false
                })
            XCTAssertEqual(panel.canSeek, !live)
            XCTAssertEqual(panel.allowLogin, !live)
            // Request SwiftUI layout only. Rendering native AppKit control
            // surfaces or creating an NSWindow would require a desktop.
            let renderer = ImageRenderer(content: panel.defaultAppStorage(defaults)
                .environment(\.colorScheme, .dark).transaction { $0.disablesAnimations = true })
            var size: CGSize?
            renderer.render { measured, _ in size = measured }
            let measured = try XCTUnwrap(size)
            XCTAssertEqual(measured.width, 864, accuracy: 0.5)
            XCTAssertEqual(measured.height, 610, accuracy: 0.5)
        }
    }

    @MainActor
    func testSwitchingAccountOrReviewModeRequiresNewPreviewAndConsent() throws {
        let line = TranscriptLine(start: 3, end: 4, speaker: "Lee", text: "I'm curious about the pilot.")
        let excerpt = AssistantExcerpt([line], through: 4, seconds: 120)
        let model = AssistantModel(slug: "fixture", display_name: "Test", visibility: "list",
                                   supported_reasoning_levels: [.init(effort: "high")])
        func selection(_ id: String, topic: String? = nil) -> AssistantPanel.Selection {
            .init(excerpt: excerpt, excluded: [], cutoff: 4, signals: nil, question: "Summarize.",
                  destination: .chatGPT(account: id, model: model, effort: "high"), topic: topic)
        }
        let first = selection("first")
        let second = selection("second")
        let old = try XCTUnwrap(first.draft)
        let fresh = try XCTUnwrap(second.draft)
        XCTAssertEqual(old.preview, fresh.preview)
        XCTAssertFalse(second.canSend(previewed: old, approved: old, busy: false))
        XCTAssertFalse(second.canSend(previewed: old, approved: fresh, busy: false))
        XCTAssertTrue(second.canSend(previewed: fresh, approved: fresh, busy: false))

        let wording = selection("second", topic: "pilot")
        XCTAssertFalse(wording.canSend(previewed: fresh, approved: fresh, busy: false))
        let review = try XCTUnwrap(wording.draft)
        XCTAssertTrue(wording.canSend(previewed: review, approved: review, busy: false))
        XCTAssertFalse(review.preview.contains("Summarize."))
        XCTAssertEqual(AssistantPanel.failureMessage(AssistantError.wording, local: true),
                       AssistantError.wording.localizedDescription)
    }

    // All records have non-expiring fixture tokens so the access path cannot
    // enter the network refresh branch. Writes affect only this test object.
    private final class FixtureBook: @unchecked Sendable {
        private let lock = NSLock()
        private var book = AccountBook()
        private var writes = 0

        init() throws {
            for id in ["one", "two"] {
                let tokens = ChatGPTAccount.Tokens(access: "access-\(id)", refresh: "refresh-\(id)",
                    idToken: "synthetic", scope: "fixture", expiry: .distantFuture)
                try book.replace(.init(id: id, subject: "synthetic", email: "test@example.invalid", tokens: tokens))
            }
        }

        func read() -> AccountBook { lock.withLock { book } }
        func save(_ next: AccountBook) { lock.withLock { book = next; writes += 1 } }
        var writeCount: Int { lock.withLock { writes } }
    }

    func testSelectingAnotherProfilePersistsExactlyOnceAndKeepsBothBindings() async throws {
        let store = try FixtureBook()
        let service = ChatGPTAccess(load: { store.read() }, persist: { store.save($0) },
            revoke: { _, _ in XCTFail("Switching profiles must not revoke a session"); return false })
        let initial = try await service.profiles()
        XCTAssertEqual(initial.1, "two")
        XCTAssertEqual(initial.0.map(\.id), ["one", "two"])
        XCTAssertEqual(Set(initial.0.map(\.label)).count, 2)
        let first = try await service.access(id: "one")
        let repeated = try await service.access(id: "one")
        XCTAssertEqual(first, "access-one")
        XCTAssertEqual(repeated, first)
        XCTAssertEqual(store.writeCount, 1)
        XCTAssertEqual(store.read().active, "one")
        XCTAssertEqual(try store.read().connected("two").tokens?.access, "access-two")
        do {
            _ = try await service.access(id: "missing")
            XCTFail("An unknown profile fell back to the active account")
        } catch AssistantError.expired {}
        XCTAssertEqual(store.writeCount, 1)
    }

    func testFailedSaveBlocksSignInBeforeBrowserAndCannotSwitchActiveProfile() async throws {
        let store = try FixtureBook()
        let service = ChatGPTAccess(load: { store.read() }, persist: { _ in throw AssistantError.keychain },
            revoke: { _, _ in XCTFail("Unexpected revocation"); return false })
        // The injected initial host-save failure precedes browser creation.
        do {
            try await service.signIn(id: "missing")
            XCTFail("Sign-in continued after the initial save failed")
        } catch AssistantError.keychain {}
        do {
            _ = try await service.access(id: "one")
            XCTFail("A failed profile switch exposed the unselected session")
        } catch AssistantError.keychain {}
        XCTAssertEqual(store.read().active, "two")
        XCTAssertEqual(store.writeCount, 0)
        let stillActive = try await service.access(id: "two")
        XCTAssertEqual(stillActive, "access-two")
    }
}
