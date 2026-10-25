# Granite dictation performance, 2026-10-25

This follow-up compares the current Super path at `1d25e9a` with the updated
resident Granite runtime on the 24 GB M5 Pro. Model loading and warming happen
before the timed calls. The checkpoint, BF16 target weights, FP16 encoder and
projector, int8 CTC drafting head, dictionary policy, and 25-second quiet-cut
boundaries are unchanged. There is no additional setup or model download.

## Changes

The decoder verifies its initial draft in the same target forward pass as the
remaining prompt prefill, in blocks of at most 512 input positions. Initial
verification uses up to 128 previous-transcript tokens or 64 CTC tokens. Only the
needed hidden rows reach the output projection; each row still covers the
full vocabulary. Rejected proposals are removed from the KV cache. First-pass
CTC text and previously verified partial text remain proposals, with every
accepted token checked against target argmax.

CTC drafting is deferred while the previous transcript has the maximum
possible history alignment. The existing policy prefers previous text on a
tie, so CTC cannot affect that proposal. The lazy and eager policies agree in
800 randomized schedule tests, including repeated alignments and rejection.

Super checks accumulated audio every 100 ms instead of 500 ms while recording.
This spends more GPU work before release and leaves a more recent verified
transcript available. The worker stays resident between holds and unloads
after two idle minutes. Keep-warm decoder ticks remain off: they did not beat
the frequent-update profile. No inference runs while the worker is idle.

Finish can promote an in-flight pass or reuse a completed pass only when it
contains exactly the same PCM in the same recording epoch. A quiet-cut prefix
stays valid if newer audio arrives; the appended tail is retained for its own
final pass. Updated audio is re-encoded, with LM cache reuse restricted to
exactly unchanged input embeddings. Granite's encoder is not assumed causal.

Short previews have a generous audio-length-based token limit. A capped
preview is discarded and its draft/cache reset; it cannot terminate the hold
or become a final transcript. Committed segments and final passes retain the
full 2,048-token limit and all recorded samples. No silence trimming heuristic,
vocabulary pruning, approximate-confidence acceptance, or target quantization
was added.

## Validation

The English human-reference set contains the original 360 clips (6,803 words)
and an additional 120 clips (2,635 words), 40 per AMI/LibriSpeech clean/other.
The additional clips exclude the original IDs and were selected from the
immutable cached source before their first evaluation. The original set was
used during tuning. Scores use Whisper English normalization and word-weighted
WER. The local dictionary snapshot has 33 saved entries, of which 31 recognition
terms fit a 130-text-token prompt; shortcut shorthand remains excluded.

| Rolling final pass | Baseline word errors | Updated word errors | Reference words |
| --- | ---: | ---: | ---: |
| Original human set | 177 | 177 | 6,803 |
| Additional human set | 82 | 82 | 2,635 |
| Combined | 259 (2.744%) | 259 (2.744%) | 9,438 |

This shows no aggregate accuracy regression on these recordings. It does not
prove universal equivalence: low-precision batching can change close token
decisions, and individual transcripts can differ. A separate 100-recording
personal check uses automatic MAI transcripts, so its score is agreement,
not human-ground-truth accuracy. On the 99 successful pairs (7,107 words),
baseline had 261 mismatches (3.672%) and the update had 265 (3.729%), a
0.056-percentage-point increase. Three normalized transcripts changed,
including a compound-word hyphenation difference. These automatic references
cannot establish which variant is correct; the personal results do not show
strict transcript equivalence.

One recording reached the final token limit in both direct-session paths.
Token-limited text is rejected by the worker, so this is reported as a shared
failure and excluded from successful-pair WER, rather than counting its
unreturned repetition as a transcript. No human-set recording hit that limit.

The larger 128-token previous-hint profile passed the same 480 human-reference
clips and the personal check without adding reference errors relative to the
64-token candidate. Its accuracy-only run reused the immutable baseline
outputs; its timing differences are not used as paired performance evidence.

## Real-time release latency

On the same six recordings, median release-to-transcript delay fell from
**189.0 ms to 129.5 ms**, a **31.5% reduction**.
The short recordings improved most. All six transcripts matched exactly
across every baseline and updated repeat.

| Audio duration | Baseline release | Updated release | Lower delay |
| --- | ---: | ---: | ---: |
| 1.90 s | 157.7 ms | 62.5 ms | 60.4% |
| 6.63 s | 147.7 ms | 78.0 ms | 47.2% |
| 11.77 s | 192.2 ms | 142.2 ms | 26.0% |
| 18.90 s | 209.3 ms | 165.9 ms | 20.7% |
| 34.38 s | 185.8 ms | 116.8 ms | 37.1% |
| 82.87 s | 215.4 ms | 152.4 ms | 29.2% |

Each row is a per-clip median: three baseline runs (18 trials) and two
updated runs (12 trials), with two baseline runs before and one after the
updated repeats. The headline is the median of the six row latencies. Two
file warmups precede each process’s timed replay. This is a small descriptive
replay, not a production percentile or release-to-paste measurement.

The 100 ms profile was faster than 250/500 ms updates and than adding
50 ms decoder keep-warm ticks to 500 ms updates. Extra compiled LM/encoder
variants, coarser encoder synchronization, alternate head precision and a
confidence-triggered baseline retry did not provide a better measured
speed/accuracy tradeoff. They were left out.

## Reproduction and tests

Raw audio, dictionary terms, and private transcripts stay outside Git in
`~/dictation-dataset/granite5-next-2026-10-24/`. That directory contains frozen
baseline sources, manifests and provenance, tuning variants, paired evaluation
scripts, real-time Swift replay sources, and JSONL results. The paired 64-token
initial-hint candidate reduced final-pass median time from 110.0 to 79.2 ms on
the original human set and from 118.3 to 87.4 ms on the additional set. These
are hot-loop timings with one earlier partial, not release-to-paste latency.
The selected live-profile measurements are separate.

The 1x replay uses the production audio accumulator, Granite stream and process
client, with isolated preferences and no Keychain, microphone, or cloud access.
It sends 100 ms packets only when their audio becomes available. Client release
time includes final preparation, queued/cancelled work, IPC and transcription;
it excludes physical shortcut grace, cleanup, paste and target-app rendering.
Normal background apps stay open; measurements are local, not a leaderboard
result or a claim of an absolute maximum.

Run:

```sh
Scripts/test-dictate-granite-runtime.sh
Scripts/test-dictate-granite.sh
python3 Tests/DictateGraniteKeywordTests.py
./run.sh
```

The managed-runtime tests load only tiny synthetic weights, covering full
vocabulary projection against upstream, tied/untied heads, prefill KV state,
verified proposals, EOS, token caps, cancellation recovery, exact-input finish,
new-PCM invalidation, abort/new-recording isolation and stable-cut tail retention.
The Swift tests cover FIFO leases, cancellation, worker failures, restart and
WAV transport. Optional actual-model replay is documented in
`GraniteRuntime/README.md`.
