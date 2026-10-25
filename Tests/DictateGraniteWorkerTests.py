"""Exercise the real worker scheduler with a gated fake recognizer.

No model weights, microphone, app preferences, credentials, or network.
Use Scripts/test-dictate-granite-runtime.sh with the managed local Python.
"""

import base64, queue, sys, threading, time, types, unittest
from pathlib import Path
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "GraniteRuntime"))
import worker


class Tokenizer:
    def encode(self, *args, **kw):
        return [1]


class Control:
    def __init__(self):
        self._tokenizer = Tokenizer()
        self.started = threading.Event()
        self.allow = threading.Event()
        self.calls = []
        self.cancelled = 0
        self.budgets = []
        self.cap_calls = set()


class FakeSession:
    def __init__(self, model, **kw):
        self.model = model

    def reset(self):
        pass

    def transcribe(self, x, cancel, max_tokens=2048):
        c = self.model
        c.calls.append((len(x), float(np.sum(x))))
        c.budgets.append(max_tokens)
        c.started.set()
        deadline = time.monotonic() + 5
        while not c.allow.wait(0.002):
            if cancel():
                c.cancelled += 1
                raise worker.Cancelled()
            if time.monotonic() > deadline:
                raise RuntimeError("test gate timed out")
        if cancel():
            c.cancelled += 1
            raise worker.Cancelled()
        return types.SimpleNamespace(
            text=f"{len(x)}:{int(np.sum(x))}",
            stats={"token_cap_hit": len(c.calls) in c.cap_calls},
            seconds=0.001,
        )


worker.Session = FakeSession


class WorkerTests(unittest.TestCase):
    def setUp(self):
        self.c = Control()
        self.events = queue.Queue()
        self.w = worker.LiveWorker(
            self.c, self.events.put, interval=0.01, segment_seconds=2
        )
        self.thread = threading.Thread(target=self.w.run, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.c.allow.set()
        self.w.request({"op": "shutdown"})
        self.thread.join(2)
        self.assertFalse(self.thread.is_alive())

    def append(self, n, value=1):
        self.w.request(
            {
                "op": "append",
                "pcm": base64.b64encode(
                    np.full(n, value, dtype="<f4").tobytes()
                ).decode(),
            }
        )

    def begin(self, tag="a"):
        self.w.request({"op": "begin", "id": tag})

    def wait(self, event):
        deadline = time.monotonic() + 4
        while time.monotonic() < deadline:
            r = self.events.get(timeout=4)
            if r["event"] == "error":
                self.fail(str(r))
            if r["event"] == event:
                return r
        self.fail("missing " + event)

    def test_finish_promotes_exact_inflight_input(self):
        self.begin()
        self.append(800)
        self.assertTrue(self.c.started.wait(2))
        self.w.request({"op": "finish"})
        self.c.allow.set()
        r = self.wait("final")
        self.assertEqual(r["text"], "800:800")
        self.assertEqual(len(self.c.calls), 1)
        self.assertTrue(r["stats"]["promoted_complete_preview"])

    def test_new_pcm_invalidates_inflight_full_context(self):
        self.begin()
        self.append(800)
        self.assertTrue(self.c.started.wait(2))
        self.append(320, 3)
        self.w.request({"op": "finish"})
        self.c.allow.set()
        r = self.wait("final")
        self.assertEqual(r["text"], "1120:1760")
        self.assertEqual(len(self.c.calls), 2)
        self.assertEqual(self.c.cancelled, 1)

    def test_complete_preview_is_reused_without_new_pcm(self):
        self.begin()
        self.append(800)
        self.c.allow.set()
        self.wait("partial")
        self.w.request({"op": "finish"})
        r = self.wait("final")
        self.assertEqual(r["text"], "800:800")
        self.assertEqual(len(self.c.calls), 1)
        self.assertTrue(r["stats"]["reused_complete_preview"])

    def test_equal_sample_count_in_next_recording_is_not_a_cache_hit(self):
        for tag, value in [("a", 1), ("b", 2)]:
            self.begin(tag)
            self.append(800, value)
            self.c.allow.set()
            self.wait("partial")
            self.w.request({"op": "finish"})
            r = self.wait("final")
            self.assertEqual(r["id"], tag)
            self.assertEqual(r["text"], f"800:{800 * value}")
        self.assertEqual(len(self.c.calls), 2)

    def test_abort_cannot_publish_old_recording(self):
        self.begin("old")
        self.append(800)
        self.assertTrue(self.c.started.wait(2))
        self.w.request({"op": "abort"})
        self.begin("new")
        self.append(800, 2)
        self.w.request({"op": "finish"})
        self.c.allow.set()
        r = self.wait("final")
        self.assertEqual(r["id"], "new")
        self.assertEqual(r["text"], "800:1600")
        self.assertEqual(self.c.cancelled, 1)

    def test_finishing_keeps_stable_cut_and_preserves_new_tail(self):
        self.begin()
        self.append(40000)
        self.assertTrue(self.c.started.wait(2))
        self.append(320, 3)
        self.w.request({"op": "finish"})
        self.c.allow.set()
        segment = self.wait("segment")
        r = self.wait("final")
        self.assertEqual(len(self.c.calls), 2)
        self.assertEqual(self.c.cancelled, 0)
        self.assertEqual(sum(n for n, _ in self.c.calls), 40320)
        self.assertEqual(sum(total for _, total in self.c.calls), 40960)
        self.assertEqual(
            r["text"],
            segment["text"] + " " + f"{self.c.calls[1][0]}:{int(self.c.calls[1][1])}",
        )

    def test_capped_preview_is_discarded_and_final_gets_full_budget(self):
        self.c.cap_calls = {1}
        self.begin()
        self.append(800)
        self.assertTrue(self.c.started.wait(2))
        self.w.request({"op": "finish"})
        self.c.allow.set()
        r = self.wait("final")
        self.assertEqual(r["text"], "800:800")
        self.assertEqual(len(self.c.calls), 2)
        self.assertLess(self.c.budgets[0], 2048)
        self.assertEqual(self.c.budgets[1], 2048)

    def test_capped_final_is_rejected(self):
        self.c.cap_calls = {1}
        with self.w.cv:
            self.begin()
            self.append(800)
            self.w.request({"op": "finish"})
        self.c.allow.set()
        r = self.events.get(timeout=4)
        while r["event"] == "begun":
            r = self.events.get(timeout=4)
        self.assertEqual(r["event"], "error")
        self.assertIn("token limit", r["error"])
        self.assertEqual(self.c.budgets, [2048])
        self.assertFalse(self.w.active)


if __name__ == "__main__":
    unittest.main()
