## Super

- Save every dictation's audio before it is sent, so a dropped connection, an error or a crash no longer loses the recording.
- Add Saved recordings to Settings → Dictate, with Retry, Copy Text, Show in Finder and Delete; pasted dictations are kept with their text for 7 days, failed ones until deleted.
- Retry dictations that failed on the network automatically, briefly in place and then in the background once the connection is back, with a notification to copy the recovered text.
- Transcribe recordings longer than 2 minutes when AssemblyAI falls back to a single request, by splitting them at pauses.
- Choose which on-device model the offline fallback uses.
- Load the offline fallback model only when the cloud looks unlikely to answer, instead of on every dictation.
