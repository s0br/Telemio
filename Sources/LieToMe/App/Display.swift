import AVFoundation
import SwiftUI

@MainActor
final class OverlayPanel {
    private let panel: NSPanel

    init(session: Session) {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: OverlayView(session: session))
        self.panel = panel
    }

    func follow(_ quartzRect: CGRect) {
        let height = NSScreen.screens.first?.frame.maxY ?? 0
        let appKit = CGRect(x: quartzRect.minX, y: height - quartzRect.maxY,
                            width: quartzRect.width, height: quartzRect.height)
        guard appKit.width > 160 && appKit.height > 120 else { hide(); return }
        if panel.frame != appKit { panel.setFrame(appKit, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() { panel.orderOut(nil) }
}

private struct OverlayView: View {
    @ObservedObject var session: Session
    var body: some View {
        GeometryReader { geo in
            let hasStrip = session.goalsEnabled && geo.size.width >= 640 && geo.size.height >= 410
            let stripOffset: CGFloat = geo.size.height > 580 ? 68 : 8
            ZStack(alignment: .bottom) {
                if session.showHUD {
                    FaceHUD(frame: session.currentFrame, history: session.trace,
                            selected: session.selected, showDetails: session.showDetails,
                            bottomInset: hasStrip ? 94 + stripOffset : 0)
                }
                if session.appAudio || session.micAudio {
                    HStack(spacing: 12) {
                        if session.appAudio {
                            SignalStrip(title: "App mix", trace: session.voice, time: session.time, compact: true)
                                .frame(width: 148)
                        }
                        if session.micAudio {
                            SignalStrip(title: "Mic on", trace: session.microphone, time: session.time, compact: true)
                                .frame(width: 148)
                        }
                    }
                    .padding(9).background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 8))
                    .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if hasStrip {
                    MomentumStrip(snapshot: session.coach, time: session.time, goal: session.goal,
                                  onSeek: { _ in }).frame(height: 90).padding(.horizontal, 10).padding(.bottom, stripOffset)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }.preferredColorScheme(.dark).allowsHitTesting(false)
    }
}

struct MovieSurface: NSViewRepresentable {
    let player: AVPlayer
    final class Surface: NSView {
        let video = AVPlayerLayer()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            video.videoGravity = .resizeAspect
            layer = video
        }
        required init?(coder: NSCoder) { nil }
    }
    func makeNSView(context: Context) -> Surface {
        let surface = Surface(frame: .zero)
        surface.video.player = player
        return surface
    }
    func updateNSView(_ nsView: Surface, context: Context) {
        if nsView.video.player !== player { nsView.video.player = player }
    }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.video.player = nil }
}

struct Stage: View {
    @ObservedObject var s: Session
    var body: some View {
        GeometryReader { geo in
            let width = min(geo.size.width, geo.size.height * s.aspect)
            let height = width / max(0.01, s.aspect)
            ZStack {
                switch s.mode {
                case .idle:
                    EmptyView()
                case .recording:
                    if let image = s.exportImage {
                        Image(decorative: image, scale: 1).resizable()
                    } else {
                        MovieSurface(player: s.player)
                    }
                case .live:
                    if s.liveEnded {
                        VStack(spacing: 14) {
                            Image(systemName: "checkmark.circle").foregroundStyle(HUDStyle.aqua).font(.largeTitle)
                            Text("Capture ended").font(.title2).bold()
                            Text("The video was not recorded. Save your review before leaving.").foregroundStyle(.secondary)
                            Button("Review meeting") { s.choose(.notebook) }
                            Button("Leave session") { s.closeSource() }
                        }
                    } else if let image = s.liveImage {
                        Image(decorative: image, scale: 1).resizable()
                    } else {
                        ProgressView("Connecting to window")
                    }
                }
                if s.showHUD {
                    FaceHUD(frame: s.currentFrame, history: s.trace, selected: s.selected, showDetails: s.showDetails)
                        .allowsHitTesting(false)
                }
            }.frame(width: width, height: height).clipShape(RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
                .onTapGesture { point in
                    let location = CGPoint(x: point.x / max(width, 1), y: point.y / max(height, 1))
                    if let face = s.currentFrame?.faces.first(where: { $0.box.contains(location) }) {
                        s.selected = s.selected == face.id ? nil : face.id
                    } else { s.togglePlayback() }
                }
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }.background(Color.black.opacity(0.4))
    }
}
