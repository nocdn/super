# Microsoft AI dictation

Choose **Super Settings → Dictate → Provider → Microsoft AI**. The model is **MAI-Transcribe-2-Streaming**, served by Microsoft Foundry. A deployment and resource API key are required.

## Get access

1. Create or select a [Microsoft Foundry resource](https://learn.microsoft.com/en-us/azure/ai-services/multi-service-resource) in your Azure subscription. Sweden Central is a nearby serving region for UK users; check the [current region list](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe-2-streaming#availability-and-regions).
2. Open your project in [Microsoft Foundry](https://ai.azure.com). Select **Build → Models → Deploy a base model**, find **MAI-Transcribe-2-Streaming**, and deploy it. Record the deployment name you choose.
3. Open the parent Foundry resource in the [Azure portal](https://portal.azure.com), then **Resource Management → Keys and Endpoint**. Copy a resource key privately into Super's **Microsoft AI API Key** field. Super stores it in Keychain.
4. Fill **Foundry resource** with the resource name or its root endpoint, for example `https://my-resource.services.ai.azure.com/`. Fill **Deployment** with the exact deployment name from step 2. Project URLs ending in `/api/projects/...` are not resource-root endpoints.
5. Leave **Language** on **Automatic** for multilingual dictation, or choose one of the 60 supported languages if detection gets it wrong.

See Microsoft's [Realtime API guide](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe-2-streaming-realtime) for setup and authentication. The streaming model is currently in public preview. Model availability and deployment permissions depend on your Azure subscription.

## Streaming and latency

Super opens the WebSocket at shortcut-down, while recording begins. It waits for `session.created`, configures 16 kHz mono PCM16 with manual commits and no server noise reduction, then waits for `session.updated` before sending audio. Audio captured during setup stays buffered locally.

Normal appends target 20 ms, with a 100 ms maximum for catching up after setup. Conversion and sends run away from the microphone thread, with one ordered send at a time. Deltas are appended verbatim; provisional suffixes replace the previous suffix. At release, Super flushes every remaining sample and immediately sends `input_audio_buffer.commit`. It pastes after the explicit `completed` response, without a socket-close round trip or added silence.

There is one commit per dictation to retain context. There are no unsupported streaming delay, prompt, dictionary, or turn-detection options. Language is sent as a hint. The app's usual cleanup remains available after transcription.

If the stream fails, closes before completion, or exceeds the five-second finalization budget, Super retries the complete WAV with [MAI-Transcribe-2 fast transcription](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe?pivots=programming-language-rest), using the same resource key and selected language. The resource must also support that API. A rejected API key is surfaced directly. Cancellation does not start a retry.

## Verification

Run `Scripts/test-dictate-networking.sh`. It checks endpoint validation, authentication headers, configuration and event schemas, and fallback requests. Its loopback WebSocket tests use the production stream client and adapter with synthetic audio, covering delayed setup, audio ordering and preservation, completed transcripts, authoritative empty finals, disconnects, timeouts, and authentication failures. Tests do not access app preferences, Keychain, the microphone, or Microsoft's API.

Live accuracy and release latency still require a deployed model and API key; local mock timings do not measure Microsoft service performance.
