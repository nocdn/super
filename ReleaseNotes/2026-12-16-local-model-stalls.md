## Super

- Fix Super getting stuck and refusing to quit after a Cohere model unloaded while idle; dictation and file transcription with Cohere no longer stall behind it either.
- Quitting Super now always finishes within 10 seconds, even if something is still cleaning up.
- On-device models (Cohere, Bark, Phonon) that stop responding now fail the dictation within a time limit and restart on their own, instead of hanging every later dictation. The recording is kept for recovery as before.
- If Super Cleanup stops responding, the dictation uses the raw transcript instead of waiting, and Super Cleanup is skipped until it recovers.
