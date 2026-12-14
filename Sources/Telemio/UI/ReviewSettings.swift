import SwiftUI

struct ReviewSettings: View {
    @ObservedObject var s: Session

    var body: some View {
        VStack(spacing: 14) {
            Picker("Settings", selection: $s.settingsTab) {
                Text("Coaching").tag(0)
                Text("Performance").tag(1)
                Text("This Mac").tag(2)
                Text("Jev").tag(3)
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    if s.settingsTab == 0 {
                        Text("Real-time coaching").font(.headline)
                        Toggle("Show real-time coaching", isOn: $s.options.coachNow)
                            .accessibilityIdentifier("coach.enabled")
                        Toggle("Coach my voice and turn timing", isOn: $s.options.deliveryCoaching)
                            .disabled(!s.options.coachNow || !s.options.audioContext)
                            .accessibilityIdentifier("coach.delivery")
                        Text("Choose Microphone before a live call for rhythm and pitch cues. Add App audio for overlaps and reply timing. All analysis stays on this Mac.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Picker("Prompt frequency", selection: $s.options.coachFrequency) {
                            ForEach(CoachPolicy.Frequency.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                        }.pickerStyle(.segmented).disabled(!s.options.coachNow)
                        Toggle("Use Apple Intelligence to refine the question", isOn: $s.options.localCoaching)
                            .disabled(!s.options.coachNow || (!DeviceAssistant.available && !s.options.localCoaching))
                            .accessibilityIdentifier("coach.local")
                        Text(DeviceAssistant.available
                             ? "Only the cited turns and goal are used on this Mac. The first suggestion appears immediately. No cloud fallback."
                             : "Apple Intelligence is unavailable. Local coaching still works.")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("Adapt questions using my saved ratings", isOn: $s.options.personalCoaching)
                            .accessibilityIdentifier("coach.adapt")
                        Text("After at least three distinct reviews, consistently unhelpful topics get different wording.")
                            .font(.caption).foregroundStyle(.secondary)
                        Picker("Live captions", selection: $s.options.speechMode) {
                            ForEach(LiveTranscriber.Mode.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                        }.pickerStyle(.segmented).accessibilityIdentifier("coach.speech")
                        Text("Applies to the next capture. Shorter windows deliver questions sooner but can split a thought. Continuous speech limits are 5, 8 and 14 seconds.")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("Show coaching on the floating call overlay", isOn: $s.options.coachOnCall)
                            .disabled(!s.options.coachNow).accessibilityIdentifier("coach.callOverlay")
                        Text("Coaching runs on this Mac. Enable app audio and local transcription before a call, or log quotes yourself. Screen sharing can expose floating prompts.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Divider()
                        Picker("Timeline", selection: $s.options.timeline) {
                            ForEach(ReviewOptions.Timeline.allCases, id:\.self) { Text($0.rawValue) }
                        }
                        Text("Sales coach connects the conversation to a question you can ask. Observations lists individual movements and pauses.")
                            .foregroundStyle(.secondary)
                        Toggle("Include nearby visual changes as context", isOn: $s.options.visualContext)
                        Toggle("Use audio context for pauses and delivery", isOn: $s.options.audioContext)
                        Toggle("Show reaction cues on participants and timeline", isOn: $s.options.showReactions)
                        Toggle("Suggest speakers using lip movement and audio", isOn: $s.options.suggestSpeakers)
                            .disabled(!s.options.showReactions || (s.mode == .live && !s.liveEnded))
                        Text("Speaker? marks an uncertain match for one turn. Live matching needs app audio and on-device transcription at capture start. A visible change alone cannot establish a feeling.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Toggle("Meeting goals", isOn: $s.goalsEnabled)
                        Divider()
                        Text("Participant overlays").font(.headline)
                        Toggle("Face boxes",isOn:$s.options.frames)
                        Toggle("Labels and pin status",isOn:$s.options.labels)
                        Text("Use Diagnostics for individual measurements and detector status.").foregroundStyle(.secondary)
                    } else if s.settingsTab == 1 {
                        performance
                    } else if s.settingsTab == 3 {
                        JevSettings()
                    } else {
                        hardware
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(6)
            }.frame(height:400)
            Divider()
            HStack {
                if s.settingsTab != 3 {
                    Button("Restore defaults") { s.options = ReviewOptions(); s.check = nil }
                }
                Spacer()
                Text(s.settingsTab == 3 ? "Save changes using Save Jev settings" : "Preferences save on this Mac").foregroundStyle(.secondary)
            }
        }.toggleStyle(.switch).controlSize(.small)
            .onChange(of: s.settingsTab) { _,value in if value == 2 && s.check == nil { s.checkMac() } }
    }

    private var performance: some View {
        let plan = s.options.configuration()
        return VStack(alignment:.leading,spacing:14) {
            Text("Recording index").font(.headline)
            Picker("Speed",selection:$s.options.speed) {
                ForEach(ReviewOptions.Speed.allCases,id:\.self) { Text($0.rawValue) }
            }.pickerStyle(.segmented).labelsHidden()
            Text(FaceDetector.supportsSurfaces
                 ? "Up to \(plan.rectWorkers) face location and \(plan.landmarkWorkers) landmark workers."
                 : "Up to \(plan.softwareWorkers) CPU workers for face tracking. Vision image surfaces are unavailable.")
            Text("All modes keep every frame. The queue shrinks for large images. A paused selection gets its own native crop.")
                .foregroundStyle(.secondary)
            Picker("Vision preference", selection: $s.options.device) {
                ForEach(FaceDetector.ComputePreference.allCases, id:\.self) { Text($0.name) }
            }.onChange(of: s.options.device) { _,_ in s.check = nil }
            Text("Vision chooses automatically for unsupported requests. Check This Mac for the devices each stage accepts.").foregroundStyle(.secondary)
            Toggle("Analyze upper body when opening recordings",isOn:$s.options.posture)
            Text("Changes apply to the next recording. They never restart the current scan.").foregroundStyle(HUDStyle.aqua)
            if s.mode == .recording {
                Divider()
                Text("Current recording  ·  \(s.scanOptions.speed.rawValue)  ·  \(s.scanOptions.device.name)").font(.headline)
                Toggle("Upper body for this recording",isOn: Binding(get:{s.postureEnabled},set:s.togglePosture))
            }
        }
    }

    private func readout(_ label: String, _ check: MacCheck.Stage) -> some View {
        VStack(alignment:.leading, spacing:3) {
            HStack {
                Text(label).fontWeight(.semibold)
                Spacer()
                Text(check.result).foregroundStyle((check.count ?? 0)>0 ? HUDStyle.aqua : HUDStyle.gold)
            }
            Text("Supported  ·  " + (check.supported.isEmpty ? "Unknown" : check.supported.joined(separator:", ")) +
                 "      Requested  ·  " + check.requested).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var hardware: some View {
        if let m = s.speechMetrics {
            Text("Speech · \(m.mode.rawValue.capitalized) · \(m.finalTurns) final turns").font(.headline)
            Text(String(format: "Last window %.2f s · queued audio %.2f s", m.lastAudioSeconds, m.lastBacklogSeconds))
            if let ms = m.lastFinalizeMS {
                Text(String(format: "Recognition after closing window %.0f ms", ms))
            }
        }
        if s.options.localCoaching {
            Text("Apple Intelligence · " + s.guidance.modelStatus).font(.callout)
        }
        if let ms = s.guidance.lastProcessingMS {
            Text(String(format: "Local question processing %.1f ms", ms)).monospacedDigit()
            Text("Excludes speech recognition, optional model refinement and display delay.").font(.caption).foregroundStyle(.secondary)
        }
        if let check = s.check {
            Text("\(check.processors) CPU cores   ·   Metal  \(check.metal ?? "unavailable")").font(.headline)
            readout("Face location",check.rectangles)
            readout("Facial landmarks",check.landmarks)
            readout("Shoulders",check.shoulders)
            if !check.surfaces {
                Text("Image surfaces unavailable. Software tracking is active.").foregroundStyle(HUDStyle.gold)
            }
            Text("Device support does not measure utilization. This test uses a local NASA Goddard interview still.").foregroundStyle(.secondary)
        }
        if s.mode == .recording {
            Divider()
            let v = s.recordingMetrics.video
            Text("Recording  ·  \(v.frames) frames  ·  \(v.landmarkSamples) landmark samples  ·  \(v.poseObservations) poses")
            if let fps = v.framesPerSecond {
                Text(String(format:"Indexed %.1f frames/s",fps)).monospacedDigit()
            }
            if let decoder = v.decoder { Text("Decoder · " + decoder).foregroundStyle(.secondary) }
            if v.boxesOnly {
                Text("Recording backend · software face tracking").foregroundStyle(HUDStyle.gold)
            } else if v.frames > 0 {
                Text("Recording backend · \(CoreMLFaceEngine.isAvailable ? "CoreML + Metal" : "Vision") · " + s.activeDevice.name)
            }
            if v.poseRequests > 0 {
                Text("\(v.matchedShoulders) matched shoulder readings  ·  \(v.cropMatches) from \(v.cropRequests) closer views")
            }
            if v.poseFailures > 0 { Text("Upper body unavailable · \(v.poseFailures) request failures").foregroundStyle(HUDStyle.gold) }
        }
        Button(s.checkingDevice ? "Checking…" : "Run device test", action: s.checkMac).disabled(s.checkingDevice)
        Divider()
        updatesSection
    }

    @ViewBuilder private var updatesSection: some View {
        let installed = UpdateChecker.currentVersion()
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Software updates").font(.headline)
                Spacer()
                Text("Installed · v\(installed.description)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Text("Manual only. Telemio never checks for updates in the background or sends meeting data. Downloads are verified by SHA-256 and code signature before replacing the app.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            switch s.updateState {
            case .idle:
                Button("Check for updates") { s.checkForUpdates() }
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking for releases…").foregroundStyle(.secondary)
                }
            case .upToDate(_, let latest):
                HStack(spacing: 10) {
                    Text("Telemio is up to date (\(latest.tag)).").foregroundStyle(HUDStyle.aqua)
                    Spacer()
                    Button("Check again") { s.checkForUpdates() }
                }
            case .available(_, let latest):
                VStack(alignment: .leading, spacing: 8) {
                    Text("Update available · \(latest.tag)").fontWeight(.semibold).foregroundStyle(HUDStyle.aqua)
                    if !latest.notes.isEmpty {
                        Text(String(latest.notes.prefix(240))).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        Button("Update & relaunch") { s.installAvailableUpdate() }
                            .buttonStyle(.borderedProminent)
                        if let dmg = latest.downloadArtifact {
                            Button("Download \(dmg.filename.hasSuffix(".dmg") ? "DMG" : "ZIP")") {
                                NSWorkspace.shared.open(dmg.url)
                            }
                        }
                        Button("Release notes") { NSWorkspace.shared.open(latest.releaseURL) }
                    }
                }
            case .downloading(let latest, let progress):
                VStack(alignment: .leading, spacing: 4) {
                    Text("Downloading \(latest.tag)… \(Int((progress * 100).rounded()))%").monospacedDigit()
                    ProgressView(value: progress)
                }
            case .verifying(let latest):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Verifying SHA-256 checksum and signature for \(latest.tag)…")
                }
            case .installing(let latest):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Installing \(latest.tag) and relaunching…")
                }
            case .downloadedToDownloads(_, let message):
                Text(message).foregroundStyle(HUDStyle.aqua).fixedSize(horizontal: false, vertical: true)
            case .failed(let message):
                VStack(alignment: .leading, spacing: 6) {
                    Text(message).foregroundStyle(HUDStyle.gold).fixedSize(horizontal: false, vertical: true)
                    Button("Try again") { s.checkForUpdates() }
                }
            }
        }
    }
}
