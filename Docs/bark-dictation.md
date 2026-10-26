# Bark 3.0 Pro dictation

Turn on **Dictate → Offline mode**, then choose **Bark 3.0 Pro (GPU, English)** in **Model**. The first time, the status row shows **Download**. It fetches 1.25 GB from Hugging Face once and shows **Downloading N%** while it runs. After that the model runs on this Mac, and the audio never leaves it.

Bark 3.0 Pro is Conway Research's English post-training of NVIDIA Parakeet TDT 0.6B v3, via Moondream's parakeet-ultra. It is published under CC-BY-4.0 by the makers of Underdog.

Super downloads three files from [ConwayResearch/Underdog-Bark-3.0-Pro](https://huggingface.co/ConwayResearch/Underdog-Bark-3.0-Pro): `model.safetensors`, `mlx/config.json` and `NOTICE`. The download is pinned to revision `4b5c51e04aa8d16dda9ecdff71bc29f7360149e4` and each file is checked against a pinned SHA-256. The files go into `~/Library/Application Support/bartoszbak.org.Super/Bark-3.0-Pro/`.

The model loads while the shortcut is held, in about 0.2 s plus a one-time GPU kernel warm-up. It is unloaded after two idle minutes.

## Results on this Mac, 2026-10-21

The setup matches [Phonon dictation](phonon-dictation.md):
- Apple M5 Pro, 24 GB RAM, macOS 27.2.
- 890 exported personal dictations, scored against MAI Transcribe 2 with Whisper's English normalizer (64,117 reference words).
- Speed is measured on the same 40 clips, best of 5 passes per clip, with model loading excluded.

| Model | Word error rate | Speed vs real time | Median per clip | Under 10 s | 10–35 s | Over 35 s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Bark 3.0 Pro, Super's native runtime** | **2.39%** | 299–379× | **48 ms** | 21 ms | 47 ms | 101–195 ms |
| Bark 3.0 Pro, Core ML GPU (FluidAudio) | 2.53% | 303× | 74 ms | 31 ms | 73 ms | 195 ms |
| Bark 3.0 Pro, Core ML Neural Engine | 2.54% | 236× | 93 ms | 30 ms | 92 ms | 265 ms |
| Bark 3.0 Pro, Python mlx-audio bf16 | 2.40% | 118× | 230 ms | 42 ms | 265 ms | 346 ms |
| Bark 3.0 Plus, Python mlx-audio | 3.21% | 107× | 190 ms | 54 ms | 180 ms | 567 ms |
| Phonon 2, native Core ML | 3.09% | 429×* | 98 ms* | 11 ms* | 104 ms* | 111 ms* |
| Parakeet v3, MLX sidecar | 3.35% | 71×* | 271 ms* | 108 ms* | 259 ms* | 683 ms* |

\* Median of 3 passes, from the Phonon report.

Bark 3.0 Pro made 22% fewer word errors than Phonon 2. A paired 5,000-sample bootstrap gives a 95% interval of −0.86 to −0.53 percentage points for Bark minus Phonon. Bark had fewer errors on 279 clips and Phonon on 138.

Most of Bark's gain is ordinary words: "the"/"a", "in"/"and", and fewer inserted words. Phonon is slightly better on clips under 10 s.

Times over 35 s varied between runs because of other GPU load on this Mac. The medians did not.

### With "Transcribe while you speak"

The table above transcribes each recording whole. With **Transcribe while you speak** on, Bark now keeps blocks for at least 25 seconds, cuts at a pause, and forces a cut near 32 seconds if no pause is available. The final tail can be shorter. Short dictations stay whole. Parakeet and Phonon retain the original 7-second minimum / 11-second maximum policy.

The replay below measured the **original shared 7/11-second policy** (median block 6 s), before Bark received its own sizing. It fed the same 890 dictations through Super's own `DictateLocalChunkedTranscription` in 100 ms runs. 664 of them were cut into blocks; the rest transcribed whole.

| Model | Whole recording | In blocks | Change (95% interval) |
| --- | ---: | ---: | ---: |
| Bark 3.0 Pro | 2.39% | 3.33% | +0.79 to +1.10 pp |
| Phonon 2 | 3.09% | 3.85% | +0.59 to +0.95 pp |

With those short blocks, Bark still beats Phonon by 0.33 to 0.72 points. Most of the added errors are not at the cut points. With only a few seconds of audio, the model changes how it writes ("t. v." for "TV", "the" as "a"). This was measured without Super Cleanup, which repairs some of these. Bark's longer blocks preserve more context; these figures do not measure the new policy.

## What makes it fast

Super runs its own implementation in `Super/DictateBarkModel.swift`. It loads Bark's published bf16 weights directly and runs the encoder on the GPU in fp16 with MLX. It follows mlx-audio's Parakeet port (MIT), with these changes:

- **Convolution module:** the 1×1 convolutions run as matmuls, batch norm is folded into the depthwise taps, and the depthwise convolution runs as nine shifted multiply-adds. MLX's grouped convolution was the slowest part of the encoder; this saves 22% of encoder time.
- **Log-mel features are computed in fp32.** The power spectrum overflows fp16 on long or loud audio, which turned the encoder's output into NaN.
- **Greedy TDT decoding runs on the CPU, not as a GPU round trip per step:**
  - The 2-layer LSTM runs only when a token is emitted.
  - Its weights are fused and stored in fp16, multiplied on four threads with Apple's `simd` conversions.
  - The joint head scores only English-usable (ASCII) tokens: 5,170 of 8,192 plus blank.

  Together this decoder is about 2.5× faster than the per-step GPU loop.

These changes did not help:

| Tried | Result |
| --- | --- |
| int8 or int4 encoder weights | Slower; the encoder is compute-bound |
| `mx.compile` on blocks | No gain |
| Core ML packages (GPU or Neural Engine) | Lose accuracy on clips over 15 s, which must be cut into windows |
| Bark's own pause-based cutting | Worse still (2.65%) |

## Verification and reproduction

| Script | What it does |
| --- | --- |
| `Scripts/test-dictate-bark.sh` | Builds the native model on its own, with no app preferences, Keychain or cloud clients. Checks WAV parsing, empty input and a 35 s input. Can transcribe and time a JSONL manifest. |
| `Scripts/test-dictate-bark.sh --download DIR` | First downloads the pinned files into a new folder and checks checksums, progress and staging cleanup. |
| `Scripts/test-dictate-networking.sh` | Checks the local catalog. |
| `Scripts/score-dictate-models.py` | Scores the cached transcripts, including `bark-3.0-pro-native.jsonl`. |

```sh
Scripts/test-dictate-bark.sh --download /tmp/bark-check MANIFEST.jsonl out.jsonl 5
Scripts/test-dictate-networking.sh
python Scripts/score-dictate-models.py "$HOME/dictation-dataset/wispr-flow"
./run.sh
```

The benchmark scripts are in `~/dictation-dataset/bark-benchmark/`. That covers the Python and Swift variants, the A/B timing harness and the mlx-audio-swift patch. All transcripts are in `~/dictation-dataset/wispr-flow/transcripts/bark-3.0-*.jsonl`.
