# Cohere Transcribe 2 on Metal: the compact package

Measured 2026-12-23 on an M5 Pro (16 GPU cores, 24 GB, macOS 27.2). After a recording, the full 2B model now needs a median of 22.1 ms instead of 48.0 ms over 54 held-out dictations, with about as many word errors as before.

## Two paths

`SuperCohere` picks an engine from the `format` in the model folder's `index.json`.

- **`Engine`** runs the full-precision export: weights are quantized at launch (INT8 encoder, 4-bit decoder) and text is decoded token by token. Nano uses it on every Mac, and 2B uses it on M1, M3 and M4 Macs and before macOS 27.
- **`FastEngine`** runs the compact package of the 2B model on macOS 27, on GPUs with neural accelerators (`MTLGPUFamily.apple10`, M5 and later) and on the M2 family (`.apple8`). M3 and M4 are left out only because nobody has measured them. The package is 1.13 GB instead of 4.27 GB and loads in about 0.3 s instead of 1.3 s.

`DictateCohereFiles.package(_:)` chooses on the app side. A Mac that could run the compact package but only has the standard export keeps using it until the user chooses "Get faster version" in settings, which then removes the export.

The package is published at [Kayetic/cohere-transcribe-2.0-metal-int4](https://huggingface.co/Kayetic/cohere-transcribe-2.0-metal-int4). `cohere-transcribe-2.0-compact.json` pins its revision and hashes. The draft head and the GPTQ calibration used the AMI corpus and private dictation recordings.

## How the compact path works

1. **4-bit weights.** Encoder, decoder and cross-attention projections are INT4 with one scale per row, rounded with GPTQ on real speech. They are stored in the order the kernels read them, so nothing is converted at launch. Activations stay INT8.
2. **Tile shapes chosen by clip length** (`GemmShape`). Flat matrices split their long inputs over four simdgroups and wide ones use 32×64 tiles. The choices are measurements, not theory: re-measure them on a different GPU.
3. **Attention blocks sized to the clip.** Every score of a block fits in threadgroup memory, so there is one softmax instead of a running one.
4. **Commands prepared ahead.** Pipelines and offsets are resolved at load, and the frontend plus the first four layers are committed while the CPU encodes the rest.
5. **Draft and verify** (`FastDecoder`). A small CTC head (three convolution layers, 6.6 MB) drafts the whole transcript from the encoder output. The decoder then checks the full draft in one pass. It accepts tokens up to the first one it disagrees with, writes its own there, realigns the remaining draft by letters (`DraftText`) and checks again.

The text is always what the decoder would have written token by token, so a poor draft costs time and never changes a word. Most dictations need one or two passes. When the draft runs out, the text's own repetitions are used as the next guess.

6. **Full GPU clocks at release** (`ClockHold`). The GPU drops to a fifth of its speed within about 20 ms of idling and needs about 40 ms of uninterrupted work to climb back, longer than a transcription. The 200 ms warm-up pulses kept the model's memory ready but left the clocks low, whatever the length of the pulse. A shader on one core now fills the gaps while a recording runs and ends within microseconds when the transcription starts. It draws about 1.6 W of GPU power, stops 300 ms after the last pulse, and stays off in Low Power Mode, under serious thermal pressure and after 60 s of recording. The standard engine uses it too on M5: Nano went from 22.5 ms to 12.0 ms after a recording (4–7 s clips), with identical text on 54 of 54 clips.

## Speed

After a simulated recording, which is what a dictation gets (54 held-out dictations, one run each):

| Audio | Clips | Before | After | Total time |
| --- | ---: | ---: | ---: | ---: |
| 0–4 s | 18 | 36.1 ms | 10.9 ms | 2.68× |
| 4–8 s | 9 | 46.6 ms | 16.4 ms | 2.52× |
| 8–15 s | 9 | 52.1 ms | 22.2 ms | 2.28× |
| 15–35 s | 18 | 94.5 ms | 46.5 ms | 2.09× |
| All | 54 | 48.0 ms | 22.1 ms | 2.27× |

Back to back, with the GPU already at full clocks. Five interleaved runs per clip against the previous engine on a cool, otherwise idle Mac, same clips:

| Audio | Before | After | Total time |
| --- | ---: | ---: | ---: |
| 0–2 s | 21.7 ms | 9.6 ms | 2.19× |
| 2–4 s | 26.8 ms | 10.7 ms | 2.42× |
| 4–8 s | 33.2 ms | 15.5 ms | 2.11× |
| 8–15 s | 39.0 ms | 21.6 ms | 1.88× |
| 15–25 s | 63.2 ms | 34.3 ms | 1.90× |
| 25–35 s | 92.5 ms | 50.1 ms | 1.91× |
| All | 36.1 ms | 17.5 ms | 1.98× |

Clips over about 8 s are limited by the encoder's arithmetic, which already runs near the measured peak of the tensor units.

## M2 family

Measured 2026-12-28 on an M2 Pro (19 GPU cores, 32 GB, macOS 27.3.1) with public recordings, 21 clips from 3 to 25 s.

| | Before | After |
| --- | ---: | ---: |
| Worker memory while transcribing | 2.13 GB | 1.23 GB |
| Median after a simulated recording | 177 ms | 151 ms |
| 4–8 s clips | 174 ms | 118 ms |
| 15–25 s clips | 353 ms | 333 ms |
| Word error rate, 360 public clips | 2.69 % | 2.61 % |

Its tensor operations peak at about 2.4 TMAC/s against 22 on the M5 Pro, so the encoder stays compute-bound and INT4 brings memory rather than speed there: long clips cost up to 10 % more in the encoder. The gain comes from the drafted decoder and the clock hold. A hand-written `simdgroup_matrix` kernel was slower than the system one (1.5 TMAC/s).

Two things differ from the M5. Flat matrices use 32×16 split tiles up to 240 frames. After a correction the decoder checks about twice the usual run of agreed tokens instead of everything left, because every extra row costs time there. Without that, a 35 s clip of difficult text took 723 ms, slower than the 538 ms of the standard engine; now it takes about 590 ms. The worst case left is a short sound looped for 35 s, where the draft fails and each token needs its own pass (1.6 s against 0.6 s).

Of 390 clips, 380 have the same text as on the M5. The rest differ in single words, casing or punctuation, with the same number of errors. 300 repeats were identical.

## Accuracy

| Test | Before | After |
| --- | ---: | ---: |
| Public speech, 360 clips | 2.69 % WER | 2.61 % |
| Held-out dictations, 181 clips | 1.22 % | 1.23 % |
| Noisy speech, 24 clips | 31 errors | 29 |
| Silence and noise, 6 clips | no text | no text |
| Sentences full of technical names, 54 clips | 124 errors | 123 |

The paired 95 % intervals are −0.23 to +0.09 points on public speech and −0.13 to +0.16 on dictations. The words are not identical to before: on dictations, 163 of 181 transcripts match the full-precision model, against 175 for the INT8 encoder. Listed technical names came out right 17 times, against 20.

## Bugs found on the way

- `rmsnorm_q8_fast` reused a threadgroup array without a barrier. When another app shared the GPU, repeated runs of the same clip gave slightly different encoder output. It now uses a separate array, and 2,000 of 2,000 repeats are bit-identical. This fix applies to every Mac.
- The launch probe that times INT8 against FP16 activations sometimes picked the slower one when the GPU was busy. M5 Macs now skip the probe.

## Tried and dropped

Removing encoder modules (the least important one already changes the output by 7.6 %), trimming silence (1–2 % of the audio), rounding to 4 bits without GPTQ, and a linear draft head (47 % more passes than the convolutional one).

## Checks

The experiment folder builds these worker sources directly into a benchmark, so the measurements above are of this code. It covers drafted against undrafted text (54 of 54 identical), 1,500 randomly ordered repeats (none changed), and odd inputs through the real worker: 1 sample to 330 s, silence, noise, clipping, a sentence repeated for 35 s, and truncated or incomplete packages.

```sh
Scripts/test-dictate-worker-deadline.sh
Scripts/test-dictate-cohere-chunks.sh
Scripts/test-dictate-networking.sh
```
