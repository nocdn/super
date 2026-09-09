After every change you make for me, when you're done, make sure you kill any previous running instances, build the latest version, and launch the app for me to test — use `./run.sh` for that.

`./run.sh` installs Super to a fixed path with a stable Team ID signing identity so TCC permissions stick across rebuilds and Privacy settings does not fill up with old copies. Do **not** pass `--reset` unless I ask for a clean permission prompt, or System Settings is stuck showing broken/old Super entries (`./run.sh --reset`).

This repo also contains Snap (`Snap/`). Shared settings UI lives in `Shared/SharedUI`. Use `./run.sh snap` or `./Snap/run.sh` when the work is Snap-only; `./run.sh both` builds and launches Super then Snap.

Quick Chat tests and benchmarks must not read or modify production Keychain credentials or require authorization prompts. Run linked-app UI checks only through the isolated test runner (`Scripts/test-quick-chat-transcript-loading.sh`), which blocks Keychain access and network requests. Do not launch raw benchmark executables that initialize real app preferences without this isolation.
