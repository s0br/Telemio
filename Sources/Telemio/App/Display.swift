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
            let prompt = session.options.coachNow && session.options.coachOnCall && !session.diagnostics
                ? session.guidance.prompt(session) : nil
            let regions = LiveHUDRegions(size: geo.size, goals: session.goalsEnabled || prompt != nil,
                                         captions: session.recognizeCaptions || session.transcribeApp,
                                         streams: (session.appAudio ? 1 : 0) + (session.micAudio ? 1 : 0),
                                         faces: session.currentFrame?.faces ?? [])
            ZStack(alignment: .bottom) {
                if !session.diagnostics {
                    ParticipantOverlay(s:session,frame:session.currentFrame,bottomInset:regions.bottomInset, floating:true)
                } else if session.showHUD {
                    FaceHUD(frame: session.currentFrame, history: session.trace,
                            selected: session.selected, showDetails: session.showDetails,
                            bottomInset: regions.bottomInset, protected: regions.audio.map { [$0] } ?? [])
                }
                if session.diagnostics, let audio = regions.audio {
                    let layout = regions.stacked ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
                    layout {
                        if session.appAudio {
                            SignalStrip(title: "App mix", trace: session.voice, time: session.time, compact: true)
                                .frame(width: 148, height: 40)
                        }
                        if session.micAudio {
                            SignalStrip(title: "Mic on", trace: session.microphone, time: session.time, compact: true)
                                .frame(width: 148, height: 40)
                        }
                    }
                    .padding(9).background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 8))
                    .position(x: audio.midX, y: audio.midY)
                }
                #if DEBUG
                if let lit = session.hardwareFlashLit {
                    Rectangle().fill(lit ? Color.white : Color.black)
                        .frame(width: 58, height: 58).position(x: 48, y: 48).accessibilityHidden(true)
                }
                #endif
                if regions.showGoal, let prompt {
                    CoachOverlayBanner(prompt: prompt).padding(.horizontal, 10).padding(.bottom, regions.goalOffset)
                } else if regions.showGoal {
                    MomentumStrip(snapshot: session.coach, time: session.time, goal: session.goal,
                                  onSeek: { _ in }).frame(height: 90).padding(.horizontal, 10).padding(.bottom, regions.goalOffset)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }.background(OverlayDrawProbe(timing: session.capture.overlayTiming, stamp: session.currentFrame?.time))
            .preferredColorScheme(.dark).allowsHitTesting(false)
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
            let viewport = HUDViewport.fit(aspect: s.aspect, in: geo.size)
            let displayed = s.stageFrame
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
                #if DEBUG
                if let p = s.previewClick, s.exportImage != nil {
                    Image(systemName: "hand.point.up.left.fill").font(.system(size:29))
                        .foregroundStyle(.white).shadow(color:.black,radius:3)
                        .position(x: p.x*viewport.width+10,y:p.y*viewport.height+11)
                }
                #endif
            }.frame(width: viewport.width, height: viewport.height).clipShape(RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
                .onTapGesture { point in
                    let location = CGPoint(x: point.x + viewport.minX, y: point.y + viewport.minY)
                    if let id = HUDViewport.track(at: location, in: viewport, faces: displayed?.faces ?? []) {
                        s.inspectTrack(id)
                    } else if s.mode == .recording, !viewport.isEmpty, let displayed,
                              let id = displayed.zoomHit(CGPoint(x:point.x/viewport.width,y:point.y/viewport.height)) {
                        s.inspectTrack(id)
                    } else if s.mode == .recording && !s.playing && displayed == nil && !viewport.isEmpty {
                        s.pickAheadOfIndex(CGPoint(x: point.x/viewport.width, y: point.y/viewport.height))
                    } else { s.togglePlayback() }
                }
                .overlay {
                    if !s.diagnostics && !s.seekPending && !s.liveEnded {
                        ParticipantOverlay(s:s,frame:displayed)
                    } else if s.diagnostics && s.showHUD {
                        FaceHUD(frame: displayed, history: s.trace, selected: s.selected, showDetails: s.showDetails,
                                reviewedCue: s.reviewedHUDCue)
                            .allowsHitTesting(false)
                    }
                }
                .position(x: viewport.midX, y: viewport.midY)
        }.background(Color.black.opacity(0.4))
    }
}
