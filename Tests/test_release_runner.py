import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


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
            registration.write_text(json.dumps({"gitHubUrl": "https://github.com/nocdn/super"}))
            self.assertTrue(runner.check_registration(directory))


if __name__ == "__main__":
    unittest.main()
