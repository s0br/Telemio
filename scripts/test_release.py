import hashlib
import os
from pathlib import Path
import plistlib
from tempfile import TemporaryDirectory
import unittest
import zipfile
import release


class ReleaseTests(unittest.TestCase):
    def test_version_tag_and_identity(self):
        data = Path("Info.plist").read_bytes()
        info = release.metadata(data)
        version = info["CFBundleShortVersionString"]
        release.metadata(data, f"v{version}-alpha.1")
        for tag in ("v0.0.0-alpha.1", f"v{version}", f"v{version}-alpha-other"):
            with self.assertRaises(ValueError):
                release.metadata(data, tag)
        for key in ("CFBundleIdentifier", "CFBundleVersion", "NSMicrophoneUsageDescription"):
            with self.assertRaises(ValueError):
                release.metadata(plistlib.dumps({**info, key: ""}))
        self.assertEqual(hashlib.sha256(Path("LICENSE").read_bytes()).hexdigest(), release.LICENSE_SHA)

    def test_signatures_and_entitlements(self):
        identifier = "Identifier=dev.lietome.app\n"
        adhoc = identifier + "Signature=adhoc\n"
        developer = identifier + ("Authority=Developer ID Application: Example\n"
                                  "CodeDirectory flags=0x10000(runtime)\nTimestamp=fixture\n")
        mic = {"com.apple.security.device.audio-input": True}
        self.assertIn("development", release.signing_mode(adhoc, {}))
        self.assertIn("Developer ID", release.signing_mode(developer, mic))
        for info, ent in ((adhoc, mic), (developer, {}), (developer, {**mic, "extra": True}),
                          (developer.replace("runtime", "other"), mic),
                          (adhoc.replace("dev.lietome.app", "another"), {})):
            with self.assertRaises(ValueError):
                release.signing_mode(info, ent)

    def test_allow_list_and_symlink(self):
        with TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            listed = release.FIXED + ["scripts/" + s for s in release.SCRIPTS]
            listed += release.SWIFT
            for name in listed + ["PLAN.md"]:
                file = root / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text("fixture")
            self.assertEqual(set(listed), set(release.source_files(root)))
            with self.assertRaisesRegex(ValueError, "Unexpected release input"):
                release.source_files(root, clean=True)
            (root / "PLAN.md").unlink()
            self.assertEqual(set(listed), set(release.source_files(root, clean=True)))
            for private in ["docs/secret.txt", "scripts/backup.py", "Tests/call.mov",
                            "Sources/Telemio/App/Private.swift", "Tools/private-transcript.json"]:
                (root / private).write_text("excluded")
                with self.assertRaisesRegex(ValueError, "Unexpected release input"):
                    release.source_files(root)
                (root / private).unlink()
            for required in ["Sources/Telemio/App/ReviewTake.swift", "Sources/Telemio/Analysis/ReactionTimeline.swift",
                             "Tests/TelemioTests/PlanC4Tests.swift", "Tools/replay_demo.py", "scripts/review-scenarios.json"]:
                (root / required).unlink()
                with self.assertRaisesRegex(ValueError, "Missing file"):
                    release.source_files(root)
                (root / required).write_text("fixture")
            (root / "LICENSE").write_text("/Users/" + "fixture/private")
            with self.assertRaisesRegex(ValueError, "account path"):
                release.source_files(root)
            (root / "LICENSE").unlink()
            (root / "LICENSE").symlink_to(root / "PLAN.md")
            with self.assertRaises(ValueError):
                release.source_files(root)

    def test_app_files_allows_optional_stapled_ticket(self):
        with TemporaryDirectory() as directory:
            app = Path(directory).resolve() / release.APP
            for name in release.CONTENTS:
                file = app / "Contents" / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(b"fixture")
            base = set(release.app_files(app))
            self.assertEqual(base, {f"{release.APP}/Contents/{name}" for name in release.CONTENTS})
            ticket = app / "Contents/CodeResources"
            ticket.write_bytes(b"stapled-ticket")
            stapled = set(release.app_files(app))
            self.assertEqual(stapled, base | {f"{release.APP}/Contents/CodeResources"})
            stray = app / "Contents/Extra.txt"
            stray.write_bytes(b"unexpected")
            with self.assertRaisesRegex(ValueError, "Unexpected app contents"):
                release.app_files(app)
            stray.unlink()
            (app / "Contents/Info.plist").unlink()
            with self.assertRaisesRegex(ValueError, "Unexpected app contents"):
                release.app_files(app)

    def test_archive_rejects_modified_bytes_and_unlisted_members(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "tool"
            source.write_text("fixture")
            source.chmod(0o755)
            files = {"scripts/tool": source}
            path = root / "test.zip"
            release.archive(path, files, True)
            release.archive(path, files, False)
            source.write_text("changed")
            with self.assertRaises(ValueError):
                release.archive(path, files, False)
            source.write_text("fixture")
            with zipfile.ZipFile(path, "a") as output:
                output.writestr("../outside", "invalid")
            with self.assertRaisesRegex(ValueError, "checksum"):
                release.archive(path, files, False)
            path.with_suffix(".zip.sha256").write_text(
                hashlib.sha256(path.read_bytes()).hexdigest() + "  test.zip\n")
            with self.assertRaisesRegex(ValueError, "ZIP entries"):
                release.archive(path, files, False)

    def test_archive_bytes_ignore_mtime_order_and_umask(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            a, b = root / "a", root / "b"
            a.write_bytes(b"one")
            b.write_bytes(b"two")
            a.chmod(0o700)
            b.chmod(0o600)
            release.archive(root / "original.zip", {"b": b, "a": a}, True)
            os.utime(a, (123456789, 123456789))
            a.chmod(0o755)
            b.chmod(0o644)
            release.archive(root / "repack.zip", {"a": a, "b": b}, True)
            self.assertEqual((root / "original.zip").read_bytes(), (root / "repack.zip").read_bytes())
            with zipfile.ZipFile(root / "original.zip") as archive:
                self.assertEqual(archive.namelist(), ["a", "b"])
                self.assertEqual(archive.getinfo("a").date_time, release.ZIP_DATE)
                self.assertEqual(archive.getinfo("a").external_attr >> 16, 0o100755)

    def test_rollback_includes_source_only_changes_and_recovers_partial_swap(self):
        def stage(root, version):
            root.mkdir()
            for name in release.ARCHIVES:
                (root / name).write_text(version if "Source" in name else "unchanged binary")
                (root / (name + ".sha256")).write_text(release.checksum_for(root / name))

        def read(root):
            return {name: (root / name).read_bytes() for name in release.ARTIFACTS}

        with TemporaryDirectory() as directory:
            root = Path(directory)
            old, new = root / "dist", root / "staged"
            stage(old, "version 1")
            stage(new, "version 2")
            first = read(old)
            retained = release.install_pair(new, old)
            self.assertEqual(read(retained), first)
            self.assertEqual(read(old), read(new))
            self.assertIsNone(release.install_pair(new, old))
            self.assertEqual(len(list(old.glob("rollback.*"))), 1)

            def interrupted(source, destination):
                if source.name == release.ARTIFACTS[-1]:
                    raise OSError("injected failure")
                os.replace(source, destination)

            with self.assertRaisesRegex(OSError, "injected failure"):
                release.install_pair(retained, old, replace=interrupted)
            self.assertEqual(read(old), read(new))
            self.assertEqual(read(retained), first)
            release.install_pair(retained, old)
            self.assertEqual(read(old), first)
            (new / release.ARCHIVES[0]).write_bytes(b"changed after verification")
            with self.assertRaisesRegex(ValueError, "checksum"):
                release.install_pair(new, old)
            self.assertEqual(read(old), first)
