import SwiftUI

struct IntervalControls: View {
    @ObservedObject var s: Session

    private var description: String {
        if s.loop.isActive { return s.loop.repeating ? "Looping" : "Play once" }
        return s.loop.hasMarks ? "Selected range" : "Loop controls"
    }

    var body: some View {
        Menu {
            if s.loop.hasMarks {
                Text(s.loop.rangeDescription)
                Divider()
            }
            Button("Mark in") { s.markInterval(start: true) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(s.seekPending || s.time >= s.duration)
            Button("Mark out") { s.markInterval(start: false) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(s.seekPending || s.time <= 0)
            Divider()
            Button("Play selection once") { s.playMarkedInterval(repeating: false) }
                .disabled(!s.loop.hasRange)
            Button(s.loop.isActive && s.loop.repeating ? "Stop looping" : "Loop selection") {
                if s.loop.isActive && s.loop.repeating { s.suspendLoop() }
                else { s.playMarkedInterval(repeating: true) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!s.loop.hasRange)
            Button("Loop at half speed") {
                s.setSpeed(0.5)
                s.playMarkedInterval(repeating: true)
            }.disabled(!s.loop.hasRange)
            Divider()
            Button("Clear selection") { s.clearLoop() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(!s.loop.hasMarks)
        } label: {
            Image(systemName: s.loop.isActive && !s.loop.repeating ? "play.rectangle" : "repeat")
                .foregroundStyle(s.loop.isActive ? HUDStyle.aqua : Color.white)
        }
        .fixedSize()
        .disabled(s.mode != .recording || s.duration <= 0)
        .deskControl("player.interval", "Loop controls")
        .accessibilityValue(s.loop.hasMarks ? "\(description) · \(s.loop.rangeDescription)" : "No selection")
        .help(s.loop.hasMarks ? "\(description) · \(s.loop.rangeDescription)" :
                "Mark in and out, then play the selection once or repeat it.")
    }
}
