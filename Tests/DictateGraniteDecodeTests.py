"""Exercise verified decode, EOS, caps, KV rollback and cancellation.

Uses a tiny scripted model and the real incremental decoder, without loading
weights or accessing app preferences, microphone, credentials, or network.
"""

import sys, types, unittest
from pathlib import Path
import numpy as np
import mlx.core as mx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "GraniteRuntime"))
from incremental import Session, Cancelled


class Cache:
    def __init__(self):
        self.values = []

    @property
    def offset(self):
        return len(self.values)

    @property
    def state(self):
        return [mx.array(self.values)]

    def trim(self, n):
        if n:
            self.values = self.values[:-n]


class Tokenizer:
    eos_token_id = 0
    words = {10: "Alpha", 11: "Beta", 12: "Gamma", 13: "Delta", 14: "Other"}

    def decode(self, tokens, **kw):
        return " ".join(self.words.get(t, "?") for t in tokens if t)

    def encode(self, text, **kw):
        return (
            [next(k for k, v in self.words.items() if v == t) for t in text.split()]
            if text
            else []
        )


class Encoder:
    _check_cancel = None

    def __call__(self, x, **kw):
        if self._check_cancel:
            self._check_cancel()
        return x, mx.ones((1, 2))


class Model:
    audio_token_id = 99

    def __init__(self, target):
        self.target = target
        self._tokenizer = Tokenizer()
        self.encoder = Encoder()
        self.projector = lambda h: h

        def embed(ids):
            return mx.repeat(ids.astype(mx.float32)[..., None], 4, axis=-1)

        self.language_model = types.SimpleNamespace(
            model=types.SimpleNamespace(embed_tokens=embed)
        )

    def make_cache(self):
        return [Cache()]

    def _extract_features(self, audio):
        return mx.ones((1, 2, 4)), 2

    def _build_prompt(self, n, prompt):
        return mx.array([2, 99, 99, 3])

    def __call__(self, ids, cache, input_embeddings=None, logits_suffix=None):
        c = cache[0]
        # Unverified rejected proposals must have been removed before another call.
        self_prefix = c.values[4:]
        assert self_prefix == self.target[: len(self_prefix)], (
            self_prefix,
            self.target,
        )
        offset = c.offset
        values = ids[0].tolist()
        c.values.extend(values)
        if logits_suffix == 0:
            return None
        result = np.full((1, len(values), 100), -100, dtype=np.float32)
        for i in range(len(values)):
            n = offset + i - 3
            token = self.target[n] if 0 <= n < len(self.target) else 0
            result[0, i, token] = 100
        if logits_suffix is not None:
            result = result[:, -logits_suffix:]
        return mx.array(result)


class DecodeTests(unittest.TestCase):
    def test_draft_acceptance_and_cache_rollback(self):
        for seed in [
            [],
            [10],
            [10, 11, 12],
            [10, 14, 12],
            [14, 11, 12],
            [10, 11, 12, 13],
        ]:
            with self.subTest(seed=seed):
                m = Model([10, 11, 12])
                s = Session(m)
                s.previous = seed
                r = s.transcribe(np.zeros(1600, dtype=np.float32), ctc_draft=False)
                self.assertEqual(r.tokens, [10, 11, 12])
                self.assertFalse(r.stats["token_cap_hit"])
                self.assertEqual(s.cache[0].offset, 3)

    def test_eos_inside_a_hint_cannot_leak_into_output(self):
        m = Model([10])
        s = Session(m)
        s.previous = [10, 0, 11]
        r = s.transcribe(np.zeros(1600, dtype=np.float32), ctc_draft=False)
        self.assertEqual(r.tokens, [10])

    def test_token_caps_and_prefill_blocks(self):
        for limit in [1, 2, 3, 4]:
            s = Session(Model([10, 11, 12]), prefill_step_size=2)
            s.previous = [10, 11, 12]
            r = s.transcribe(
                np.zeros(1600, dtype=np.float32), max_tokens=limit, ctc_draft=False
            )
            self.assertEqual(r.tokens, [10, 11, 12][:limit])
            self.assertEqual(s.cache[0].offset, 3)

    def test_long_previous_hint_and_rejected_suffix_respect_token_budget(self):
        target = [10, 11, 12, 13] * 33
        for seed in [target, target[:90] + [14] + target[91:]]:
            for limit in [80, 129, 2048]:
                with self.subTest(mismatch=seed != target, limit=limit):
                    session = Session(Model(target))
                    session.previous = list(seed)
                    result = session.transcribe(
                        np.zeros(1600, dtype=np.float32),
                        max_tokens=limit,
                        ctc_draft=False,
                    )
                    self.assertEqual(result.tokens, target[:limit])
                    self.assertEqual(result.stats["token_cap_hit"], limit < len(target))
                    self.assertEqual(session.cache[0].offset, 3)

    def test_cancellation_recovers_without_stale_cache(self):
        cancelled = 0
        for at in range(1, 14):
            s = Session(Model([10, 11, 12]), prefill_step_size=2)
            s.previous = [10, 14, 12]
            count = 0

            def stop():
                nonlocal count
                count += 1
                return count == at

            try:
                s.transcribe(
                    np.zeros(1600, dtype=np.float32), ctc_draft=False, cancel=stop
                )
            except Cancelled:
                cancelled += 1
            r = s.transcribe(np.zeros(1600, dtype=np.float32), ctc_draft=False)
            self.assertEqual(r.tokens, [10, 11, 12])
            self.assertEqual(s.cache[0].offset, 3)
        self.assertGreater(cancelled, 3)


if __name__ == "__main__":
    unittest.main()
