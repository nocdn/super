## Super

- Speed up Cohere Transcribe 2 (2B and Nano) on Apple silicon with quantized Metal encoder/decoder kernels, automatic per-GPU precision selection, and lower unified memory usage.
- Precompile Cohere Metal kernels and cache GPU pipelines on disk for faster model startup and switching.
- Transcribe long Cohere dictations (>35 s) in background chunks so release-to-paste latency stays low even on minute-long recordings.
- Start Cohere transcription immediately on key release for short holds, skip the post-release grace delay on holds of 7 seconds or longer, and play the stop cue off the main thread.
- Fix back-to-back dictation clipboard re-preparation after a delayed clipboard restore and keep unbundled self-check test logs out of `Super.log`.
