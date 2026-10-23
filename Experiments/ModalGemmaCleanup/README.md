# Modal Gemma cleanup (experimental)

A temporary Dictate cleanup path: Gemma 4 26B-A4B (QAT int4) on a scale-to-zero Modal GPU, woken at key-down and given the same context Super Cleanup gets. Pick **Dictate → Cleanup model → Gemma 4 26B (Modal GPU, experimental)**.

## Flow

1. **Key-down + 3 s.** Holds shorter than `wakeDelay` never wake a GPU. After it, `DictateModalGemmaSession` opens `wss://kayetic--super-gemma-cleanup-gemmacleanup-web.us-east.modal.run/cleanup`, which restores the worker's GPU memory snapshot.
2. **Worker up.** Super sends the app, window title, dictionary, screen OCR, recent dictations and field text. The worker prefills that prompt prefix into vLLM's prefix cache, replies `context_ok`, and the Dictate pill gives a small bump.
3. **While speaking.** Each finished local transcription block is sent as a `partial` and prefilled too.
4. **Release after the bump.** The final transcript goes over the open socket; only its last tokens and the rewrite run. Super pastes the result. It pastes the raw transcript instead if the reply takes over 6 s or adds a number the speaker never said.
5. **Release before the bump.** The socket is dropped at once and the raw transcript is pasted. With `scaledown_window=2` the worker stops about 2 s after it finishes restoring.

The socket closes when the dictation is pasted (Super sends `bye`, then a normal close), so the worker scales down between dictations. Super pings every 10 s; the worker drops a socket silent for 30 s, or 5 s after its result, so a lost close cannot keep the GPU billed.

## Auth

The endpoint has `requires_proxy_auth=True`: Modal refuses any request without a proxy-auth token before a GPU starts. Create one in the Modal dashboard (Settings → Proxy Auth Tokens) and paste its ID (`wk-…`) and secret (`ws-…`) into Dictate's cleanup settings; Super keeps them in Keychain and sends them as `Modal-Key` / `Modal-Secret`. Without a token Super never wakes the worker and pastes the raw transcript.

## Files

- `gemma_cleanup.py`: image, prompt, engine settings and protocol notes.
- `app.py`: the deployed worker (`modal deploy app.py`).
- `bench.py`: latency sweep on saved dictations (`modal run bench.py --configs rtx:none,rtx:mtp2`). Results go to `results/`, which is git-ignored because the prompts contain screen text.

Run Modal with any client ≥ 1.5, e.g. `~/parakeet-bench/.venv/bin/modal`.
