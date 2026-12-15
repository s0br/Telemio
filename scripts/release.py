"""Local release checks. Never submit, sign, publish or inspect account state."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import tempfile
import stat
import subprocess
import sys
import zipfile

MODEL_FILES = """
THIRD_PARTY_LICENSES.txt
TelemioFaceDetector.mlmodelc/analytics/coremldata.bin
TelemioFaceDetector.mlmodelc/coremldata.bin
TelemioFaceDetector.mlmodelc/metadata.json
TelemioFaceDetector.mlmodelc/model.mil
TelemioFaceDetector.mlmodelc/weights/weight.bin
TelemioFaceLandmarks.mlmodelc/analytics/coremldata.bin
TelemioFaceLandmarks.mlmodelc/coremldata.bin
TelemioFaceLandmarks.mlmodelc/metadata.json
TelemioFaceLandmarks.mlmodelc/model.mil
TelemioFaceLandmarks.mlmodelc/weights/weight.bin
""".split()

FIXED = """
README.md LICENSE CONTRIBUTING.md .gitignore Info.plist Package.swift Assets/Telemio.icns Assets/DeviceCheck.png
.github/workflows/verify.yml .github/ISSUE_TEMPLATE/idea.yml .github/ISSUE_TEMPLATE/bug.yml
Sources/CMotion/module.modulemap Sources/CMotion/motion.h Tools/FixtureWindow.swift
Tools/accuracy_workflow.py Tools/test_accuracy_workflow.py Tools/regression_runner.py Tools/test_regression_runner.py Tools/event_diff.py Tools/test_event_diff.py
Tools/scenario_client.py Tools/test_scenario_client.py scripts/review-scenarios.json
Tools/replay_demo.py Tools/test_replay_demo.py
engine/Cargo.toml engine/Cargo.lock engine/src/lib.rs engine/src/assignment.rs
engine/src/tests.rs engine/src/voice.rs engine/src/shoulder.rs
docs/guide.md docs/adaptive-coaching.md docs/live-delivery.md docs/reaction-signals.md docs/distribution.md docs/coverage.md docs/validation.md docs/metrics.md
docs/voice-validation.md docs/privacy.md docs/ui-journey.md docs/hardware-lab.md
docs/images/coach.png docs/images/replay.jpg docs/images/start.png docs/images/telemio.png docs/images/reactions.jpg
""".split() + ["Assets/Models/" + name for name in MODEL_FILES]
SCRIPTS = """
benchmark-recording build.sh changed_coverage.py check-abi.c check-abi.sh check-metrics.sh
check-package.sh check-timing.sh check-transcripts.sh check.sh coverage.sh coverage_report.py
deadline.py dmg.sh fixture-window.sh hardware-matrix.json icon.swift package.sh publish-release.sh recording-scale.json
release.py run-hardware run-scenarios rust-coverage.sh rust_coverage.py scenarios.json
test_changed_coverage.py test_hardware.py test_release.py test_rust_coverage.py test_scenarios.py
toolchain.sh ui-journey.sh
""".split()
# Independent of the files present in a checkout. A removed module must
# fail packaging before a missing target can silently disappear from a build.
SWIFT_MODULES = {
    "Sources/Telemio": """
Models
""".split(),
    "Sources/Telemio/Analysis": """
OrderedSoftwareDetector PinnedAnalysis ParticipantInsights RecurringSpeaker ShoulderFraming ZoomContinuity ReplayMoment
AcousticReport AcousticTurns BodyDynamics CaptionReader CoreMLFaceEngine CorrelationEngine CorrelationExport
CorrelationQuery DetectorExperiment FaceDetector FaceDynamics FocusedAnalysis LiveTranscriber
LocalTranscriber MotionEngine MotionEvent MouthSynchronization ParticipantHistory Posture
ReactionAttribution ReactionContext ReactionExtractor ReactionTimeline ResearchValidation ReviewEvent SceneContext SceneCuts SearchScope
ShoulderHistory SoftwareFaceBoxes SpeakerLinker SpeechIntervals TranscriptValidation
ValidationCoverage VoiceEngine VoiceValidation DeliveryTrend TurnTiming
""".split(),
    "Sources/Telemio/App": """
