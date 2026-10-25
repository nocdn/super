"""Check lazy CTC proposal selection against the eager policy.

Only the installed Python dependencies are used. No model weights, app
preferences, microphone, Keychain, or network are accessed.
"""

import random
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "GraniteRuntime"))
from incremental import Drafts


class DraftTests(unittest.TestCase):
    def test_best_previous_match_defers_ctc(self):
        calls = []
        draft = Drafts([1, 2, 3, 4], lambda: calls.append(1) or [1, 2, 8])
        self.assertEqual(draft.propose([1, 2], 32, 128), [3, 4])
        self.assertEqual(draft.chosen["name"], "previous")
        self.assertEqual(calls, [])

    def test_longer_ctc_match_loads_once(self):
        calls = []
        draft = Drafts([2, 3, 4], lambda: calls.append(1) or [1, 2, 8, 9])
        self.assertEqual(draft.propose([1, 2], 32, 128), [8, 9])
        self.assertEqual(draft.chosen["name"], "ctc")
        draft.accept(1)
        self.assertEqual(draft.propose([1, 2, 8], 32, 128), [9])
        self.assertEqual(calls, [1])

    def test_no_history_or_room_does_not_load_ctc(self):
        calls = []
        draft = Drafts([], lambda: calls.append(1) or [1, 2])
        self.assertEqual(draft.propose([], 32), [])
        self.assertEqual(draft.propose([1], 0), [])
        self.assertEqual(calls, [])

    def test_randomized_lazy_and_eager_schedules_agree(self):
        rng = random.Random(431_005)
        for trial in range(800):
            # Small alphabets produce repeated punctuation-like alignments.
            previous = [rng.randrange(6) for _ in range(rng.randrange(45))]
            ctc = [rng.randrange(6) for _ in range(rng.randrange(45))]
            history = []
            calls = []
            eager = Drafts(previous, ctc)
            lazy = Drafts(previous, lambda: calls.append(1) or ctc)
            for step in range(30):
                history.append(rng.randrange(6))
                count, previous_count = rng.randrange(1, 8), rng.randrange(1, 16)
                left = eager.propose(history, count, previous_count)
                right = lazy.propose(history, count, previous_count)
                self.assertEqual(left, right, (trial, step, history))
                self.assertEqual(
                    eager.chosen and eager.chosen["name"],
                    lazy.chosen and lazy.chosen["name"],
                )
                accepted = rng.randrange(len(left) + 1)
                eager.accept(accepted)
                lazy.accept(accepted)
                history.extend(left[:accepted])
            self.assertLessEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
