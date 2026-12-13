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
                    source("Open recording", "film", action: s.openMovie, primary: true)
                    source("Choose window", "macwindow") { s.choose(.live) }
                    source("Meetings", "tray.full") { s.choose(.sources) }
                }
                HStack(spacing: 12) {
                    Image(systemName: "scope").foregroundStyle(HUDStyle.aqua)
                    if preview {
                        Text("Meeting goals").fontWeight(.medium)
                        Text(s.goal).foregroundStyle(HUDStyle.aqua)
                    } else {
                        Toggle("Meeting goals", isOn: $s.goalsEnabled).toggleStyle(.switch).controlSize(.small)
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
                Divider()
                HStack(spacing: 20) {
                    Button("Saved reviews", systemImage: "clock.arrow.circlepath") { s.choose(.history) }
                    Button("AI settings", systemImage: "slider.horizontal.3") { s.choose(.assistant) }
                    Spacer()
                    Label("Local analysis  ·  Use with permission", systemImage: "lock")
                        .foregroundStyle(HUDStyle.secondary)
                }.buttonStyle(.plain).font(.system(size: 13))
            }.padding(.horizontal, 20).frame(maxWidth: 820)
            Spacer(minLength: 32)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(red: 0.031, green: 0.051, blue: 0.063))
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