CoachStream DeliveryCoach PinController ReactionFeed ReplayIndex ReviewOptions
ActionReview Delivery Desk DeskAccess DesktopJourney Display GoalReview IntervalPlayback
LiveHardware LiveMetrics Main MetricsCommand Panels Pipeline RecordedFrameStore RecordedPosePass
RecordingMetrics ReviewContext ReviewTake ScenarioAssertions ScenarioDriver Session Signals
TranscriptCorrections UpdateChecker WorkflowJourney
""".split(),
    "Sources/Telemio/Archive": """
HistoryContract HistoryMigration HistoryProtection MeetingsClient ParticipantStore PrivateWorkspace
ReviewStore SavedSearchStore SourceIdentity TranscriptParser
""".split(),
    "Sources/Telemio/Assistant": """
AssistantApproval AssistantClient DeviceAssistant AssistantPanel AssistantSignals ChatGPTAccount ChatGPTLogin
CoachRouting OnDeviceCoach JevClient JevReview JevPanel LocalModel
""".split(),
    "Sources/Telemio/Coaching": """
CoachPolicy ConversationNudge DialogueCoach ConversationCoach MeetingLearning SalesIntelligence
GoalEvidence MeetingCoach OutcomeComparison ReviewFeedback Sales SalesAction
""".split(),
    "Sources/Telemio/Media": """
AudioAudit AudioReader ConversionProcess FFmpegAudio FFmpegVideo FrameExport LiveAccelerator
LiveSource PixelBufferSampler PlaybackAudio RollingReplay VideoReader WebMImport
""".split(),
    "Sources/Telemio/UI": """
CoachContextView CoachPromptCard MeetingLearningView ParticipantInsightsView TurnReview
ReplayRail ParticipantOverlay ParticipantBadge DeliveryStrip ReviewSettings JevSettings
CorrelationPanel FaceHUD FacialSignals HUDLayout IntervalControls LiveParticipantCrop
ManualSpeakerLink MomentExplorer MomentumStrip ParticipantDetail ParticipantTimeline ReactionEditor
ReactionLane ReviewTimeline RollingReplayView SavedSearchMenu SignalStrip SourceChooser
TelemioBanner TranscriptEditor VoiceLab WindowCursorPicker
""".split(),
    "Tests/TelemioTests": """
