"""Compare the suffix projection override with upstream's target forward.

Tiny synthetic weights exercise full vocabulary, tied/untied heads, and KV
updates on prefill-only blocks. No checkpoint or app state is loaded.
"""

import sys
import types
import unittest
from pathlib import Path
import mlx.core as mx
import mlx.nn as nn

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "GraniteRuntime"))
from optimizations import SuffixModel
from mlx_audio.stt.models.granite_speech import granite_speech as upstream
from mlx_audio.lm.models.cache import KVCache


class Block(nn.Module):
    def __init__(self):
        super().__init__()
        self.projection = nn.Linear(8, 8, bias=False)

    def __call__(self, x, mask=None, cache=None):
        if cache is not None:
            cache.update_and_fetch(x[:, None], x[:, None])
        return x + self.projection(x)


class Body(nn.Module):
    def __init__(self):
        super().__init__()
        self.embed_tokens = nn.Embedding(17, 8)
        self.embedding_multiplier = 2
        self.layers = [Block(), Block()]
        self.norm = nn.RMSNorm(8)


class Language(nn.Module):
    def __init__(self, tied):
        super().__init__()
        self.model = Body()
        self.args = types.SimpleNamespace(tie_word_embeddings=tied)
        self.logits_scaling = 8
        if not tied:
            self.lm_head = nn.Linear(8, 17, bias=False)


class Target(SuffixModel):
    def __init__(self, tied):
        nn.Module.__init__(self)
        self.language_model = Language(tied)


class ProjectionTests(unittest.TestCase):
    def test_suffix_matches_upstream_and_preserves_all_vocabulary(self):
        for tied in [False, True]:
            with self.subTest(tied=tied):
                model = Target(tied)
                ids = mx.array([[1, 2, 3, 4, 5, 6, 7]])
                expected = upstream.Model.__call__(model, ids)
                actual = model(ids, logits_suffix=2)
                mx.eval(expected, actual)
                self.assertEqual(actual.shape, (1, 2, 17))
                self.assertTrue(mx.allclose(actual, expected[:, -2:], atol=1e-6).item())
                self.assertTrue(mx.array_equal(model(ids), expected).item())

    def test_prefill_without_logits_still_updates_every_cache_row(self):
        model = Target(False)
        ids = mx.array([[1, 2, 3, 4, 5, 6, 7]])
        caches = [KVCache(), KVCache()]
        self.assertIsNone(model(ids, cache=caches, logits_suffix=0))
        mx.eval([c.state for c in caches])
        self.assertEqual([c.offset for c in caches], [7, 7])
        logits = model(mx.array([[8]]), cache=caches, logits_suffix=1)
        mx.eval(logits)
        self.assertEqual(logits.shape, (1, 1, 17))
        self.assertEqual([c.offset for c in caches], [8, 8])


if __name__ == "__main__":
    unittest.main()
