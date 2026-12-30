## Super

- Add a Smart / Fast rewrite mode picker (Smart by default) for AssemblyAI Dictation API in Dictate settings.
- Support AssemblyAI Dictation recordings over 2 minutes (up to 20 minutes) with automatic fallback to `/v1/transcribe`, plus faster live dictations via `/warm` connection reuse and immediate key-up flushing.
- Fix AssemblyAI live-upload chunk overflows, stereo microphone conversion, and 2-minute fallback cancellation races.
- Add on-device Super Cleanup v11 (Nanbeige 3B Metal 4) and smarter screen-context trimming that keeps headers, recent bottom lines, and technical terms from long screens.
