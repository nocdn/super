## Super

- Add Fish Audio as a dictation provider with Transcribe Stream 1 (preview), which streams while you speak and falls back to Transcribe 1 Pro if the stream fails.
- Add a Turn splitting setting for Fish Audio (Smart, On pauses, Off), defaulting to Smart.
- Pass up to 100 dictionary terms to Fish Audio while streaming.
- Still paste dictations when the clipboard holds content too large to preserve, leaving the transcript in the clipboard instead of failing.
- When saving dictations for training, also record the focused window's Accessibility text alongside the screen OCR; secure fields are skipped and it never goes into cleanup prompts.
