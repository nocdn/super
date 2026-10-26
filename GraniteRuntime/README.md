# Granite Speech 5.0 2B runtime

Bundled code only; weights and Python wheels install separately in Super's
Application Support directory. No benchmark checkout or shell environment is
needed by the app. Bootstrap uses uv (verified pinned download if absent)
and a managed Python 3.12.13. Setup checks every model file against the
manifest before marking installation complete.

The settings status updates live through preparation, runtime setup, model
download (percentage of total model bytes), file checks, and model loading.
Cached files and resumed downloads count toward the percentage.

The optimized inference sources come from the local 2026-10-24 benchmark.
Target weights stay BF16; encoder/projector compute in FP16, drafting head
uses int8, and every speculative token is verified against target argmax.
Super uses 25-second quiet cuts. Partial updates run while recording;
the selected update interval and local measurements are documented in
`Docs/granite-performance.md`.

The source archive contains mlx-audio Python source at commit
76f35931cfe7db8f1f6b604d7b205ffe9d74ff8d; see MLX-AUDIO-LICENSE.txt (MIT).
Archive and wheel lock hashes are pinned in the manifest. The only
app-specific inference changes are a model-directory environment variable
and a bounded 330-second input queue for Super's five-minute file fallback.
The subprocess is offline during transcription; its only IPC is stdin/stdout.

Set up from Dictate settings or run `Scripts/setup-dictate-granite.sh` from
the repository root. Select Granite under Offline mode and enable
"Transcribe while you speak". The model warms at app launch or selection,
stays resident between holds, and unloads after two idle minutes. A later
hold reloads it while recording. Model inference receives all resampled
audio; the saved WAV separately trims edge silence as before.

Granite uses Super's existing shared dictionary directly during recognition,
including when cleanup is off. Each hold snapshots its terms; all previews,
quiet-cut segments, and final/file fallback use that snapshot. The worker
uses IBM's documented `transcribe the speech to text. Keywords: ...` prompt.
An empty/disabled dictionary preserves the original plain prompt. Prompt
budgeting is cached between holds with the same list; actual prompt length
is capped at 256 text tokens to bound prefill work. Very long lists use their
leading terms; saved words are never changed. This is a latency policy for
Super, below the model's documented 2,000-keyword capability.
Shortcut expressions such as `cmd+c` remain saved and available to cleanup
but are excluded from ASR hints: in the regression recording they caused
the model to drop a spoken Shift modifier. Other names, file names, and
product terms are retained.

`Scripts/test-dictate-granite.sh` checks recording isolation, cancellation,
worker restart/failure, timeouts, and WAV validation without app preferences
or microphone access. Add `--real GraniteRuntime "/path/to/installed/runtime"
"/path/to/audio.wav"` for actual 1x replay through Super's audio accumulator.

The rolling decoder merges the remaining prompt prefill and the first draft
verification. It projects only the hidden rows whose target predictions are
needed, retaining every vocabulary entry. Previously verified text and CTC
text are proposals only; rejected KV suffixes are trimmed. CTC work is deferred
while the previous transcript has a maximum-length alignment, since CTC
cannot outrank that alignment under the existing selection policy.

The worker promotes an in-flight pass when finish arrives with exactly the
same PCM, reuses a completed pass only within the same recording/epoch/sample
count, and retains a stable quiet-cut prefix when newer PCM is appended. All
new tail samples still receive final inference. Short previews have a bounded
token budget; capped previews are discarded and final decoding retains the
full budget. This prevents a quiet preview from aborting an otherwise valid
recording. No audio-silence shortcut or approximate token acceptance is used.

`Scripts/test-dictate-granite-runtime.sh` uses the managed Granite Python and
vendored dependencies to check draft equivalence, verified decoding/EOS/KV
rollback, and worker races without loading weights or accessing credentials,
app preferences, microphone, or network.

`Scripts/test-dictate-granite-setup.sh` checks immediate, ordered setup status
delivery using a tiny local subprocess. The runtime tests also check download
percentages for HTTP resumption and Xet without downloading any files.
