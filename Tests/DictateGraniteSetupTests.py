"""Setup progress only: no network, weights, credentials, or app preferences."""
import importlib.util
import logging
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from huggingface_hub.utils._xet_progress_reporting import XetDownloadProgressReporter

spec = importlib.util.spec_from_file_location(
    'granite_setup', Path(__file__).resolve().parents[1] / 'GraniteRuntime/setup.py'
)
setup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(setup)


class SetupTests(unittest.TestCase):
    def test_byte_progress_includes_completed_files_and_resume_without_double_counting(self):
        stages = []
        with patch.object(setup, 'stage', stages.append):
            progress = setup.download_progress(completed=20, total=200, size=80)
            # HTTP resumes at an absolute byte offset. Recreating a bar on retry
            # must not reset the percentage or count already received bytes twice.
            with progress(total=80, initial=10, disable=True) as bar:
                bar.update(20)
                bar.update(0)
            with progress(total=80, initial=30) as bar:
                bar.update(50)
            self.assertEqual(stages, [
                'Downloading 10%', 'Downloading 15%', 'Downloading 25%', 'Downloading 50%',
            ])

            stages.clear()
            progress = setup.download_progress(completed=100, total=200, size=100)
            # Exercise the pinned Hub's real Xet callback adapter: compressed
            # transfer bytes must not be added to reconstructed file bytes.
            with XetDownloadProgressReporter(
                reconstruction_desc='model', total=100,
                log_level=logging.INFO, tqdm_class=progress,
            ) as reporter:
                for written, transferred in [(30, 20), (30, 40), (100, 70)]:
                    reporter.update_progress(SimpleNamespace(
                        total_bytes_completed=written, total_transfer_bytes_completed=transferred,
                        total_bytes_completion_rate=0, total_transfer_bytes_completion_rate=0,
                        total_bytes=100,
                    ))
            self.assertEqual(stages, ['Downloading 50%', 'Downloading 65%', 'Downloading 100%'])


if __name__ == '__main__':
    unittest.main()
