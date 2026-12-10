import hashlib
import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

SCRIPTS = Path(__file__).resolve().parents[1] / "Scripts"
sys.path.insert(0, str(SCRIPTS))


def load(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


signing, publishing = load("sign-release"), load("publish-release")


class ReleaseAssetTests(unittest.TestCase):
    def test_tampered_apple_intermediate_is_never_imported(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(signing, "run") as command:
            directory = Path(temp)
            for name in signing.INTERMEDIATE_CERTIFICATES:
                (directory / name).write_bytes(b"tampered certificate")
            with self.assertRaisesRegex(RuntimeError, "SHA-256 mismatch"):
                signing.install_intermediates("unused-test-keychain", directory)
            command.assert_not_called()

    def test_distribution_removes_debugger_access_and_preserves_app_permissions(self):
        original = {
            "com.apple.security.get-task-allow": True,
            "get-task-allow": True,
            "com.apple.security.device.audio-input": True,
            "com.apple.security.app-sandbox": True,
        }
        self.assertEqual(signing.distribution_entitlements(original), {
            "com.apple.security.device.audio-input": True,
            "com.apple.security.app-sandbox": True,
        })
        self.assertTrue(original["com.apple.security.get-task-allow"])

    def test_signing_is_inside_out_and_includes_privileged_helper(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / "Super.app"
            nested = app / "Contents/PlugIns/Finder.appex"
            helper = app / "Contents/MacOS/SuperPrivilegedHelper"
            executable = nested / "Contents/MacOS/Finder"
            for binary in (helper, executable):
                binary.parent.mkdir(parents=True, exist_ok=True)
                binary.write_bytes(b"\xcf\xfa\xed\xfe" + b"fixture")
            targets = signing.signing_targets(app)
            self.assertLess(targets.index(executable), targets.index(nested))
            self.assertLess(targets.index(helper), targets.index(app))
            self.assertEqual(targets[-1], app)

    def test_archives_reject_path_traversal_and_extra_apps(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "app.zip"
            for name in ("../escape", "/tmp/escape", "Other.app/Contents/Info.plist"):
                with zipfile.ZipFile(path, "w") as archive:
                    archive.writestr(name, "fixture")
                with self.assertRaises(ValueError):
                    signing.validate_archive(path, "Super.app")
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("Super.app/Contents/Info.plist", "fixture")
                archive.writestr("__MACOSX/._Super.app", "metadata")
            signing.validate_archive(path, "Super.app")

    def test_publication_requires_exact_assets_and_matching_digests(self):
        with tempfile.TemporaryDirectory() as temp:
            files = [Path(temp) / name for name in ("Super.zip", "Snap.zip")]
            for path in files:
                path.write_bytes(path.name.encode())
            release = {"assets": [{"name": path.name, "size": path.stat().st_size, "digest": "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest(), "state": "uploaded"} for path in files]}
            publishing.verify_assets(release, files)
            files[0].write_bytes(b"tampered")
            with self.assertRaisesRegex(RuntimeError, "verification"):
                publishing.verify_assets(release, files)
            with self.assertRaisesRegex(RuntimeError, "exactly"):
                publishing.verify_assets({"assets": release["assets"][:1]}, files)

    def plan(self, build, published, notes, draft=False):
        releases = [{"tag_name": tag, "draft": draft, "prerelease": False} for tag in published]
        self.asked = []
        return publishing.make_plan(build, releases, lambda tag: self.asked.append(tag) or notes)

    def test_only_changed_apps_are_rebuilt_with_their_own_notes(self):
        plan = self.plan(64, ["v0.0.62", "v0.0.63"], [("Super", "- Faster startup."), ("Super", "- Clearer labels.")])
        self.assertEqual(plan["apps"], ["Super"])
        self.assertEqual(plan["notes"], {"Super": ["Faster startup.", "Clearer labels."]})
        self.assertEqual((plan["version"], plan["build"], plan["previous_tag"], plan["skip"]), ("0.0.64", 64, "v0.0.63", False))

    def test_notes_start_at_the_last_published_release(self):
        # 0.0.64 failed, so its notes are still unpublished when 0.0.65 runs.
        notes = [("Snap", "- Fix crop."), ("Super", "- Fix pill.")]
        self.assertEqual(self.plan(65, ["v0.0.63"], notes)["apps"], ["Snap", "Super"])
        self.assertEqual(self.asked, ["v0.0.63"])
        self.assertFalse(self.plan(65, ["v0.0.65"], notes, draft=True)["skip"])

    def test_published_or_unchanged_versions_are_skipped(self):
        self.assertTrue(self.plan(64, ["v0.0.65"], [("Snap", "- Fix crop.")])["skip"])
        self.assertTrue(self.plan(66, ["v0.0.65"], [])["skip"])

    def test_versions_continue_from_the_releases_before_this_workflow(self):
        self.assertEqual(publishing.release_build("1"), 64)
        with self.assertRaises(ValueError):
            publishing.release_build("0")

    def test_items_from_the_former_repository_name_link_here(self):
        self.assertEqual(
            publishing.in_repository("https://github.com/o/old/releases/download/v0.0.62/Snap.zip", "o/new"),
            "https://github.com/o/new/releases/download/v0.0.62/Snap.zip",
        )

    def test_appcast_items_round_trip_and_escape_notes(self):
        item = {
            "title": "Snap 0.0.62", "pubDate": "Thu, 10 Dec 2026 15:00:00 +0000", "version": "62",
            "shortVersion": "0.0.62", "minimumSystemVersion": "26.0",
            "description": publishing.notes_html(["Copy <svg> & `code`."]),
            "url": "https://github.com/o/r/releases/download/v0.0.62/Snap-0.0.62-macOS-arm64.zip",
            "length": "10", "signature": "c2lnbmF0dXJl",
        }
        self.assertIn("&lt;svg&gt; &amp; <code>code</code>", item["description"])
        older = dict(item, version="61", shortVersion="0.0.61")
        xml = publishing.render_appcast("Snap", "o/r", [item, older])
        self.assertEqual(publishing.parse_appcast(xml), [item, older])
        self.assertIn('sparkle:edSignature="c2lnbmF0dXJl"', xml)

    def test_publication_refuses_forbidden_strings_without_printing_them(self):
        with tempfile.TemporaryDirectory() as temp:
            archive = Path(temp) / "Snap.zip"
            with zipfile.ZipFile(archive, "w") as zipped:
                zipped.writestr("Snap.app/Contents/Info.plist", "Owner: Person@Example.org".encode("utf-16-le"))
            with self.assertRaises(RuntimeError) as raised:
                publishing.check_forbidden([archive], ["clean"], ["person@example.org"])
            self.assertNotIn("example", str(raised.exception).lower())
            publishing.check_forbidden([archive], ["clean"], ["someone@else.test"])


if __name__ == "__main__":
    unittest.main()
