# Phonon 2.5 dictation

Turn on **Dictate → Offline mode**, then choose **Phonon 2.5 (Neural Engine, English)** in **Model**, alongside Parakeet v3. The selection uses the existing local model preference; the model id is still `phonon-2`, so anyone who had Phonon 2 selected moves to Phonon 2.5 after its download. Parakeet remains the default local model and the cloud provider's offline fallback.

Phonon 2.5 English is Fermion Research's English derivative of NVIDIA Parakeet TDT 0.6B v3. Super runs it in Phonon 2's optimized Core ML graph: all learned encoder and decoder values are 2.5's, the encoder keeps exact five-value sparse palettes, and the decoder's six-bit tables are repacked exactly into the runtime's existing format. Encoder functions for 3, 5, 10, 15, 25 and 35 seconds share one weight blob; the 3, 25 and 35 s functions are static specializations of the 15 s graph, so short and medium recordings pad less. Super uses the native Swift Core ML runtime: the encoder runs on Apple's Neural Engine, the decoder on the CPU, and the GPU remains available for other work. No Python, local HTTP server or API key is needed.

The model (424 MB) downloads separately into `~/Library/Application Support/bartoszbak.org.Super/Phonon-2.5-English-CoreML/` from [Kayetic/Phonon-2.5-English-CoreML](https://huggingface.co/Kayetic/Phonon-2.5-English-CoreML). Downloads are pinned to revision `948fac942444637c2549e40246844cea49b6ad1c`, verified against SHA-256 checksums, and include the CC-BY-4.0 licence and NOTICE. Once it is in place, Super deletes the old `Phonon-2-CoreML` folder. The Swift runtime is pinned to release 1.1.2, revision `bf59e574639b060e30ee1a3f9c0e003fed5744c8`, unchanged from Phonon 2.

Setup compiles and prepares the six encoder functions once at a stable cache path; this took 4–5 minutes on the M5 Pro. Later initialization takes about two seconds. Super unloads Phonon after one minute of inactivity, retaining it throughout recording, preparation and transcription. Selecting it in settings prepares it automatically, and starting a new recording reloads it if needed. Downloaded weights and compiled caches remain on disk. Preparation, inference and model release run on a dedicated serial worker. Four decoder threads performed best on the M5 Pro; the default four long-audio workers and two in-flight encoder requests matched or beat the other measured combinations.

## Phonon 2.5 against Phonon 2, 2026-10-24

Same Mac and runtime options as Super (15 s pause-cut windows past 34.95 s). Timing uses the 40-clip speed set below, three alternating-order passes, median per clip. Public WER uses 360 clips with human references (6,803 words); personal disagreement uses the 890 dictations against MAI.

| Model | Mixed clips, median | Throughput | Public WER | Personal disagreement with MAI |
| --- | ---: | ---: | ---: | ---: |
| Phonon 2 | 87.84 ms | 463× | 4.22% | 3.09% |
| Phonon 2.5, this conversion | 59.63 ms | 508× | 4.07% | 2.77% |

The public WER difference is within the paired speaker-bootstrap uncertainty. Longer windows trade speed for quality on recordings over 35 s: 35 s windows bring personal disagreement to 2.53% at 339× throughput. The conversion, audits and raw runs are in `~/dictation-dataset/phonon25-optimized-2026-10-24/`.

The 1.1.2 runtime adds two mel frames of headroom when selecting an encoder, which can exceed its largest function near 35 seconds. Super uses a 34.95-second single-window limit, then the runtime's pause-based overlapping windows. No samples are dropped. The native integration checks exercise exactly 35 seconds of non-silent audio.

## Phonon 2 results on this Mac, 2026-10-13

Apple M5 Pro, 24 GB RAM, macOS 27.2. Accuracy uses 890 exported personal dictations, 29,783.976 seconds of audio and 64,117 normalized MAI reference words. The existing MAI Transcribe 2 results are the reference; no further cloud requests were made. Normalization uses Whisper's English normalizer, ignoring case and punctuation and standardizing numbers. The 19 empty references remain in the corpus, and words emitted for those clips count as insertions.

| Model | Word error rate against MAI | Warm throughput | Median file-to-text time |
| --- | ---: | ---: | ---: |
| Phonon 2, native Super path | 3.09% | 429× real time | 98 ms |
| Parakeet v3, existing MLX path | 3.35% | 71× | 271 ms |
| Apple SpeechTranscriber | 4.30% | 98× | 260 ms |

Accuracy covers all 890 clips. Speed uses 40 clips selected across the duration distribution (0.96–186.74 s, 1,331.816 s total), three sequential passes per runtime, with model loading excluded. Each clip's median timing is used to calculate median latency and aggregate throughput. Phonon's timing includes Super's native wrapper, temporary WAV creation and cleanup. No LLM cleanup was applied. Phonon's full 890-clip native CLI run took 68.24 seconds, about 436× real time.

Phonon's aggregate accuracy advantage over Parakeet is small and statistically inconclusive: a paired 5,000-sample bootstrap gives a 95% interval of −0.81 to +0.19 percentage points for Phonon minus Parakeet. Parakeet had fewer errors on 254 clips, Phonon on 162, and they tied on 474. Phonon had fewer aggregate deletions, particularly on longer recordings; Parakeet had fewer substitutions. MAI itself is a model-generated reference, not a human-verified transcript.

The MLX version of Phonon was also tested in an isolated Python environment. Its first pass reached 178× real time, but subsequent passes slowed substantially; the median across the three passes was 46×. Native Core ML remained stable and was the fastest practical path measured on this Mac. Decoder thread counts 1/2/4/8 and six additional worker/concurrency combinations were checked; they produced identical transcripts on the speed sample.

Apple's timing is full-file processing. Super streams audio into Apple while recording, so its delay after releasing the shortcut can be lower than this file benchmark suggests. This test does not measure microphone capture, paste latency, or cleanup latency.

Raw benchmark outputs and a fuller report are saved locally in `~/dictation-dataset/phonon-benchmark/`; Phonon's 890 transcripts are in `~/dictation-dataset/wispr-flow/transcripts/phonon-2-coreml.jsonl`.

## Verification and reproduction

`Scripts/test-dictate-networking.sh` checks the local catalog and existing provider behavior. `Scripts/test-dictate-phonon.sh` builds an isolated executable with the real pinned native runtime and the production adapter, without app preferences, Keychain or cloud clients. It verifies asset checksums, concurrent startup, empty input and the 35-second boundary. Lifecycle checks use a shortened idle timeout to verify recording protection, cancellation of pending unloads, automatic reload and release of the native transcriber. Optional WAV paths test real speech; `--benchmark MANIFEST OUTPUT` runs three passes over a JSONL manifest with `id`, `path` and `duration` fields.

```sh
Scripts/test-dictate-networking.sh
Scripts/test-dictate-phonon.sh recording.wav
Scripts/test-dictate-phonon.sh --benchmark speed-manifest.jsonl native-speed.jsonl
python Scripts/score-dictate-models.py "$HOME/dictation-dataset/wispr-flow" --output accuracy-summary.json
./run.sh
```

The scoring script requires `jiwer` and `whisper-normalizer`. It reads cached results, intersects clip IDs across the compared models, and never accesses credentials or sends requests. The native checks need the installed model; Swift Package Manager may fetch the public runtime package on their first build.

## Primary sources

- [Phonon 2.5 English model](https://huggingface.co/FermionResearch/Phonon-2.5-English)
- [Phonon 2.5 Core ML conversion used by Super](https://huggingface.co/Kayetic/Phonon-2.5-English-CoreML)
- [Phonon 2 model and evaluation](https://huggingface.co/FermionResearch/Phonon-2)
- [Phonon 2 Core ML model](https://huggingface.co/FermionResearch/Phonon-2-CoreML)
- [Native Swift runtime, release 1.1.2](https://github.com/fermionresearch/phonon-coreml/tree/1.1.2)
- [Fermion's runtime and performance documentation](https://www.fermionresearch.com/models/phonon-2/)
