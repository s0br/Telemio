import SwiftUI

/// Shared by the opening screen and the repository masthead. The decorative
/// mark stays outside the dashboard, which only displays measured samples.
struct TelemioBanner: View {
    private let background = Color(red: 0.031, green: 0.051, blue: 0.063)
    private let accent = Color(red: 0.11, green: 0.94, blue: 0.85)

    var body: some View {
        ZStack(alignment: .leading) {
            background
            Canvas { context, size in
                context.scaleBy(x: size.width / 820, y: size.height / 228)
                let glow = Gradient(colors: [accent.opacity(0.11), accent.opacity(0)])
                context.fill(Path(CGRect(x: 200, y: 0, width: 650, height: 228)),
                             with: .radialGradient(glow, center: CGPoint(x: 607, y: 112),
                                                   startRadius: 1, endRadius: 187))
                for i in 0...120 {
                    let t = Double(i) / 120
                    let x = 354.0 + 3.8 * Double(i)
                    func pulse(_ center: Double, _ width: Double) -> Double {
                        let d = (t - center) / width
                        return exp(-d * d)
                    }
                    let envelope = 9 * pulse(0.12, 0.06) + 35 * pulse(0.31, 0.064)
                        + 82 * pulse(0.535, 0.085) + 40 * pulse(0.735, 0.09)
                        + 12 * pulse(0.87, 0.047)
                    let height = 1.2 + envelope * (0.72 + 0.18 * sin(t * 133) + 0.10 * cos(t * 53))
                    let bar = CGRect(x: x, y: 114 - height, width: 2.1, height: height * 2)
                    let opacity = min(1, min(t, 1 - t) * 7.0)
                    let tone = i > 67 ? Color(red: 0.24, green: 0.54, blue: 0.64) : accent
                    context.fill(Path(roundedRect: bar, cornerRadius: 1), with: .color(tone.opacity(opacity)))
                }
                let cursor = CGRect(x: 609.3, y: 27, width: 1, height: 174)
                context.fill(Path(cursor), with: .color(.white.opacity(0.78)))
                context.fill(Path(ellipseIn: CGRect(x: 606, y: 24, width: 7.5, height: 7.5)),
                             with: .color(.white))
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 9) {
                    PulseGlyph().frame(width: 18, height: 18)
                    Text("PUBLIC ALPHA   /   macOS")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .tracking(1.1).foregroundStyle(accent)
                }
                Text("Telemio").font(.system(size: 83, weight: .semibold))
                    .tracking(-4.1).foregroundStyle(.white)
                Text("Video, voice and words in sync")
                    .font(.system(size: 18, weight: .regular)).tracking(-0.25)
                    .foregroundStyle(Color(red: 0.71, green: 0.79, blue: 0.82))
            }.padding(.leading, 20)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Telemio. Public alpha for macOS. Video, voice and words in sync.")
    }
}
