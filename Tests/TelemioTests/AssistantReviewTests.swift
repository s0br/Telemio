import SwiftUI
import XCTest
@testable import Telemio

/// Exercise the review sheet without launching a desktop session. No network,
/// real accounts, or system credentials are part of these fixtures.
final class AssistantReviewTests: XCTestCase {
    func testRecordingAtZeroOffersUsableEvidenceButLiveNeverLooksAhead() {
        let early = TranscriptLine(start: 1, end: 4, speaker: "Lee", text: "We need a pilot.")
        let later = TranscriptLine(start: 119, end: 123, speaker: "Sam", text: "Let's do it.")
        let short = AssistantWindow(time: 0, duration: 29, live: false)
        XCTAssertEqual(short.initial, AssistantWindow.whole)
        XCTAssertEqual(short.excerpt([early], range: short.initial).lines, [early])
        let long = AssistantWindow(time: 0, duration: 370, live: false)
        XCTAssertEqual(long.initial, AssistantWindow.opening)
        XCTAssertEqual(long.excerpt([early,later], range: long.initial).lines, [early])
        XCTAssertEqual(long.excerpt([early,later], range: AssistantWindow.whole).lines, [early,later])
        let past = AssistantWindow(time: 122, duration: 370, live: false)
        XCTAssertEqual(past.initial, 120)
        XCTAssertTrue(past.excerpt([early,later], range: past.initial).lines.isEmpty)
        XCTAssertEqual(past.excerpt([early,later], range: 0).lines, [early])
        let live = AssistantWindow(time: 0, duration: 370, live: true)
        for choice in [live.initial, AssistantWindow.whole, AssistantWindow.opening, 0] {
            XCTAssertTrue(live.excerpt([early,later], range: choice).lines.isEmpty)
        }
    }

    @MainActor
    func testSignedInAtZeroCanPreviewThenSendButQuestionOnlyNeverIncludesMeeting() throws {
        let line = TranscriptLine(start: 1, end: 4, speaker: "PrivateName", text: "PrivateMeetingWords")
        let range = AssistantWindow(time: 0, duration: 29, live: false)
        let model = AssistantModel(slug: "fixture", display_name: "Test", visibility: "list",
                                   supported_reasoning_levels: nil)
        func selection(standalone: Bool, exclude: Bool = false) -> AssistantPanel.Selection {
            .init(excerpt: range.excerpt([line], range: range.initial), excluded: exclude ? [0] : [],
                  cutoff: range.end(range.initial), signals: nil, question: "How should I follow up?",
                  destination: .chatGPT(account: "connected", model: model, effort: ""), standalone: standalone)
        }
        let ask = selection(standalone: false)
        let preview = try XCTUnwrap(ask.draft)
        XCTAssertTrue(preview.preview.contains(line.text))
        XCTAssertFalse(ask.canSend(previewed: nil, approved: preview, busy: false))
        XCTAssertFalse(ask.canSend(previewed: preview, approved: nil, busy: false))
        XCTAssertTrue(ask.canSend(previewed: preview, approved: preview, busy: false))
        XCTAssertNil(selection(standalone: false, exclude: true).draft)
        let general = selection(standalone: true)
        let fresh = try XCTUnwrap(general.draft)
        XCTAssertFalse(general.canSend(previewed: preview, approved: preview, busy: false))
        XCTAssertFalse(fresh.preview.contains(line.text))
        XCTAssertFalse(fresh.preview.contains(line.speaker))
        XCTAssertTrue(fresh.preview.contains("How should I follow up?"))
        XCTAssertTrue(general.canSend(previewed: fresh, approved: fresh, busy: false))
        XCTAssertThrowsError(try fresh.validate("An invented answer [L1]."))
        XCTAssertThrowsError(try AssistantExcerpt.standalone.payload(question: "Hello", signals: nil, topic: "price"))
    }

    func testDeviceEnforcesCitationScopeAndTopiclessReview() throws {
        let line = TranscriptLine(start: 1, end: 3, speaker: "Lee", text: "I am skeptical of the ROI.")
        let denial = TranscriptLine(start: 3, end: 5, speaker: "Lee", text: "I am not worried.")
        let excerpt = AssistantExcerpt([line,denial], through: 5, seconds: 0)
        let question = try DeviceAssistant(excerpt, signals: nil, question: "What changed?", topic: nil)
        XCTAssertEqual(try question.checkedAnswer("Check", sources: ["[L1]", "L1"]), "Check\n\n[L1]")
        for id in ["L0", "L3", "S1", "L1][L2", "[[L2]]", "wrong"] {
            XCTAssertThrowsError(try question.checkedAnswer("Answer", sources: [id]))
        }
        let local = try DeviceAssistant(excerpt, signals: nil, question: "", topic: "")
        let reply = #"{"suggestions":[{"id":"L1","label":"skeptical","quote":"I am skeptical"},{"id":"L2","label":"concerned","quote":"I am not worried"}]}"#
        let suggestions = try local.checkedWording(reply)
        XCTAssertEqual(suggestions.map(\.line), [line])
        XCTAssertEqual(suggestions.map(\.topic), ["ROI"])
        XCTAssertThrowsError(try local.checkedWording(reply.replacingOccurrences(of: "I am skeptical", with: "I feel skeptical")))
        XCTAssertThrowsError(try question.checkedWording(reply))
        XCTAssertThrowsError(try DeviceAssistant(.standalone, signals: nil, question: "Ask", topic: ""))
        XCTAssertThrowsError(try DeviceAssistant(excerpt, signals: nil, question: "Ask", topic: "pricing").checkedWording(reply))
    }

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
