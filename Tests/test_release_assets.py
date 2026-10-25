import hashlib
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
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

    def test_draft_release_is_found_when_tag_endpoint_returns_404(self):
        response = SimpleNamespace(returncode=1, stderr="HTTP 404: Not Found")
        draft = {"tag_name": "v0.0.3", "draft": True, "assets": []}
        with patch.object(publishing.subprocess, "run", return_value=response), patch.object(
            publishing, "gh", return_value=json.dumps([[draft]])
        ):
            self.assertEqual(publishing.release_for_tag("owner/repo", "v0.0.3"), draft)
            self.assertIsNone(publishing.release_for_tag("owner/repo", "v0.0.4"))

    def test_release_lookup_does_not_treat_permission_errors_as_missing(self):
        response = SimpleNamespace(returncode=1, stderr="HTTP 403: Forbidden")
        with patch.object(publishing.subprocess, "run", return_value=response), patch.object(publishing, "gh") as cli:
            with self.assertRaisesRegex(RuntimeError, "403"):
                publishing.release_for_tag("owner/repo", "v0.0.3")
            cli.assert_not_called()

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


if __name__ == "__main__":
    unittest.main()
