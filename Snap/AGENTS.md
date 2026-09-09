After every change you make for me, when you're done, make sure you kill any previous running instances, build the latest version, and launch the app for me to test — use `./run.sh` for that.

`./run.sh` installs to a fixed path with a stable Team ID signing identity so TCC permissions stick across rebuilds and Privacy settings does not fill up with old copies. Do **not** pass `--reset` unless I ask for a clean permission prompt, or System Settings is stuck showing broken/old Snap entries (`./run.sh --reset`).

Unless I explicitly ask for it, do not use computer use when working on this app.

OCR request diagnostics are always written to `~/Library/Logs/Snap/ocr-requests.jsonl`, with older records in `ocr-requests.1.jsonl` through `ocr-requests.4.jsonl` (10 MiB per file). Read these files directly when investigating OCR issues; no Settings control is needed. They contain request settings, timings, output, provider-exposed reasoning summaries, usage, and errors. Treat them as private screenshot content: keep them outside the repository and never commit their contents or credentials.
