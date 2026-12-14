import SwiftUI

struct SourceChooser: View {
    @ObservedObject var s: Session
    var preview = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 4)
            TelemioBanner().frame(maxWidth: 820).frame(height: 228)
                .padding(.bottom, 22)
            VStack(alignment: .leading, spacing: 18) {
                Text("Replay the moment the conversation changed.")
                    .font(.system(size: 25, weight: .medium)).tracking(-0.45)
                Text("Drop a video and captions here, or choose a window to follow live.")
                    .foregroundStyle(HUDStyle.secondary).font(.system(size: 15)).padding(.top, -10)
                HStack(spacing: 11) {
                    source("Open recording", "film", action: s.openMovie, primary: true).accessibilityIdentifier("source.open")
                    source("Choose window", "macwindow") { s.choose(.live) }.accessibilityIdentifier("source.window")
                    source("Meetings", "tray.full") { s.choose(.sources) }.accessibilityIdentifier("source.meetings")
                }
                HStack(spacing: 12) {
                    Image(systemName: "scope").foregroundStyle(HUDStyle.aqua)
                    if preview {
                        Text("Meeting goals").fontWeight(.medium)
                        Text(s.goal).foregroundStyle(HUDStyle.aqua)
                    } else {
                        Toggle("Meeting goals", isOn: $s.goalsEnabled)
                            .toggleStyle(.switch).controlSize(.small)
                            .accessibilityIdentifier("source.goals")
                            .accessibilityAction { s.goalsEnabled.toggle() }
                        if s.goalsEnabled {
                            Picker("Goal", selection: $s.goal) {
                                ForEach(MeetingCoach.goals, id: \.self) { label in Text(label).tag(label) }
                                if !MeetingCoach.goals.contains(s.goal) { Text(s.goal).tag(s.goal) }
                            }.labelsHidden().frame(width: 185)
                        }
                    }
                    Spacer()
                    Text(s.goalsEnabled ? "Track buyer quotes, next steps and outcomes." : "Movement, voice and timing only.")
                        .font(.callout).foregroundStyle(HUDStyle.secondary)
                }.frame(height: 26)
                if !preview, let sample = Self.localExample {
                    HStack(spacing:12) {
                        Button("Open meeting example",systemImage:"play.rectangle") {
                            s.openSource(sample.0, captions:sample.1)
                        }.buttonStyle(.plain).foregroundStyle(HUDStyle.aqua).accessibilityIdentifier("source.example")
                        Text("29 seconds with captions  ·  Local example").foregroundStyle(HUDStyle.secondary)
                    }
                }
                Divider()
                HStack(spacing: 20) {
                    Button("Saved reviews", systemImage: "clock.arrow.circlepath") { s.choose(.history) }.accessibilityIdentifier("source.history")
                    Button("Settings", systemImage: "gearshape") { s.choose(.settings) }.accessibilityIdentifier("source.settings")
                    Button("AI settings", systemImage: "slider.horizontal.3") { s.choose(.assistant) }.accessibilityIdentifier("source.assistant")
                    Spacer()
                    Label("Local analysis  ·  Use with permission", systemImage: "lock")
                        .foregroundStyle(HUDStyle.secondary)
                }.buttonStyle(.plain).font(.system(size: 13))
            }.padding(.horizontal, 20).frame(maxWidth: 820)
            Spacer(minLength: 32)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(red: 0.031, green: 0.051, blue: 0.063))
    }

    // Private review builds can sit next to these two files. Do not
    // scan the user's directories or open a sidecar without a specific click.
    static var localExample: (URL,URL)? {
        let root = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Examples",isDirectory:true)
        let movie = root.appendingPathComponent("Meeting.mp4"), captions = root.appendingPathComponent("Meeting.srt")
        guard SourceIntake.readable(movie), SourceIntake.readable(captions),
              movie.resolvingSymlinksInPath().standardizedFileURL == movie.standardizedFileURL,
              captions.resolvingSymlinksInPath().standardizedFileURL == captions.standardizedFileURL else { return nil }
        return (movie,captions)
    }

    private func source(_ title: String, _ icon: String, action: @escaping () -> Void,
                        primary: Bool = false) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity).frame(height: 44)
                .foregroundStyle(primary ? Color.black : Color.white)
                .background(primary ? HUDStyle.aqua : Color(white: 0.14), in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain)
    }
}

