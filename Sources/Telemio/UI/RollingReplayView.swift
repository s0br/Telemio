import AVFoundation
import SwiftUI

/// Keep the output node disconnected until sound is explicitly selected.
/// Queue 200–400 ms of audio and drive video from the node's sample clock.
@MainActor
private final class RollingAudioOutput {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private var scheduled = 0
    private let source: RollingReplay
    private let channel: RollingReplay.Sound
    private let start: Double
    private let limit: Int

    init?(_ source: RollingReplay, channel: RollingReplay.Sound, from start: Double, to end: Double) {
        let rate = Double(RollingReplay.sampleRate)
        guard source.channels.contains(channel), channel != .muted,
              let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return nil }
        self.format = format
        self.source = source
        self.channel = channel
        self.start = start
        self.limit = Int(((end - start) * rate).rounded())
        let output = engine.outputNode.outputFormat(forBus: 0)
        guard output.channelCount > 0, output.sampleRate > 0 else { return nil }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            enqueue(after: 0)
            guard scheduled > 0 else { engine.stop(); return nil }
            node.play()
        } catch {
            engine.stop()
            return nil
        }
    }

    private func enqueue(after elapsed: Int) {
        let packet = RollingReplay.sampleRate / 5
        while scheduled < limit && scheduled - elapsed < packet {
            let count = min(packet, limit - scheduled)
            let time = start + Double(scheduled) / format.sampleRate
            guard let samples = source.audio(channel, at: time, count: count),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channel = buffer.floatChannelData?[0] else { break }
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { p in
                if let base = p.baseAddress { channel.update(from: base, count: p.count) }
            }
            node.scheduleBuffer(buffer)
            scheduled += count
        }
    }

    func elapsed() -> Double? {
        guard source.isActive, engine.isRunning, let now = node.lastRenderTime,
              let position = node.playerTime(forNodeTime: now), position.sampleRate > 0 else { return nil }
        let elapsed = max(0, Double(position.sampleTime) / position.sampleRate)
        enqueue(after: Int(elapsed * format.sampleRate))
        return elapsed
    }

    func stop() {
        node.stop()
        engine.stop()
    }
}

@MainActor
private final class RollingPlayer: ObservableObject {
    @Published private(set) var window: RollingReplay.Window?
    @Published private(set) var position = 0.0
    @Published private(set) var picture: CGImage?
    @Published private(set) var frame: AnalysisFrame?
    @Published private(set) var history: [AnalysisFrame] = []
    @Published private(set) var playing = false
    @Published private(set) var notice = ""
    @Published var sound = RollingReplay.Sound.muted {
        didSet { pause(); notice = "" }
    }
    private var audio: RollingAudioOutput?
    private var playback: (source: RollingReplay, id: UUID)?
    private var began = 0.0
    private var start = 0.0
    private var end = 0.0
    private var revision = UUID()

    func seek(_ time: Double) {
        guard time.isFinite, let range = window?.range else { return }
        pause()
        position = min(range.upperBound, max(range.lowerBound, time))
        if frame?.time != position { clearPicture() }
    }

    func toggle(_ replay: RollingReplay) {
        if playing { pause(); return }
        guard let range = window?.range, replay.isActive else { return }
        end = range.upperBound
        start = end - position < 0.05 ? range.lowerBound : position
        guard end > start else { return }
        let id = UUID()
        guard replay.claimPlayback(id, sound: sound, cancel: { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.cancelPlayback(id) }
            } else {
                Task { @MainActor in self?.cancelPlayback(id) }
            }
        }) else {
            notice = "Replay is already playing or this source is unavailable."
            return
        }
        playback = (replay, id)
        position = start
        notice = ""
        if sound != .muted {
            audio = RollingAudioOutput(replay, channel: sound, from: start, to: end)
            if audio == nil { notice = "Audio output unavailable. Playing muted." }
        }
        began = CACurrentMediaTime()
        playing = true
    }

    private func cancelPlayback(_ id: UUID) {
        guard let playback, playback.id == id else { return }
        if playback.source.isActive {
            pause()
            sound = .muted
            notice = "The selected audio source became unavailable. Replay paused."
        } else {
            clear()
        }
    }

    func pause() {
        revision = UUID()
        audio?.stop()
        audio = nil
        if let playback { playback.source.releasePlayback(playback.id) }
        playback = nil
        playing = false
    }

    func clear() {
        pause()
        clearPicture()
        window = nil
    }

    private func clearPicture() {
        picture = nil
        frame = nil
        history = []
    }

    /// A single sequential task decodes only the current frame. A scrub or a
    /// dismissal invalidates any decode still in progress. Pausing does not
    /// pin a snapshot past the moving retention window.
    private var requested: Double?

    func run(_ replay: RollingReplay, target: Double?) async {
        requested = target
        defer { clear() }
        while replay.isActive && !Task.isCancelled {
            await tick(replay)
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
        }
    }

    private func tick(_ replay: RollingReplay) async {
        guard let current = replay.window() else {
            if window != nil { clear() }
            return
        }
        if !replay.channels.contains(sound) {
            sound = .muted
            notice = "The selected audio source became unavailable. Replay paused."
        }
        let range = current.range
        var playFromTurn = false
        if window == nil {
            if let target = requested {
                if range.contains(target) {
                    position = max(range.lowerBound, target - 1.5)
                    playFromTurn = range.upperBound - position >= 0.05
                } else {
                    position = range.lowerBound
                    notice = "The requested moment has left the rolling buffer."
                }
                requested = nil
            } else { position = max(range.lowerBound, range.upperBound - 7) }
        }
        window = current
        if playFromTurn { toggle(replay) }
        if playing {
            let wall = CACurrentMediaTime() - began
            var elapsed = wall
            if let output = audio {
                let measured = output.elapsed()
                if let measured, abs(measured - wall) < 0.6 {
                    elapsed = measured
                } else if wall < 0.6 {
                    elapsed = 0
                } else {
                    output.stop()
                    audio = nil
                    notice = "Audio output interrupted. Playing muted."
                }
            }
            position = min(end, start + elapsed)
            if position >= end { pause() }
        }
        position = max(position, range.lowerBound)
        guard let next = replay.frame(at: position) else {
            if picture != nil { clearPicture() }
            return
        }
        guard next.time != frame?.time else { return }
        let request = revision
        let decoded = await Task.detached(priority: .userInitiated) { next.image() }.value
        guard !Task.isCancelled, revision == request, replay.isActive,
              replay.frame(at: next.time)?.time == next.time else { return }
        guard let decoded else { clearPicture(); return }
        picture = decoded
        frame = next.analysis
        history = replay.history(at: next.time)
    }
}

