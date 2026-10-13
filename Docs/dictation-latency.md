# Dictation latency

Super prepares audio incrementally while recording. A synthetic 60-second fixture on the M5 Pro left 0.18–0.30 ms of preparation after stop at 16/48 kHz. Recent live dictations likewise logged preparation rounded to 0 ms. The remaining opportunities were clipboard preservation, accessibility requests and microphone teardown.

## Changes

Clipboard preservation now starts when recording begins. Completed snapshots release their clipboard transaction immediately; insertion validates the clipboard's change count and captures a fresh snapshot if the user copied something in the meantime. Repeated preparation shares an unchanged capture. A stale in-flight capture is canceled rather than delaying insertion on an obsolete promised clipboard flavor.

Paste-target preparation reads value, selection, role and subrole together. Standard text-entry roles already satisfy the existing editability policy and skip the two additional mutability requests. This reduces six separate attribute requests to one for ordinary text inputs. Verification reads value and selection together, preserving the existing acceptance checks and polling cadence. Bridges that do not implement batched reads retain the individual-read fallback.

Microphone teardown previously took roughly 50–61 ms in recent live logs, before transcription could start. Super now seals the audio accumulator first and hands the old engine to a background shutdown worker. Accepted tap callbacks include streaming delivery inside the accumulator's seal barrier: sealing waits for the final accepted buffer and prevents later buffers from reaching the level display or provider. Transcription can overlap hardware shutdown. A new recording awaits the previous engine's shutdown before starting another engine; canceling that wait does not start capture.

## Measurements and limits

`Scripts/test-dictate-clipboard.sh --benchmark` measures the real preservation helper using private named pasteboards, a stub paste target and no keyboard events, app preferences, credentials or network requests. Each mode runs 15 times. Measurements on 2026-10-13:

| Clipboard preparation | Median transcript-ready to paste-dispatch callback | p90 |
| --- | ---: | ---: |
| None | 91.92 ms | 93.51 ms |
| Begins at release, with a simulated 10 ms transcription | 80.32 ms | 81.83 ms |
| Completes while recording | 0.68 ms | 0.87 ms |

These timings isolate clipboard work. They exclude transcription, real accessibility queries, keyboard event delivery and target application rendering. The old path already overlapped preservation with transcription, so the practical saving depends on transcript latency and whether the clipboard changed during recording.

After the clipboard and accessibility changes, a real Phonon dictation logged 9 ms from transcript readiness to paste dispatch. Its full insertion measurement was 167 ms because it also included accessibility verification. This live sample preceded the background hardware shutdown change. The asynchronous teardown improvement still needs live release-to-paste comparison; the audio tests verify the seal and stream-delivery ordering without accessing the microphone.

## Timing fields and checks

The existing completion log now includes `pasteDispatchMilliseconds` (transcript ready to posted paste) and `releaseToPasteMilliseconds` (recording-end callback to posted paste). `insertionMilliseconds` still includes verification, and `endToEndMilliseconds` includes the recording teardown. A clipboard fallback with no dispatched paste reports the dispatch fields as unavailable. Posting a paste is distinct from the target application rendering its text.

Run:

```sh
Scripts/test-dictate-clipboard.sh
Scripts/test-dictate-clipboard.sh --benchmark
Scripts/test-dictate-audio-processor.sh
Scripts/test-dictate-shortcut.sh
Scripts/test-dictate-networking.sh
Scripts/benchmark-dictate-audio.sh
./run.sh
```

Clipboard checks cover unchanged capture reuse, cancellation of stale in-flight captures, clipboard changes, restoration, cancellation and rejected pastes. The audio checks block an accepted streaming callback while sealing, verify sealing waits for it, confirm all accepted samples survive, and reject delivery of any subsequent callback.
