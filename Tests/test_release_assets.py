import hashlib
import importlib.util
import json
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


signing, publishing = load("sign-release"), load("public-release")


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

    def request(self, version, notes):
        return {"version": version, "build": int(version.rsplit(".", 1)[1]), "source_commit": "a" * 40, "notes": notes}

    def test_only_changed_apps_are_rebuilt_with_their_own_notes(self):
        requests = [
            self.request("0.0.62", {"Super": ["Faster dictation startup."]}),
            self.request("0.0.63", {"Super": ["Clearer settings labels."]}),
        ]
        published = [{"tag_name": "v0.0.61", "draft": False, "prerelease": False}]
        plan = publishing.make_plan(requests, published)
        self.assertEqual(plan["apps"], ["Super"])
        self.assertEqual(plan["notes"], {"Super": ["Faster dictation startup.", "Clearer settings labels."]})
        self.assertEqual((plan["version"], plan["previous_tag"], plan["skip"]), ("0.0.63", "v0.0.61", False))

    def test_failed_requests_carry_into_the_next_release_and_published_ones_skip(self):
        requests = [self.request("0.0.62", {"Snap": ["Fix crop."]}), self.request("0.0.63", {"Super": ["Fix pill."]})]
        plan = publishing.make_plan(requests, [{"tag_name": "v0.0.61", "draft": False, "prerelease": False}])
        self.assertEqual(plan["apps"], ["Snap", "Super"])
        drafts = [{"tag_name": "v0.0.63", "draft": True, "prerelease": False}]
        self.assertFalse(publishing.make_plan(requests, drafts)["skip"])
        done = [{"tag_name": "v0.0.63", "draft": False, "prerelease": False}]
        self.assertTrue(publishing.make_plan(requests, done)["skip"])

    def test_first_public_release_builds_both_apps(self):
        plan = publishing.make_plan([self.request("0.0.62", {"Super": ["Add updates."]})], [])
        self.assertEqual(plan["apps"], ["Snap", "Super"])
        self.assertIsNone(plan["previous_tag"])

    def test_requests_must_group_notes_by_app(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "0.0.62.json"
            path.write_text(json.dumps(self.request("0.0.62", {"Other": ["Not an app."]})))
            with self.assertRaisesRegex(ValueError, "grouped"):
                publishing.load_requests(temp)
            path.write_text(json.dumps(self.request("0.0.63", {"Snap": ["Mismatched name."]})))
            with self.assertRaisesRegex(ValueError, "differ"):
                publishing.load_requests(temp)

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