DeliveryCoachTests DeliveryTrendTests TurnTimingTests DeliveryStripTests ConversationNudgeTests ParticipantBadgeTests
AdaptiveIntegrationTests DialogueCoachTests OnDeviceCoachTests RecurringSpeakerTests
CoachPolicyTests CoachRoutingTests CoachingPerfTests MeetingLearningTests ParticipantInsightsTests SalesIntelligenceTests
ReplayPinTests ZoomContinuityTests ConversationCoachTests
ReactionAttributionTests ReactionContextTests ReactionLanguageTests ReactionFeedTests FacePoseJoinTests
AccuracyImprovementsTests AcousticTests ActionHistoryTests ArchiveTests AssistantTests
AudioReaderTests AudioSyncReliabilityTests AudioTrackTests BackendOptimizationTests CaptionReaderTests CoachTests
ConversionProcessTests CorrelationTests DetectorExperimentTests DetectorGroupTests FFmpegAudioTests
FFmpegVideoTests FaceDetectorTests FaceMeshTests Fixture FixtureMetricsProbeTests
GoalEvidenceRegressionTests HUDLayoutTests HUDTests HardwareTimingTests InspectorIntegrationTests
IntegrationCoverageTests KinematicTests LiveContractTests LiveHardwareOptimizationTests
LiveLifecycleTests LiveMetricsTests LiveSourceTests LiveTranscriberTests LocalModelTests
LocalTranscriberTests NativeBuffersTests MediaTests MeetingsFixtureTests MomentExplorerTests MotionTests
AssistantReviewTests JevTests FocusAndSceneReviewTests HistoryProtectionReviewTests TranscriptEdgeReviewTests
MotionTimingTests ParticipantDetailTests ParticipantHistoryTests PerformancePipelineTests
PlanA1Tests PlanA2Tests PlanA3Tests PlanA4Tests PlanA5Tests PlanB1Tests PlanB2Tests PlanB3Tests
PlanB4Tests PlanB5Tests PlanC1Tests PlanC2Tests PlanC3Tests PlanC4Tests PlanC5Tests PlanD1Tests
PlanD2Tests PlanD3Tests PlanD4Tests PostureTests PreviewSyncTests PrivacyRecoveryTests
ProviderFixtureTests ReactionJourneyTests RecordedFrameStoreTests RecordingMetricsTests
ReplayScenarioTests ResearchValidationTests ReviewContextTests ReviewFeedbackTests
ReviewIntegrationTests RollingReplayTests SalesCoachTests SalesReviewTests SearchWorkflowTests
SessionTests ShoulderHistoryTests SignalIntegrationTests SoftwareContinuityTests SourceIdentityTests
SpeakerReviewTests TimelineAudioTests TrackReentryTests TranscriptCorrectionTests
TranscriptValidationTests TuningEvidenceTests UpgradeTests ValidationCommandTests VisualHUDTests
VisualTimelineTests VoiceEngineTests VoiceValidationIntegrationTests VoiceValidationTests
WebMImportTests WorkflowJourneyTests WorkflowTests
""".split(),
}
SWIFT = [f"{folder}/{name}.swift" for folder, modules in SWIFT_MODULES.items() for name in modules]
ZIP_DATE = (1980, 1, 1, 0, 0, 0)
ARCHIVES = ("Telemio-Mac.zip", "Telemio-Source.zip")
ARTIFACTS = tuple(item for name in ARCHIVES for item in (name, name + ".sha256"))
APP = "Telemio.app"
CONTENTS = {"Info.plist", "MacOS/Telemio", "Resources/LICENSE", "Resources/Telemio.icns", "Resources/DeviceCheck.png",
            "_CodeSignature/CodeResources"} | {"Resources/" + name for name in MODEL_FILES}
OPTIONAL_CONTENTS = {"CodeResources"}
LICENSE_SHA = "8ceb4b9ee5adedde47b31e975c1d90c73ad27b6b165a1dcd80c7c545eb65b903"


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def metadata(data, tag=None):
    info = plistlib.loads(data)
    expected = dict(CFBundleIdentifier="dev.lietome.app", CFBundleDisplayName="Telemio",
                    CFBundleExecutable="Telemio", CFBundleName="Telemio",
                    CFBundleIconFile="Telemio", CFBundlePackageType="APPL",
                    LSMinimumSystemVersion="14.0")
    for key, value in expected.items():
        require(info.get(key) == value, f"Unexpected {key}")
    for reason in ("Microphone", "AudioCapture", "ScreenCapture", "SpeechRecognition"):
        key = f"NS{reason}UsageDescription"
        require(info.get(key, "").strip(), f"Missing {key}")
    version = info["CFBundleShortVersionString"]
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version), "Invalid version")
    require(re.fullmatch(r"[1-9][0-9]*", info["CFBundleVersion"]), "Invalid build")
    if tag is not None:
        require(re.fullmatch("v" + re.escape(version) + r"-alpha(?:\.[0-9]+)?", tag),
                "Alpha tag and Info.plist version differ")
    return info


def validate_files(root, names):
    result = {}
    for name in sorted(names):
        file = root / name
        require(file.is_file() and not any(p.is_symlink() for p in (file, *file.parents)),
                f"Missing file or symbolic link in {name}")
        result[name] = file
    return result


def source_files(root, clean=False):
    names = FIXED + ["scripts/" + name for name in SCRIPTS] + SWIFT
    require(len(set(names)) == len(names), "Duplicate release path")
    files = validate_files(root, names)
    # Exclude local build trees and planning documents from normal packaging.
    # In a freshly extracted archive there must be nothing else at all.
    scopes = (".",) if clean else ("Sources", "Tests", "Tools", "scripts", "engine/src", "docs", "Assets", ".github")
    for scope in scopes:
        for path in (root / scope).rglob("*"):
            name = path.relative_to(root).as_posix()
            require(not path.is_symlink(), f"Unexpected link in {name}")
            if path.is_dir():
                continue
            if not clean and (path.name == ".DS_Store" or
                              (path.parent.name == "__pycache__" and path.suffix == ".pyc")):
                continue
            require(name in files, f"Unexpected release input: {name}")
    for file in files.values():
        # A legitimate fixture may contain a bare directory prefix for a redaction test.
        data = file.read_bytes()
        require(not re.search(rb"/Users/[a-zA-Z0-9_.-]+/|/private/var/folders/[a-zA-Z0-9]+/", data),
                "Local account path in source archive")
        require(not re.search(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----", data),
                "Private key material in source archive")
    return files


def app_files(app):
    present = set()
    for file in app.rglob("*"):
        require(not file.is_symlink(), "Links are not permitted in the app")
        if not file.is_dir():
            present.add(file.relative_to(app).as_posix())
    required = {"Contents/" + name for name in CONTENTS}
    optional = {"Contents/" + name for name in OPTIONAL_CONTENTS}
    require(required <= present <= (required | optional), "Unexpected app contents")
    return validate_files(app.parent, [APP + "/" + name for name in present])


def signing_mode(details, entitlements):
    require("Identifier=dev.lietome.app" in details.splitlines(), "Unexpected signing identifier")
    if "Signature=adhoc" in details.splitlines():
        require(entitlements == {}, "Unexpected ad hoc entitlements")
        return "ad-hoc development alpha"
    require(re.search(r"^Authority=Developer ID Application: .+", details, re.M) and
            re.search(r"^CodeDirectory .*\bruntime\b", details, re.M) and
            re.search(r"^Timestamp=.+", details, re.M), "Expected timestamped Developer ID with runtime")
    require(entitlements == {"com.apple.security.device.audio-input": True},
            "Unexpected Developer ID entitlements")
    return "Developer ID (ticket requires separate validation)"


def verify_app(app):
    app_files(app)
    contents = app / "Contents"
    info = metadata((contents / "Info.plist").read_bytes())
    require(info == metadata(Path("Info.plist").read_bytes()), "Bundle and source metadata differ")
    resource_pairs = [("LICENSE", "LICENSE"), ("Assets/Telemio.icns", "Telemio.icns"), ("Assets/DeviceCheck.png", "DeviceCheck.png")]
    resource_pairs += [("Assets/Models/" + name, name) for name in MODEL_FILES]
    for source, dest in resource_pairs:
        require((contents / "Resources" / dest).read_bytes() == Path(source).read_bytes(),
                f"Stale {dest}")
    require(hashlib.sha256(Path("LICENSE").read_bytes()).hexdigest() == LICENSE_SHA, "Expected GPLv3")
    exe = contents / "MacOS/Telemio"
    require(os.access(exe, os.X_OK), "Missing executable permission")
    require(str(Path.cwd()).encode() + b"/" not in exe.read_bytes(), "Local checkout path in app")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", app], check=True)
    details = subprocess.check_output(["/usr/bin/codesign", "-d", "--verbose=4", app],
                                      stderr=subprocess.STDOUT, text=True)
    ent = subprocess.check_output(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app])
    mode = signing_mode(details, plistlib.loads(ent) if ent.strip() else {})
    if mode == "ad-hoc development alpha":
        require(not (contents / "CodeResources").exists(), "Unexpected stapled ticket in ad-hoc app")
    if os.environ.get("TELEMIO_OFFLINE") == "1":
        require(mode == "ad-hoc development alpha", "Offline rebuild must be ad hoc")
    arch = subprocess.check_output(["/usr/bin/xcrun", "lipo", "-archs", exe], text=True).strip()
    require(arch == "arm64", "Expected arm64 executable")
    build = subprocess.check_output(["/usr/bin/xcrun", "vtool", "-show-build", exe], text=True).split()
    require(build[build.index("platform") + 1] == "MACOS" and
            build[build.index("minos") + 1] == info["LSMinimumSystemVersion"], "Unexpected target")
    print(json.dumps(dict(app=info["CFBundleIdentifier"], version=info["CFBundleShortVersionString"],
                          build=info["CFBundleVersion"], arch=arch, minimumOS=info["LSMinimumSystemVersion"],
                          signature=mode, license="GPL-3.0-only"), sort_keys=True))


def archived_mode(file):
    return stat.S_IFREG | (0o755 if file.stat().st_mode & stat.S_IXUSR else 0o644)


def checksum_for(path):
    return hashlib.sha256(path.read_bytes()).hexdigest() + "  " + path.name + "\n"


def archive(path, files, create):
    digest = path.with_suffix(".zip.sha256")
    if create:
        with zipfile.ZipFile(path, "x", compression=zipfile.ZIP_DEFLATED) as output:
            for name, file in sorted(files.items()):
                entry = zipfile.ZipInfo(name, ZIP_DATE)
                entry.create_system = 3
                entry.external_attr = archived_mode(file) << 16
                output.writestr(entry, file.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)
    checksum = checksum_for(path)
    if create:
        digest.write_text(checksum)
    require(checksum == digest.read_text(), "Archive checksum mismatch")
    with zipfile.ZipFile(path) as zipped:
        require(zipped.namelist() == sorted(files), "Unexpected, duplicate or missing ZIP entries")
        require(not zipped.comment, "Unexpected archive comment")
        for name, file in files.items():
            entry = zipped.getinfo(name)
            mode = entry.external_attr >> 16
            require(mode == archived_mode(file) and entry.date_time == ZIP_DATE and
                    entry.create_system == 3 and entry.compress_type == zipfile.ZIP_DEFLATED and
                    not entry.extra and not entry.comment, f"Wrong archive metadata for {name}")
            require(entry.file_size == file.stat().st_size and zipped.read(name) == file.read_bytes(),
                    f"Archive differs from {name}")
    print(checksum, end="")


def install_pair(staged, destination, replace=os.replace):
    """Retain the exact prior pair, including source-only changes, before a swap."""
    require(staged.resolve() != destination.resolve(), "Staging and release paths must differ")
    for name in ARTIFACTS:
        item, previous = staged / name, destination / name
        require(item.is_file() and not item.is_symlink(), f"Missing staged {name}")
        require(not previous.is_symlink() and (not previous.exists() or previous.is_file()),
                f"Unexpected destination for {name}")
    for name in ARCHIVES:
        require(checksum_for(staged / name) == (staged / (name + ".sha256")).read_text(),
                "Bad staged checksum")
    prior = [name for name in ARTIFACTS if (destination / name).is_file()]
    if len(prior) == len(ARTIFACTS) and all((staged / n).read_bytes() == (destination / n).read_bytes()
                                              for n in prior):
        return None
    backup = None
    if prior:
        backup = Path(tempfile.mkdtemp(prefix="rollback.", dir=destination))
        for name in prior:
            shutil.copy2(destination / name, backup / name)
            require((backup / name).read_bytes() == (destination / name).read_bytes(), "Backup verification failed")
        print(f"Retained prior archives at {backup}")
    with tempfile.TemporaryDirectory(prefix=".swap.", dir=destination) as folder:
        work = Path(folder)
        for name in ARTIFACTS:
            shutil.copy2(staged / name, work / name)
        replaced = []
        try:
            for name in ARTIFACTS:
                replace(work / name, destination / name)
                replaced.append(name)
        except BaseException:
            for name in reversed(replaced):
                if name in prior:
                    shutil.copy2(backup / name, work / name)
                    os.replace(work / name, destination / name)
                else:
                    (destination / name).unlink()
            raise
    return backup


def main(action, name):
    if action == "tag":
        metadata(Path("Info.plist").read_bytes(), name)
    elif action == "app":
        verify_app(Path(name))
    elif action == "clean-source":
        print(f"Checked {len(source_files(Path(name), clean=True))} isolated release paths")
    elif action == "install":
        main("verify", name)
        install_pair(Path(name), Path("dist"))
    else:
        require(action in ("package", "verify"), "Expected package, verify, tag or app")
        for kind, files in (("Source", source_files(Path("."))), ("Mac", app_files(Path("dist") / APP))):
            archive(Path(name) / f"Telemio-{kind}.zip", files, action == "package")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        sys.exit(f"Release validation failed: {error}")
