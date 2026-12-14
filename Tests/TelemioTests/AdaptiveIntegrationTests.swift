import XCTest
import SwiftUI
@testable import Telemio

final class AdaptiveIntegrationTests: XCTestCase {
    func testShoulderProjectionKeepsOriginalScaleAndRefusesTheBorder() throws {
        let frame = try XCTUnwrap(ShoulderFraming(width: 400, height: 250))
        XCTAssertEqual(frame.pixels.size, CGSize(width: 400, height: 250))
        func sample(_ x: CGFloat, _ y: CGFloat) -> CGPoint? {
            frame.local(.init(x: (frame.pixels.minX + x) / CGFloat(frame.side),
                              y: (frame.pixels.minY + y) / CGFloat(frame.side)))
        }
        let center = try XCTUnwrap(sample(200, 125))
        XCTAssertEqual(center.x, 0.5, accuracy: 0.000001)
        XCTAssertEqual(center.y, 0.5, accuracy: 0.000001)
        XCTAssertNil(sample(-1, 100))
        XCTAssertNil(sample(399, 251))
        XCTAssertNil(sample(399, .nan))
        XCTAssertNil(ShoulderFraming(width: 40, height: 40))
        XCTAssertNil(ShoulderFraming(width: 480, height: 2100))
    }

    func testNewPreferencesMigrateWithoutEnablingADeviceOrCloudModel() throws {
        var initial = ReviewOptions()
        initial.labels = false
        initial.coachFrequency = .balanced
        let encoded = try JSONEncoder().encode(initial)
        var prefs = try JSONDecoder().decode(ReviewOptions.self, from: encoded)
        XCTAssertFalse(prefs.labels)
        XCTAssertFalse(prefs.localCoaching)
        XCTAssertTrue(prefs.personalCoaching)
        XCTAssertEqual(prefs.speechMode, .balanced)
        XCTAssertFalse(prefs.configuration().nativeVideo)
        prefs.speechMode = .fast
        prefs.personalCoaching = false
        prefs.localCoaching = true
        XCTAssertEqual(try JSONDecoder().decode(ReviewOptions.self, from: JSONEncoder().encode(prefs)), prefs)
    }

    func testOnlyExactCoachingDuplicateIsHidden() {
        let line = TranscriptLine(start: 1, end: 3, speaker: "Buyer", text: "Too expensive.")
        func event(_ kind: ReplayMoment.Kind, _ start: Double = 1, _ text: String = "Too expensive.") -> ReplayMoment {
            .init(id: "item", kind: kind, start: start, end: start + 2, title: "Pricing", detail: "Buyer “\(text)”")
        }
        XCTAssertTrue(event(.coaching).duplicatesPrompt(line))
        XCTAssertFalse(event(.note).duplicatesPrompt(line))
        XCTAssertFalse(event(.coaching, 10).duplicatesPrompt(line))
        XCTAssertFalse(event(.coaching, 1, "Too expensive for us.").duplicatesPrompt(line))
    }

    @MainActor
    func testCompletedExchangeThroughLiveMailboxAndCorrection() async throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.beginLiveReview(title: "Synthetic exchange")
        s.goalsEnabled = true
        s.goal = GoalRule.pilot.rawValue
        let turns: [TranscriptLine] = [
            .init(start: 0, end: 1, speaker: "Buyer", text: "Our target is to increase the conversion rate."),
            .init(start: 3, end: 4, speaker: "Buyer", text: "This package is over our budget."),
            .init(start: 6, end: 7, speaker: "Me", text: "We can adjust the price for a shorter rollout."),
            .init(start: 9, end: 10, speaker: "Buyer", text: "The fee is too high."),
            .init(start: 12, end: 13, speaker: "Buyer", text: "Even the limited package is too expensive.")
        ]
        s.lines = turns
        await s.guidance.wait()
        XCTAssertNil(s.guidance.current)
        let mailbox = LiveMailbox()
        mailbox.send(.init(frame: .init(time: 13, faces: []), events: [], suggestion: nil, costMS: 1), aspect: 1)
        s.receive(try XCTUnwrap(mailbox.take()))
        await s.guidance.wait()
        let prompt = try XCTUnwrap(s.guidance.current)
        XCTAssertTrue(prompt.question.lowercased().contains("pilot"))
        XCTAssertEqual(s.guidance.evidence, turns)
        // Opt-in documentation capture. Only this fixed synthetic exchange
        // can reach the renderer. There is no recording or persisted history.
        if let path = ProcessInfo.processInfo.environment["TELEMIO_COACH_PREVIEW"] {
            let card = CoachPromptCard(s: s, cue: prompt, live: true, canReplay: false,
                replay: {}, ask: {}, dismiss: {}, snooze: {}, rate: { _ in })
            let view = HStack(alignment: .center, spacing: 24) {
                VStack(alignment: .leading, spacing: 15) {
                    Label("Telemio   /   Live coaching", systemImage: "waveform")
                        .font(.headline).foregroundStyle(HUDStyle.aqua)
                    card
                    Text("Example call   ·   Scripted captions").font(.caption).foregroundStyle(HUDStyle.secondary)
                }.frame(width: 330)
                card.evidenceContent.frame(width: 370).background(Color.white.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 12))
            }.padding(26).buttonStyle(.plain).foregroundStyle(Color.white)
                .background(HUDStyle.panel).environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
        XCTAssertFalse(s.guidance.refining)
        XCTAssertFalse(s.guidance.modelSelected)
        s.lines = [.init(start: 12, end: 13, speaker: "Buyer", text: "Thanks for the call.")]
        await s.guidance.wait()
        XCTAssertNil(s.guidance.current)
        XCTAssertTrue(s.guidance.evidence.isEmpty)
        s.lines = turns
        s.stopLive()
        await s.guidance.wait()
        XCTAssertNil(s.guidance.current)
        XCTAssertTrue(s.guidance.evidence.isEmpty)
    }
}
