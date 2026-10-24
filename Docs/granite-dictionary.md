# Granite dictionary support

Granite uses the existing shared Dictate dictionary during recognition,
including with cleanup off and with "Transcribe while you speak" on or off.
Edit the same Dictionary field under the Granite model. Changes apply to
the next recording; turning Dictionary off restores the original ASR prompt.
Saved words are unchanged, and other local models keep their existing behavior.

The worker follows [IBM's keyword-biasing prompt](https://huggingface.co/ibm-granite/granite-speech-5.0-2b):
`transcribe the speech to text. Keywords: ...`. IBM supports up to 2,000
keywords. Super bounds its interactive prompt to 256 actual text tokens and
uses the leading terms that fit. It caches prompt budgeting for unchanged
lists. All partials, segments, final decoding, and a failed stream's file
retry use the recording's dictionary snapshot. There is no extra model pass.

Shortcut expressions such as `cmd+c` stay saved for cleanup but are excluded
from ASR hints. In a real recording, including that expression made Granite
drop a spoken Shift modifier. Excluding shortcut shorthand preserved the
modifier across file and live checks. File names, product names, Unicode
names, and multiword phrases remain eligible.

## Validation on this M5 Pro, 2026-10-24

Tests used the existing 32-entry dictionary: 30 recognition terms and two
shortcut expressions. Audio and terms stayed local. Each paired comparison
used the same warmed model, with dictionary-on/off order alternating.

| Check | Dictionary off | Dictionary on |
| --- | ---: | ---: |
| Human-reference word errors, 360 clips / 6,803 words | 182 (2.675%) | 176 (2.587%) |
| Median file time on those 360 clips | 103.9 ms | 111.2 ms |
| Median release latency, two paired 1x replays | 164.2 ms | 172.8 ms |

The live comparison replayed the same 6.592-second recording twice per mode
in 100 ms packets. It is a small latency check, not a production percentile.
The accuracy result shows no aggregate regression on this set; the small
improvement does not establish a general accuracy gain. Keyword biasing can
still change individual transcriptions.

The Swift capture/IPC path also passed a real 1x replay with the dictionary:
159.5 ms after release, every PCM sample delivered, and identical live/batch
text. Isolated tests cover dictionary snapshots, JSON/Unicode transport,
clearing between recordings, cancellation, FIFO holds, worker failure,
model-specific dictionary limits, and prompt validation. A 2,000-term stress
list stayed within the 256-token budget and was cleared for the next hold.

Run `python3 Tests/DictateGraniteKeywordTests.py`,
`Scripts/test-dictate-granite.sh`, and `Scripts/test-dictate-networking.sh`.
The Granite test accepts `--dictionary /path/to/terms.json` before its
`--real` arguments for a local-model replay. The paired measurement script
is `Scripts/benchmark-dictate-granite-dictionary.py`; all inputs and output
paths are explicit, and its reference type distinguishes human accuracy
from agreement with automatic transcripts.
