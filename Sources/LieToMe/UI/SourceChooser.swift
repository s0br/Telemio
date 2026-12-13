import SwiftUI

struct SourceChooser: View {
    @ObservedObject var s: Session
    private static let cover = Bundle.main.url(forResource: "Cover", withExtension: "jpg")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 4)
            if let cover = Self.cover {
                Image(nsImage: cover).resizable().scaledToFit().frame(maxWidth: 920)
                    .accessibilityLabel("LieToMe. Public alpha. Meeting analysis for macOS.")
            } else {
                Text("LieToMe").font(.system(size: 64, weight: .semibold)).padding(32)
            }
            VStack(alignment: .leading, spacing: 18) {
                Text("Replay the face and voice together.")
                    .font(.system(size: 25, weight: .medium)).tracking(-0.45)
                Text("Drop a video here or choose a live window. Inspect movement, pitch and level on one timeline.")
                    .foregroundStyle(HUDStyle.secondary).font(.system(size: 15)).padding(.top, -10)
                HStack(spacing: 11) {
                    source("Open recording", "film", action: s.openMovie, primary: true)
                    source("Choose window", "macwindow") { s.choose(.live) }
                    source("Meetings", "tray.full") { s.choose(.sources) }
                }
                Divider()
                HStack(spacing: 20) {
                    Button("Saved reviews", systemImage: "clock.arrow.circlepath") { s.choose(.history) }
                    Button("AI settings", systemImage: "slider.horizontal.3") { s.choose(.assistant) }
                    Spacer()
                    Label("Local analysis  ·  Use with permission", systemImage: "lock")
                        .foregroundStyle(HUDStyle.secondary)
                }.buttonStyle(.plain).font(.system(size: 13))
            }.padding(.horizontal, 35).frame(maxWidth: 850)
            Spacer(minLength: 32)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.034))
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