struct RollingReplayView: View {
    let replay: RollingReplay
    var target: Double? = nil
    @StateObject private var player = RollingPlayer()
    @Environment(\.dismiss) private var dismiss
    @State private var hud = true

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Label("Instant replay", systemImage: "gobackward.15").font(.title2.weight(.semibold))
                Spacer()
                Toggle("HUD", isOn: $hud).toggleStyle(.switch).controlSize(.small)
                Button("Done") { player.clear(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            GeometryReader { proxy in
                ZStack {
                    Color.black
                    if let image = player.picture {
                        let scale = min(proxy.size.width / CGFloat(image.width), proxy.size.height / CGFloat(image.height))
                        Image(decorative: image, scale: 1).resizable()
                            .overlay {
                                if hud {
                                    FaceHUD(frame: player.frame, history: player.history, selected: nil, showDetails: true)
                                }
                            }
                            .frame(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                    } else {
                        Text(player.window == nil ? "Waiting for captured frames…" : "No video sample at this time")
                            .foregroundStyle(HUDStyle.secondary)
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 10))
            }.frame(height: 390)
            if let window = player.window {
                let lower = window.range.lowerBound, upper = window.range.upperBound
                HStack(spacing: 14) {
                    Button { player.toggle(replay) } label: {
                        Image(systemName: player.playing ? "pause.fill" : "play.fill")
                            .foregroundStyle(.black).frame(width: 34, height: 34)
                            .background(HUDStyle.aqua, in: Circle())
                    }.buttonStyle(.plain).keyboardShortcut(.space, modifiers: [])
                        .accessibilityLabel(player.playing ? "Pause replay" : "Play replay")
                    Text(HUDTime.precise(player.position)).monospacedDigit()
                    Slider(value: Binding(get: { player.position }, set: player.seek),
                           in: lower...max(upper, lower + 0.001))
                        .accessibilityLabel("Replay position")
                    Button("Latest") { player.seek(upper) }
                    if replay.channels.count > 1 {
                        Picker("Sound", selection: $player.sound) {
                            ForEach(replay.channels) { channel in Text(channel.rawValue).tag(channel) }
                        }.labelsHidden().frame(width: 110)
                    }
                }
                HStack {
                    Text("\(HUDTime.precise(lower)) – \(HUDTime.precise(upper))  ·  \(window.count) frames")
                    if window.dropped > 0 { Text("·  \(window.dropped) replay skips") }
                    Spacer()
                    Text(String(format: "%.1f s behind live", max(0, upper - player.position))).foregroundStyle(HUDStyle.aqua)
                }.font(.caption.monospacedDigit()).foregroundStyle(HUDStyle.secondary)
            }
            if !player.notice.isEmpty { Text(player.notice).foregroundStyle(HUDStyle.gold) }
            Text("The last 15 seconds roll forward while paused. Stopping capture clears replay."
                 + (replay.channels.count > 1 ? " Use headphones to keep playback out of the call." : ""))
                .font(.callout).foregroundStyle(HUDStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20).frame(width: 780).background(HUDStyle.panel).tint(HUDStyle.aqua)
        .task { await player.run(replay, target: target) }
        .onDisappear { player.clear() }
    }
}
