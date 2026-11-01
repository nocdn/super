import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, patch


SCRIPT = Path(__file__).resolve().parents[1] / "Scripts/setup-release-runner.py"
spec = importlib.util.spec_from_file_location("release_runner", SCRIPT)
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


def release_metadata(payload=b"archive"):
    name = "actions-runner-osx-arm64-2.338.1.tar.gz"
    return {
        "tag_name": "v2.338.1",
        "assets": [{
            "name": name,
            "browser_download_url": f"https://github.com/actions/runner/releases/download/v2.338.1/{name}",
            "digest": "sha256:" + hashlib.sha256(payload).hexdigest(),
        }],
    }


class ReleaseHostTests(unittest.TestCase):
    def check_host(self, version="27.2", metal_available=True, first_launch_complete=True):
        # Exercise the actual shell check without installing Xcode or running
        # machine setup. Only the external tool responses are fixtures.
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            metal = "echo 'Apple metal version 33000'" if metal_available else (
                "echo 'cannot execute metal due to missing Metal Toolchain' >&2; exit 1"
            )
            tools = {
                "uname": 'case "$1" in -s) echo Darwin;; -m) echo arm64;; esac',
                "xcodebuild": f'case "$1" in -version) printf "Xcode {version}\\nBuild version 27B52\\n";; -checkFirstLaunchStatus) exit {0 if first_launch_complete else 69};; esac',
                "xcrun": f'if [ "$3" = metal ]; then {metal}; else echo 27.2; fi',
                "python3": "echo 'Python 3.13'",
                "gh": "exit 0",
                "sw_vers": "echo 'ProductVersion: 27.2'",
            }
            for name, body in tools.items():
                path = directory / name
                path.write_text("#!/bin/sh\n" + body + "\n")
                path.chmod(0o755)
            return subprocess.run(
                ["bash", str(SCRIPT.with_name("check-release-host.sh"))],
                env={**os.environ, "PATH": temp + os.pathsep + os.environ["PATH"]},
                capture_output=True, text=True, timeout=5,
            )

    def test_pinned_xcode_passes_with_working_metal(self):
        result = self.check_host()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Apple metal version", result.stdout)
        self.assertIn("Xcode 27.2", result.stdout)

    def test_other_xcode_versions_still_fail_closed(self):
        for version in ["27.1", "27.3", "27.20"]:
            with self.subTest(version=version):
                result = self.check_host(version=version)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Install Xcode 27.2", result.stderr)
                self.assertIn("Xcode " + version, result.stderr)

    def test_correct_xcode_without_metal_is_not_ready(self):
        result = self.check_host(metal_available=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing Metal Toolchain", result.stderr)
        self.assertIn("xcodebuild -downloadComponent MetalToolchain", result.stderr)

    def test_incomplete_first_launch_explains_the_administrator_step(self):
        result = self.check_host(first_launch_complete=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sudo env DEVELOPER_DIR=", result.stderr)
        self.assertIn("xcodebuild -runFirstLaunch", result.stderr)


class ReleaseRunnerTests(unittest.TestCase):
    def test_runner_download_requires_official_url_and_digest(self):
        metadata = release_metadata()
        self.assertEqual(runner.runner_asset(metadata), metadata["assets"][0])
        for key, value in [("browser_download_url", "https://example.com/runner.tar.gz"), ("digest", None)]:
            invalid = release_metadata()
            invalid["assets"][0][key] = value
            with self.assertRaises(ValueError):
                runner.runner_asset(invalid)

    def test_tampered_archive_is_never_extracted(self):
        responses = [io.BytesIO(json.dumps(release_metadata()).encode()), io.BytesIO(b"tampered")]
        with tempfile.TemporaryDirectory() as temp, patch.object(
            runner.urllib.request, "urlopen", side_effect=responses
        ), patch.object(runner, "run") as command:
            with self.assertRaisesRegex(ValueError, "verification failed"):
                runner.download_runner(Path(temp))
            command.assert_not_called()

    def test_existing_runner_for_another_repo_is_never_reused(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            self.assertFalse(runner.check_registration(directory))
            registration = directory / ".runner"
            registration.write_text(json.dumps({"gitHubUrl": "https://github.com/another/repository"}))
            with self.assertRaisesRegex(ValueError, "another repository"):
                runner.check_registration(directory)
            registration.write_text(json.dumps({"gitHubUrl": "https://github.com/nocdn/super"}), encoding="utf-8-sig")
            self.assertTrue(runner.check_registration(directory))

    def test_stalled_xcode_check_is_stopped_with_actionable_guidance(self):
        process = MagicMock(pid=12345)
        process.wait.side_effect = [runner.subprocess.TimeoutExpired("host-check", 60), 0]
        process.poll.return_value = None
        with patch.object(runner.subprocess, "Popen", return_value=process), patch.object(runner.os, "killpg") as terminate:
            with self.assertRaisesRegex(RuntimeError, "Open Xcode in Applications"):
                runner.check_host(Path("/setup"))
            terminate.assert_called_once_with(12345, runner.signal.SIGTERM)

    def test_repeated_start_does_not_reload_a_running_service(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            plist = directory / "runner.plist"
            plist.write_bytes(plistlib.dumps({"Label": "actions.runner.test"}))
            (directory / ".service").write_text(str(plist) + "\n")
            with patch.object(runner.subprocess, "run", return_value=SimpleNamespace(returncode=0)), patch.object(runner, "run") as command:
                runner.set_runner_running(directory, True)
                command.assert_not_called()
            with patch.object(runner.subprocess, "run", return_value=SimpleNamespace(returncode=1)), patch.object(runner, "run") as command:
                runner.set_runner_running(directory, True)
                command.assert_called_once_with([directory / "svc.sh", "start"], cwd=directory)


if __name__ == "__main__":
    unittest.main()
