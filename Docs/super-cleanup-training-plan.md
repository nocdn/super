# Super Cleanup: training plan and data guide

Super Cleanup is Super's on-device dictation cleanup model: a full fine-tune of Qwen3.5-2B, run with MLX in `DictateSuperCleanup`. This document records where it stands, where every piece of the training pipeline lives, what Super now saves about each dictation, and the step-by-step plan for the next version (v7) built on that data. It is written so the work can resume from this file alone.

## Where things stand (2026-10-22)

The installed model is **v7** (`q2b-v7b-dpo-e1`). It is public on Hugging Face as [`Kayetic/super-cleanup-qwen3.5-2b`](https://huggingface.co/Kayetic/super-cleanup-qwen3.5-2b), commit `5d5f45f3d5769ecffee8c6781079fee228f3fbe7`. Super downloads that exact commit from **Dictate → Cleanup model → Super Cleanup → Download** when the model folder is missing (`DictateSuperCleanupDownload`).

| Version | Base | Data | Result on the blind eval |
| --- | --- | --- | --- |
| v4 (2B) | Qwen3.5-2B | data4: audited targets, unseen-word filter, hard cases | beat the old 2B 150–64 |
| v5 | Qwen3.5-2B | data5: + text already in the field, rules v2, targeted synthetic data | vs v4: 75–72, meaning errors 32 vs 53 |
| v6 | Qwen3.5-2B | data6: + window title, recent dictations; 2 epochs, lr 2e-5 | vs v5: 102–77, meaning errors 35 vs 45 |
| **v7** | Qwen3.5-2B | data7b: + 306 recent real dictations ×2 (restyled to the user's picks), 429 context decoys; then DPO on 1,015 pairs | vs v6: 42–26 on 150 held-out recent dictations (meaning errors 12 vs 24), 84–81 on the 330 (33 vs 38); confusable names 42/44 vs 34 |

v7 steps 1–8 below are done; their scripts are in `super-cleanup/v7/` (labels, style, decoys, eval, DPO sampling and pairs) and `ft/` (`prep7.py`, `modal_dpo.py`). Lessons: 2 epochs at lr 2e-5 beat 3 at 1e-5 again; decoys fixed lengthened names ("OpenCode Go") but not a wrong version that is both on screen and in a recent dictation, which DPO did; 2 DPO epochs lowered the chosen outputs' log-probability by 10 nats and scored worse than 1. Super also refuses any cleanup with a number the transcript never said (`DictateSuperCleanupNumbers`) and pastes the raw transcript instead; on the eval sets that tripped on 1 of 522 references and caught all 7 of v6's added versions.

Speed on an M5 Pro (`Scripts/test-dictate-super-cleanup.sh`, 150 items): median 183 ms, p90 469 ms per cleanup (v6: 174 / 461 ms) with prompt-lookup speculative decoding.

### The prompt

The system prompt is `DictateSuperCleanupModel.systemPrompt`, word for word as in training. The user message has one section per kind of context, in this order, each `(none)` when empty:

```
App: <frontmost app name>
Window: <focused window title, one line, ≤120 chars>
Dictionary: <the user's dictionary terms, comma-separated>
Screen:
<screen OCR at key-down, cut at a line break within 2,500 chars>

Recent:
- <previous dictation into the same app within 10 minutes, last 300 chars>
- <the one after it>

Field:
<the focused field's text before the cursor, last 600 chars from a word start>

Transcript:
<speech recognizer output>
```

Each model folder lists the sections it was trained with, and its version, in `super-cleanup.json`:

```json
{"version": "v6", "sections": ["app", "window", "dictionary", "screen", "recent", "field"]}
```

A folder without the file is treated as v5 (`app, dictionary, screen, field`). The Python twin of the Swift prompt is `prompt6.py`; it asserts the same layout as the Swift checks. Any new section needs:

1. a case in `DictateSuperCleanupModel.Section` and `userPrompt`;
2. the same change in the Python prompt;
3. training data that has the section, including empty and irrelevant examples;
4. a new model folder whose manifest lists it.

## Where everything lives

| What | Where |
| --- | --- |
| App code | `Super/DictateSuperCleanup*.swift` (actor, prompt and decoding, download), `Super/DictateDictationRecord.swift` (context and training log), `Super/DictateController.swift` (wiring) |
| Decoding checks | `Scripts/test-dictate-super-cleanup.sh [MODEL_DIR] [TRANSCRIPTS_JSON]` (greedy vs speculative, staged prefill, prompt layout, field clipping) |
| Installed model | `~/Library/Application Support/bartoszbak.org.Super/super-cleanup-qwen3.5-2b` (`-2b-v4`, `-2b-v5` and `-0.8b` are older copies) |
| Collected real data | `~/Library/Application Support/bartoszbak.org.Super/super-cleanup-data/` (`dictations.jsonl`, `audio/`) |
| Training pipeline | `~/dictation-dataset/super-cleanup/` (`ft/`: data prep, eval, training launcher; `rewrite/`: Muse labeling, audits, synthetic data; `requirements.txt`) |
| Checkpoints | Modal volume `super-cleanup-ft` (Hugging Face-format checkpoints: `q2b-v5`, `q2b-v6-lr2`, `q2b-v6-e3`, `q2b-v6-e3lr2`, `run5e3`, …) |
| Public model | `Kayetic/super-cleanup-qwen3.5-2b` on Hugging Face |

### Restoring the pipeline

The scripts use absolute `/tmp/ft` and `/tmp/rewrite` paths, from when they were written. To run them again:

```sh
ln -s ~/dictation-dataset/super-cleanup/ft /tmp/ft
ln -s ~/dictation-dataset/super-cleanup/rewrite /tmp/rewrite
uv venv /tmp/ft/.venv && uv pip install --python /tmp/ft/.venv/bin/python -r ~/dictation-dataset/super-cleanup/requirements.txt
```

Accounts and tools these steps assume:

- **Labeling model:** Muse Spark, through OpenCode Go (`rewrite/muse.py`). The key is read from `~/.local/share/opencode/auth.json` at run time and is never stored in a script. Muse returns 503 under load; every batch script resumes by skipping finished ids.
- **Training:** Modal (`ft/modal_train.py`). Launch with `FT_DATA=/tmp/ft/data6 nohup modal run --detach modal_train.py --run NAME --base Qwen/Qwen3.5-2B --epochs 2 --lr 2e-5 > NAME.log &`, and never kill the local client: even with `--detach`, a SIGTERM cancelled a run. Download each file of a run with `modal volume get` into a directory.
- **Hugging Face:** the `hf` CLI, logged in as `Kayetic`.

### Turning a checkpoint into a Super model

```sh
python -I trim_vocab.py /tmp/ft/RUN /tmp/ft/RUN-trim50k 50000            # 248K → ~53K tokens
mlx_lm convert --hf-path /tmp/ft/RUN-trim50k --mlx-path /tmp/ft/mlx-RUN-trim-4bit -q --q-bits 4 --q-group-size 64
# then set "tokenizer_class": "Qwen2Tokenizer" in tokenizer_config.json,
# and write super-cleanup.json with the version and sections
Scripts/test-dictate-super-cleanup.sh /tmp/ft/mlx-RUN-trim-4bit /tmp/ft/test_transcripts.json
```

## What Super now saves about each dictation

With **Save dictations for training** on (the default), each dictation that is pasted or copied adds lines to `super-cleanup-data/dictations.jsonl`. With **Save dictation audio** on (also the default), new recordings also save `audio/<id>.wav` (the exact prepared recognizer WAV), `audio/<id>-original.wav` (the full native-rate Float32 mono capture), and the existing `audio/<id>.m4a`. Nothing leaves the Mac, and the folder is not in git.

Since 2026-10-28, new records have `schemaVersion: 3` and also save the focused window's Accessibility text (`screenAccessibility`), so prompts can later be trained on OCR, Accessibility text or both. Reading it sets `AXManualAccessibility` on the target app so Electron apps expose their content. A 2026-10-28 check on 10 open windows found Vision's language correction does not hurt names (81.9% of technical tokens exact with it on, 81.3% off), so OCR is unchanged.

Since 2026-10-24, records have had `schemaVersion: 2` and preserve full OCR alongside the existing compact text. Original WAVs keep edge silence and every mono Float32 sample without resampling or integer quantization. Super already averages input channels to mono during capture; these files preserve that capture, not separate hardware channels. The original buffers are retained without copying at release, and all file encoding/writes run on a utility worker after pasting. At 48 kHz the three audio files use about 14 MB per recorded minute (the prepared files can be smaller after silence trimming). The existing save switches still control persistence. Earlier M4As and compact OCR records cannot recover discarded samples or text; they are left as they are.

A `"event": "dictation"` line:

| Field | Meaning |
| --- | --- |
| `schemaVersion` | `3` adds Accessibility text; `2` for records preserving original WAV and full OCR; absent in older records |
| `id` | UUID shared with the audio file and the matching `edit` line |
| `date` | key-down time (ISO 8601, UTC) |
| `provider`, `transcriptionModel` | the speech recognizer (e.g. `local-parakeet` with the Phonon or Parakeet model id) |
| `app`, `bundleID`, `windowTitle` | target app and focused window title at key-down |
| `dictionary` | the dictionary terms the cleanup was given |
| `screen` | existing compact OCR at key-down: whitespace trimmed per line, duplicate lines removed, capped at 6,000 characters; prompt builders can shorten this further |
| `screenFull` | all Vision-recognized lines in reading order, joined by newlines, with repetitions and recognized whitespace preserved and no text-length cap; stored locally, not substituted into cleanup prompts |
| `screenLineCount`, `screenFullLineCount`, `screenTruncated` | compact/full OCR line counts and whether the compact version was capped (present when capture succeeded) |
| `screenCaptureMilliseconds`, `screenOCRMilliseconds` | screen capture and recognition timings |
| `screenAccessibility` | the focused window's own text read through Accessibility at key-down (values, titles and descriptions of elements inside the window, secure fields skipped, de-duplicated, in tree order). Exact characters where OCR misreads (`mlx-lm` → `mlx-Im`), but apps expose different amounts, so it is saved alongside OCR, not instead of it. Training data only: never in cleanup prompts |
| `screenAccessibilityLineCount`, `screenAccessibilityElements`, `screenAccessibilityTruncated`, `screenAccessibilityMilliseconds` | its line and element counts, whether the 1.5 s / 20,000-element / 50,000-character budget cut it short, and how long it took |
| `recent` | the previous dictations into the same app within 10 minutes, as pasted |
| `field` | the focused field's text before the cursor at key-down (already cut to 600 chars) |
| `raw` | the recognizer's transcript, before cleanup |
| `cleaned`, `cleanupModel`, `cleanupMilliseconds` | the cleanup's output, which model made it (`super-cleanup`, `s1-mini`, a cloud model, or `none`) and how long it took |
| `superCleanupVersion` | the model folder's version (e.g. `v6`) when Super Cleanup made it |
| `pasted` | the text Super inserted |
| `insertion` | `inserted` (pasted into the field) or `clipboard` (fell back to the clipboard) |
| `audio`, `audioSeconds`, `recordedSeconds` | existing M4A path, duration of prepared recognition audio (silence trimmed), and duration of the whole capture |
| `audioWAV` | `audio/<id>.wav`: byte-identical 16 kHz PCM16 WAV produced by audio preparation for recognition/file fallback |
| `audioOriginal` | `audio/<id>-original.wav`: full untrimmed native-rate Float32 mono capture |
| `audioOriginalSampleRate`, `audioOriginalSampleCount`, `audioOriginalChannels`, `audioOriginalFormat` | original WAV's exact sample rate/count, one channel, and `float32` representation |

`raw`, `cleaned` and `cleanupModel` are missing when the recognizer formats its own text (cloud providers whose cleanup isn't optional). They are also missing when the recorded cleanup didn't produce the pasted text, as with a discarded release speculation.

Audio path fields are added only after the corresponding file saves successfully. A failed audio write still permits the text/context record to save. Missing or failed OCR saves empty `screen`/`screenFull` strings. Test with `Scripts/test-dictate-records.sh` (isolated folders and stub app dependencies; no production preferences, microphone, screen, Keychain or network access) and `Scripts/test-dictate-audio-processor.sh` (sample-bit fidelity at 16/44.1/48 kHz, concurrent archiving, and unchanged prepared audio).

An `"event": "edit"` line follows a pasted dictation when the field could be read:

| Field | Meaning |
| --- | --- |
| `afterPaste` | the field's value 0.5 s after the paste |
| `final` | its last non-empty value before it emptied (a sent message), or after 90 s of polling every 2 s |
| `changed` | whether the user changed anything |
| `seconds` | how long it was watched |

Long field values keep a 4,000-character window starting 500 characters before the paste. The difference between `afterPaste` and `final` around the pasted text is the user's edit. That diff can also include text typed after the dictation, or a later dictation pasted into the same field, so it needs the classification in step 2.

Super's log (`~/Library/Logs/Super/Super.log`) has the same information per dictation, including the cleanup's exact inputs and timings: search for `Dictate raw transcript`, `Dictate cleanup finished`, `Dictate focus context captured` and `Dictate screen context captured`.

## The v7 plan


### 1. Inventory the collected data

Write `ft/real_inventory.py`. It reads `dictations.jsonl` and joins `edit` lines by `id`, then reports:

- the number of dictations, their total and median `audioSeconds`, and the count per `app`, `provider` and `cleanupModel`;
- how many have a screen, a field, recent dictations and audio;
- the edit rate (`changed` true) per cleanup model, and the median edit size as a word-level diff of the pasted span.


### 2. Classify the edits

For every changed edit, locate the pasted text in `afterPaste` (it ends where the field's pre-dictation text ends) and the same region in `final`. Then ask Muse to classify each diff, in batches, given `raw`, `pasted` and the before/after region:

- **correction**: the user fixed the cleanup's or recognizer's mistake (a misspelled name, a wrong word, a dropped clause, wrong punctuation). The corrected region is a gold target.
- **revision**: the user changed their mind or added content. It says nothing about the cleanup; keep the pre-edit target.
- **continuation**: text typed or dictated after the paste. Ignore it.

Keep the classified edits in `rewrite/real_edits.jsonl`. Corrections are also the best source of new dictionary terms: names the user had to fix by hand. List them for the user to confirm.

### 3. Reference transcripts from the audio

For every record with audio:


The output is `real_transcripts.jsonl` with `{id, mai, phonon, parakeet}`.

### 4. Label the real dictations

Run a new `rewrite/audit_real.py`, modeled on `audit5.py` with the same `RULES` in `audit4.py`. For each record and each input (`raw`, `phonon`, `parakeet`), Muse writes the target from:

- the transcript, with the full context (app, window, dictionary, screen, recent, field);
- the MAI reference, used only to recover words the transcript garbled in a way a careful reader could undo from context;
- the edit-corrected text as a strong hint for that dictation;
- the cleanup output that was pasted, as the current target to check.

Drop items the audit marks `drop`, and apply the unseen-word filter (`ft/unseen.py`, with window, recent and field added to the context). How often the real target differs from what was pasted is itself a useful measure of the installed model.

### 5. A real-data eval slice

Hold out the most recent ~150 real dictations, a time split so nothing from their sessions leaks into training as `recent` context. Add them to the eval as slice `super-real` with:

- the step 4 targets as references;
- the user's corrected text, where there is one, as a second reference that outranks the first.

Also keep the existing 330 eval6 items (`ft/eval4/items6.json`) so results stay comparable with v4–v6.

### 6. Calibrate the style rules with the user

This takes about 10 minutes. Pick 30 real held-out dictations where two candidates differ only in style (v6 output vs the step 4 target, or two v7 candidates), shown blind side by side. The user picks one or "same". Turn the picks into explicit rules in `RULES` covering:

- splitting run-on sentences;
- commas after short openers;
- how much filler to keep ("I don't know", "Oh, yeah");
- how numbers and shortcuts are written.

Then re-run the audit (step 4, and `audit5.py` over the older data) with the updated rules, priority items first.

### 7. Build data7 and train the SFT model

Write `ft/prep7.py`, extending `prep6.py`:

- add the real examples with their real context, two inputs each (Phonon and Parakeet re-transcriptions), weighted 2× because they match the deployment distribution best;
- keep the field split-continuation, mismatched-screen, unrelated-field and unrelated-recent augmentations;
- keep the hard-case and targeted synthetic sets;
- exclude every eval id and every held-out session.

Train the 2B at 2 epochs, lr 2e-5, the best v6 setting. Also try 3 epochs at 1e-5 if the real share is large: it had the fewest meaning errors in the v6 sweep. Judge both against v6 on all slices, `super-real` first.

### 8. Preference training against meaning errors

The remaining errors are mostly dropped clauses and conditions, flipped questions, and occasional invented words. SFT on single targets doesn't penalize them directly.

1. For each training prompt, sample 4 outputs from the v7 SFT model at temperature 0.7, plus the greedy output.
2. Muse (with `judge.py`'s faithfulness rules) marks each output's meaning errors against the reference.
3. Pairs: chosen = a faithful output (or the reference), rejected = one with a meaning error. Keep 3–5K pairs, balanced across slices.
4. DPO with TRL on Modal from the SFT checkpoint: beta 0.1, lr 5e-7 to 1e-6, 1 epoch. Watch that the chosen outputs' log-probabilities don't collapse.
5. Ship only if meaning errors drop and the style win rate doesn't.

### 9. Real recognizer noise for the synthetic pairs

The synthetic pairs' transcripts are Muse's imitation of recognizer noise. Replace them with the real thing:

1. Speak each pair's clean text with macOS voices (`say -v <voice> -o x.aiff`, several voices and rates), or a neural TTS for more natural prosody.
2. Run Phonon and Parakeet on the audio.
3. Use their output as the transcript, keeping the clean text as the target.

Keep only pairs whose recognizer output differs from the clean text in a realistic way (word error rate 2–25%). This mainly teaches real misheard names.

### 10. Evaluate, then ship

- **Judge:** `ft/eval4/judge.py` (Muse, blind, faithfulness first). Judge each pair in both orders and count a win only when both orders agree, to remove position bias.
- **Ship bar:**
  - fewer meaning errors than v6 on `super-real` and in total;
  - at least as many wins as losses on every slice;
  - no loops in 330 + 150 greedy runs;
  - `Scripts/test-dictate-super-cleanup.sh` passes, with median and p90 latency within 10% of v6.
- **Install:**
  1. Convert and trim as above.
  2. Write `super-cleanup.json` with `"version": "v7"` and the sections.
  3. Keep the old folder as `-v6` and copy the new one in.
  4. Run `./run.sh`.
- **Publish:**
  1. Upload the folder and an updated model card to `Kayetic/super-cleanup-qwen3.5-2b`.
  2. Set `DictateSuperCleanupDownload.revision` to the new commit.
  3. Commit.

  A version with new prompt sections must ship together with the app code that builds them.

### Later options

- **Qwen3.5-4B:** same architecture, so everything above carries over. Expect better names and fewer errors at about twice the latency (estimated 400–450 ms median). Training it needs an 80 GB GPU on Modal.
- **Personalized speech recognition:** the saved audio with MAI references is exactly what's needed to fine-tune Parakeet or Phonon on this voice, mic and vocabulary. Better transcripts help the cleanup more than anything after them.
- **Automatic dictionary suggestions:** names from step 2 corrections and from repeated screen terms, offered in settings.
- **Shadow evaluation:** run Super Cleanup in the background on dictations cleaned by another model, to compare against the user's edits. Only worth it if that model stays in daily use.
- **A shareable model** trained only on synthetic and non-personal data, if the public model should stop carrying personal dictation patterns.

## Lessons from v1–v6

- Judge blind and look at the outputs. Word distance to a reference picked the worst model in the first round. Validation loss isn't comparable across datasets either: the 3-epoch v6 runs had worse loss but fewer meaning errors.
- Targets must be the clean version of *this* input. Labels written from a better recognizer's transcript taught the model to invent words, which the audits and the unseen-word filter fixed.
- Every context section needs negative examples (unrelated screens, fields and recent dictations), or the model copies from context.
- Window titles written by the labeler sometimes repeated the dictation; 42 such titles were blanked.
- Held-out dictations must never appear as `recent` context in training prompts.
- Cut-off dictations (released mid-sentence) and long self-repeating rambles caused loops until they were in the data. Super still guards against loops and runaway output and pastes the raw text instead.
- Qwen3.5's own multi-token-prediction head reached 94% draft acceptance but was slower than plain decoding. Prompt lookup from the transcript is the speculation to use.
- Modal: launch long runs with `nohup … --detach` and never kill the client. Download every file of a run individually with `modal volume get`.
- Muse prompts say "they" for the speaker.

## Privacy

Everything in `super-cleanup-data` (text, screen OCR, field text and audio) stays on this Mac, and is not in git or on Hugging Face. Only the labeling steps send dictation text and context to Muse (OpenCode Go, Contributor terms), and the reference step sends audio to MAI. Both were accepted for this project. The public v6 model was trained partly on the user's own dictations; its model card says so.
