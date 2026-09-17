import AVFoundation
import Foundation

@main
private enum DictateNetworkingTests {
    static func main() {
        sessionFactoryUsesIsolatedEphemeralConfiguration()
        transcriptionRequestsPreserveProviderSchemas()
        warmupRequestsAreCredentialFreeAndSameOrigin()
        deepgramCatalogContainsOnlyCurrentBatchModels()
        deepgramResponsesDecodeTheFirstTranscript()
        assemblyAICatalogContainsOnlyDictation()
        assemblyAIResponsesPreferTheRewrite()
        assemblyAILiveFramingIsConfigFirst()
        assemblyAILivePCMConversionIsClampedLE()
        assemblyAILiveUploadValidatesBeforeNetworking()
        assemblyAISyncCatalogContainsOnlyLocalRewrite()
        assemblyAISyncRequestsSendAudioOnly()
        assemblyAISyncResponsesDecodeVerbatim()
        assemblyAISyncLiveTargetUsesSyncEndpoint()
        s1MiniPromptMatchesTheModelCard()
        s1MiniTokenCapTracksInputLength()
        parakeetCatalogContainsOnlyLocalModel()
        parakeetNeedsNoAPIKey()
        parakeetWarmupIsLocalhostAndCredentialFree()
        offlineFallbackTriggersOnlyWhenUnreachable()
        onlineSwitchKeepsLastOnlineChoice()
        localModelsAreExcludedFromThePicker()
        openRouterDefaultMigratesToMAI2()
        HTTPFailuresUseStableLocalMappings()
        realTimeFactorCalculations()
        successfulDiscoveryReconcilesModels()
        discoveryFallbackPreservesTheStoredSelection()
        print("Dictate networking tests passed")
    }

    private static func sessionFactoryUsesIsolatedEphemeralConfiguration() {
        let configuration = DictateURLSessionFactory.makeConfiguration()
        expect(configuration.urlCache == nil, "URL caching must be disabled")
        expect(
            configuration.httpCookieStorage == nil,
            "cookie storage must be disabled"
        )
        expect(
            configuration.httpShouldSetCookies == false,
            "responses must not set cookies"
        )
        expect(
            configuration.requestCachePolicy == .reloadIgnoringLocalCacheData,
            "requests must ignore local caches"
        )

        let first = DictateURLSessionFactory.makeSession()
        let second = DictateURLSessionFactory.makeSession()
        defer {
            first.invalidateAndCancel()
            second.invalidateAndCancel()
        }
        expect(first !== second, "clients must receive dedicated sessions")
    }

    private static func transcriptionRequestsPreserveProviderSchemas() {
        let audio = Data("RIFFtestWAVE".utf8)
        let boundary = "Super-Dictate-Test-Boundary"
        let openRouter = DictateTranscriptionClient.openRouterRequest(
            audioData: audio,
            format: "wav",
            mimeType: "audio/wav",
            modelID: DictateProviderCatalog.maiTranscribe.id,
            apiKey: "test-openrouter-key",
            boundary: boundary
        )
        expect(
            openRouter.url?.absoluteString
                == "https://openrouter.ai/api/v1/audio/transcriptions",
            "OpenRouter endpoint changed"
        )
        expect(openRouter.httpMethod == "POST", "OpenRouter must use POST")
        expect(openRouter.timeoutInterval == 120, "transcription timeout changed")
        expect(
            openRouter.cachePolicy == .reloadIgnoringLocalCacheData,
            "OpenRouter request must ignore caches"
        )
        expect(
            openRouter.value(forHTTPHeaderField: "Authorization")
                == "Bearer test-openrouter-key",
            "OpenRouter authorization schema changed"
        )
        expect(
            openRouter.value(forHTTPHeaderField: "Content-Type")
                == "multipart/form-data; boundary=\(boundary)",
            "OpenRouter content type changed"
        )
        expect(
            openRouter.value(forHTTPHeaderField: "Accept") == "application/json",
            "OpenRouter accept header changed"
        )
        expect(
            openRouter.value(forHTTPHeaderField: "HTTP-Referer")
                == "https://github.com/bartek",
            "OpenRouter referer changed"
        )
        expect(
            openRouter.value(forHTTPHeaderField: "X-OpenRouter-Title") == "Super",
            "OpenRouter title changed"
        )

        let prefix = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"model\"\r\n",
            "\r\n",
            "\(DictateProviderCatalog.maiTranscribe.id)\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"response_format\"\r\n",
            "\r\n",
            "json\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n",
            "Content-Type: audio/wav\r\n",
            "\r\n",
        ].joined()
        var expectedMultipartBody = Data(prefix.utf8)
        expectedMultipartBody.append(audio)
        expectedMultipartBody.append(Data("\r\n--\(boundary)--\r\n".utf8))
        expect(
            openRouter.httpBody == expectedMultipartBody,
            "OpenRouter must send WAV in the official multipart fields"
        )
        expect(
            openRouter.value(forHTTPHeaderField: "Content-Length")
                == String(expectedMultipartBody.count),
            "OpenRouter content length changed"
        )

        let smallest = DictateTranscriptionClient.smallestAIRequest(
            audioData: audio,
            apiKey: "test-smallest-key"
        )
        expect(
            smallest.url?.absoluteString
                == "https://api.smallest.ai/waves/v1/stt/?model=pulse-pro&language=en&word_timestamps=false&diarize=false&emotion_detection=false",
            "Smallest.ai endpoint or query schema changed"
        )
        expect(smallest.httpMethod == "POST", "Smallest.ai must use POST")
        expect(smallest.timeoutInterval == 120, "transcription timeout changed")
        expect(
            smallest.cachePolicy == .reloadIgnoringLocalCacheData,
            "Smallest.ai request must ignore caches"
        )
        expect(smallest.httpBody == audio, "Smallest.ai must receive the complete WAV file")
        expect(
            smallest.value(forHTTPHeaderField: "Authorization")
                == "Bearer test-smallest-key",
            "Smallest.ai authorization schema changed"
        )
        expect(
            smallest.value(forHTTPHeaderField: "Content-Type")
                == "application/octet-stream",
            "Smallest.ai content type changed"
        )
        expect(
            smallest.value(forHTTPHeaderField: "Content-Length")
                == String(audio.count),
            "Smallest.ai content length changed"
        )
        expect(
            smallest.value(forHTTPHeaderField: "Accept") == "application/json",
            "Smallest.ai accept header changed"
        )

        let deepgram = DictateTranscriptionClient.deepgramRequest(
            audioData: audio,
            mimeType: "audio/wav",
            modelID: DictateProviderCatalog.nova3.id,
            apiKey: "test-deepgram-key"
        )
        expect(
            deepgram.url?.absoluteString
                == "https://api.deepgram.com/v1/listen?model=nova-3&smart_format=true&diarize=false&utterances=false&multichannel=false",
            "Deepgram batch endpoint or query schema changed"
        )
        expect(deepgram.httpMethod == "POST", "Deepgram must use POST")
        expect(deepgram.timeoutInterval == 120, "Deepgram request timeout changed")
        expect(
            deepgram.cachePolicy == .reloadIgnoringLocalCacheData,
            "Deepgram request must ignore caches"
        )
        expect(deepgram.httpBody == audio, "Deepgram must receive the complete WAV file")
        expect(
            deepgram.value(forHTTPHeaderField: "Authorization")
                == "Token test-deepgram-key",
            "Deepgram authorization schema changed"
        )
        expect(
            deepgram.value(forHTTPHeaderField: "Content-Type") == "audio/wav",
            "Deepgram content type changed"
        )
        expect(
            deepgram.value(forHTTPHeaderField: "Content-Length")
                == String(audio.count),
            "Deepgram content length changed"
        )
        expect(
            deepgram.value(forHTTPHeaderField: "Accept") == "application/json",
            "Deepgram accept header changed"
        )

        let assemblyAI = DictateTranscriptionClient.assemblyAIRequest(
            audioData: audio,
            format: "wav",
            mimeType: "audio/wav",
            apiKey: "test-assemblyai-key",
            boundary: boundary
        )
        expect(
            assemblyAI.url?.absoluteString
                == "https://dictation.assemblyai.com/v1/transcribe/live",
            "AssemblyAI Dictation endpoint changed"
        )
        expect(assemblyAI.httpMethod == "POST", "AssemblyAI must use POST")
        expect(
            assemblyAI.timeoutInterval == 90,
            "AssemblyAI transcription timeout changed"
        )
        expect(
            assemblyAI.cachePolicy == .reloadIgnoringLocalCacheData,
            "AssemblyAI request must ignore caches"
        )
        expect(
            assemblyAI.value(forHTTPHeaderField: "Authorization")
                == "test-assemblyai-key",
            "AssemblyAI must send the raw API key without a Bearer prefix"
        )
        expect(
            assemblyAI.value(forHTTPHeaderField: "Content-Type")
                == "multipart/form-data; boundary=\(boundary)",
            "AssemblyAI content type changed"
        )
        expect(
            assemblyAI.value(forHTTPHeaderField: "Accept") == "application/json",
            "AssemblyAI accept header changed"
        )

        let assemblyPrefix = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"config\"\r\n",
            "Content-Type: application/json\r\n",
            "\r\n",
            "{}\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"\r\n",
            "Content-Type: audio/wav\r\n",
            "\r\n",
        ].joined()
        var expectedAssemblyBody = Data(assemblyPrefix.utf8)
        expectedAssemblyBody.append(audio)
        expectedAssemblyBody.append(Data("\r\n--\(boundary)--\r\n".utf8))
        expect(
            assemblyAI.httpBody == expectedAssemblyBody,
            "AssemblyAI must send config first, then the WAV audio part"
        )
        expect(
            assemblyAI.value(forHTTPHeaderField: "Content-Length")
                == String(expectedAssemblyBody.count),
            "AssemblyAI content length changed"
        )
    }

    private static func warmupRequestsAreCredentialFreeAndSameOrigin() {
        let endpoints: [(DictateProvider, String)] = [
            (.smallestAI, "https://api.smallest.ai/health"),
            (.deepgram, "https://api.deepgram.com/v1/models/bf05427e-a1f1-4ced-a976-38b2f3533d8d"),
            (.assemblyAI, "https://dictation.assemblyai.com/warm"),
            (.openRouter, "https://openrouter.ai/api/v1/models?limit=1"),
        ]
        for (provider, endpoint) in endpoints {
            let request = DictateTranscriptionClient.warmupRequest(provider: provider)
            expect(request.url?.absoluteString == endpoint, "Warmup endpoint changed")
            expect(request.httpMethod == "GET", "Warmup must not invoke inference")
            expect(request.httpBody == nil, "Warmup must not send audio")
            expect(request.value(forHTTPHeaderField: "Authorization") == nil, "Warmup must not send a key")
            expect(request.timeoutInterval == 5, "Warmup must have a short timeout")
            expect(request.cachePolicy == .reloadIgnoringLocalCacheData, "Warmup must contact the origin")
        }
    }

    private static func deepgramCatalogContainsOnlyCurrentBatchModels() {
        let models = DictateProviderCatalog.models(for: .deepgram)
        expect(
            models == [DictateProviderCatalog.nova3, DictateProviderCatalog.nova2],
            "Deepgram must expose only current general batch models"
        )
        expect(
            DictateProviderCatalog.defaultModelID(for: .deepgram) == "nova-3",
            "Nova-3 must be Deepgram's default"
        )
        expect(
            !models.contains(where: { $0.id.hasPrefix("flux-") }),
            "Streaming-only Flux models must not appear in Dictate"
        )
    }

    private static func deepgramResponsesDecodeTheFirstTranscript() {
        let response = Data(
            #"{"results":{"channels":[{"alternatives":[{"transcript":"Deepgram works"}]}]}}"#.utf8
        )
        do {
            let transcript = try DictateTranscriptionClient.deepgramTranscript(
                from: response
            )
            expect(transcript == "Deepgram works", "Deepgram transcript decoded incorrectly")
        } catch {
            preconditionFailure("Deepgram response should decode: \(error)")
        }
    }

    private static func assemblyAICatalogContainsOnlyDictation() {
        let models = DictateProviderCatalog.models(for: .assemblyAI)
        expect(
            models == [DictateProviderCatalog.assemblyDictation],
            "AssemblyAI must expose only the Dictation model"
        )
        expect(
            DictateProviderCatalog.defaultModelID(for: .assemblyAI) == "dictation",
            "Dictation must be AssemblyAI's default"
        )
        expect(
            DictateProviderCatalog.assemblyDictation.displayName
                == "Dictation (Universal-3.5 Pro)",
            "AssemblyAI model display name changed"
        )
    }

    private static func assemblyAIResponsesPreferTheRewrite() {
        let rewritten = Data(
            #"{"text":"um so can we uh move the meeting","llm_response":"Can we move the meeting?","llm_error":null}"#.utf8
        )
        do {
            let transcript = try DictateTranscriptionClient.assemblyAIFinalText(
                from: rewritten
            )
            expect(
                transcript == "Can we move the meeting?",
                "AssemblyAI must prefer llm_response over verbatim text"
            )
        } catch {
            preconditionFailure("AssemblyAI rewrite should decode: \(error)")
        }

        let rewriteTimedOut = Data(
            #"{"text":"verbatim fallback","llm_response":null,"llm_error":"timeout"}"#.utf8
        )
        do {
            let transcript = try DictateTranscriptionClient.assemblyAIFinalText(
                from: rewriteTimedOut
            )
            expect(
                transcript == "verbatim fallback",
                "AssemblyAI must fall back to text when the rewrite fails"
            )
        } catch {
            preconditionFailure("AssemblyAI fallback should decode: \(error)")
        }

        let blankRewrite = Data(
            #"{"text":"verbatim fallback","llm_response":"  ","llm_error":null}"#.utf8
        )
        do {
            let transcript = try DictateTranscriptionClient.assemblyAIFinalText(
                from: blankRewrite
            )
            expect(
                transcript == "verbatim fallback",
                "AssemblyAI must fall back to text when the rewrite is blank"
            )
        } catch {
            preconditionFailure("AssemblyAI blank rewrite should decode: \(error)")
        }
    }

    private static func assemblyAILiveFramingIsConfigFirst() {
        let boundary = "Super-Dictate-Live-Test"
        let config = DictateAssemblyAILiveUpload.configJSONData()
        expect(
            String(data: config, encoding: .utf8)
                == #"{"sample_rate":16000,"channels":1}"#,
            "Live upload config must declare 16 kHz mono PCM"
        )
        let prefix = DictateAssemblyAILiveUpload.multipartPrefix(
            configJSON: config,
            boundary: boundary
        )
        let expectedPrefix = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"config\"\r\n",
            "Content-Type: application/json\r\n",
            "\r\n",
            #"{"sample_rate":16000,"channels":1}"# + "\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"audio\"; filename=\"audio.pcm\"\r\n",
            "Content-Type: audio/pcm\r\n",
            "\r\n",
        ].joined()
        expect(
            prefix == Data(expectedPrefix.utf8),
            "Live upload must send config first, then PCM audio bytes"
        )
        expect(
            DictateAssemblyAILiveUpload.multipartSuffix(boundary: boundary)
                == Data("\r\n--\(boundary)--\r\n".utf8),
            "Live upload must close the audio part with the boundary"
        )
        expect(
            DictateAssemblyAILiveUpload.maximumStreamedSamples == 1_920_000,
            "Live upload must cap streamed audio at 120 seconds of 16 kHz"
        )
    }

    private static func assemblyAILivePCMConversionIsClampedLE() {
        let samples: [Float] = [0, 1, -1, 0.5, 2, -3, .nan]
        var data = Data()
        samples.withUnsafeBufferPointer {
            DictateAssemblyAILiveUpload.appendInt16LE($0, to: &data)
        }
        let expected: [UInt8] = [
            0x00, 0x00, // silence
            0xFF, 0x7F, // full scale
            0x01, 0x80, // full scale negative (-32767)
            0x00, 0x40, // half scale
            0xFF, 0x7F, // clamped
            0x01, 0x80, // clamped
            0x00, 0x00, // NaN becomes silence
        ]
        expect(
            [UInt8](data) == expected,
            "Live upload PCM conversion must clamp and encode little-endian"
        )
    }

    private static func assemblyAILiveUploadValidatesBeforeNetworking() {        expect(
            DictateAssemblyAILiveUpload.start(apiKey: "") == nil,
            "Live upload must refuse an empty API key before networking"
        )
        let supported = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        )!
        expect(
            DictateAssemblyAILiveUpload.isSupportedSourceFormat(supported),
            "Live upload must accept standard Float32 capture formats"
        )
        let unsupportedRate = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 192_000,
            channels: 1,
            interleaved: false
        )!
        expect(
            !DictateAssemblyAILiveUpload.isSupportedSourceFormat(unsupportedRate),
            "Live upload must refuse unsupported capture rates"
        )
    }

    private static func assemblyAISyncCatalogContainsOnlyLocalRewrite() {
        let models = DictateProviderCatalog.models(for: .assemblyAISync)
        expect(
            models == [DictateProviderCatalog.assemblySyncLocal],
            "AssemblyAI Sync must expose only the local-rewrite model"
        )
        expect(
            DictateProviderCatalog.defaultModelID(for: .assemblyAISync)
                == "sync-s1mini",
            "Sync + S1-mini must be the Sync default"
        )
        expect(
            DictateProvider.assemblyAISync.keychainAccount == .assemblyAI,
            "Sync must share the AssemblyAI keychain account"
        )
        expect(
            DictateProvider.assemblyAISync.apiKeyLabel == "AssemblyAI API Key",
            "Sync must present the shared AssemblyAI key label"
        )
    }

    private static func assemblyAISyncRequestsSendAudioOnly() {
        let audio = Data("RIFFtestWAVE".utf8)
        let boundary = "Super-Dictate-Test-Boundary"
        let request = DictateTranscriptionClient.assemblyAISyncRequest(
            audioData: audio,
            format: "wav",
            mimeType: "audio/wav",
            apiKey: "test-assemblyai-key",
            boundary: boundary
        )
        expect(
            request.url?.absoluteString
                == "https://sync.assemblyai.com/transcribe",
            "AssemblyAI Sync endpoint changed"
        )
        expect(request.httpMethod == "POST", "Sync must use POST")
        expect(
            request.timeoutInterval == 60,
            "Sync transcription timeout changed"
        )
        expect(
            request.value(forHTTPHeaderField: "Authorization")
                == "test-assemblyai-key",
            "Sync must send the raw API key without a Bearer prefix"
        )
        expect(
            request.value(forHTTPHeaderField: "X-AAI-Model")
                == "universal-3-5-pro",
            "Sync must select the model via header"
        )
        let prefix = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"\r\n",
            "Content-Type: audio/wav\r\n",
            "\r\n",
        ].joined()
        var expectedBody = Data(prefix.utf8)
        expectedBody.append(audio)
        expectedBody.append(Data("\r\n--\(boundary)--\r\n".utf8))
        expect(
            request.httpBody == expectedBody,
            "Sync must send a single audio part with no config"
        )
        expect(
            request.value(forHTTPHeaderField: "Content-Length")
                == String(expectedBody.count),
            "Sync content length changed"
        )

        let warmup = DictateTranscriptionClient.warmupRequest(
            provider: .assemblyAISync
        )
        expect(
            warmup.url?.absoluteString == "https://sync.assemblyai.com/warm",
            "Sync warmup must target the Sync host, not the global one"
        )
        expect(warmup.httpMethod == "GET", "Warmup must not invoke inference")
        expect(
            warmup.value(forHTTPHeaderField: "X-AAI-Model")
                == "universal-3-5-pro",
            "Sync warmup must declare the model header"
        )
        expect(
            warmup.value(forHTTPHeaderField: "Authorization") == nil,
            "Warmup must not send a key"
        )
    }

    private static func assemblyAISyncResponsesDecodeVerbatim() {
        let response = Data(
            #"{"text":"um ship it tuesday sorry wednesday","words":[],"audio_duration_ms":3200,"request_time_ms":250}"#.utf8
        )
        do {
            let transcript = try DictateTranscriptionClient.assemblyAISyncTranscript(
                from: response
            )
            expect(
                transcript == "um ship it tuesday sorry wednesday",
                "Sync must return the verbatim text untouched"
            )
        } catch {
            preconditionFailure("Sync response should decode: \(error)")
        }
        do {
            _ = try DictateTranscriptionClient.assemblyAISyncTranscript(
                from: Data("{}".utf8)
            )
            preconditionFailure("Sync must reject responses without text")
        } catch {
            // Expected.
        }
    }

    private static func assemblyAISyncLiveTargetUsesSyncEndpoint() {
        expect(
            DictateAssemblyAISync.maximumLiveStreamDuration == 25,
            "Sync stream budget must stay under the 30s server deadline"
        )
        expect(
            DictateAssemblyAISync.streamsLive(audioDuration: 11.4),
            "An 11s recording must stream live"
        )
        expect(
            DictateAssemblyAISync.streamsLive(audioDuration: 25),
            "A recording at the budget streams live"
        )
        expect(
            !DictateAssemblyAISync.streamsLive(audioDuration: 29.9),
            "A 30s recording must go single-POST, not a doomed stream"
        )
        expect(
            !DictateAssemblyAISync.streamsLive(audioDuration: .infinity),
            "Non-finite durations must not stream"
        )        // Live PCM streaming reuses the config-first framing: verified
        // against Sync directly (accepted, transcribed incrementally).
        expect(
            DictateLiveUploadTarget.assemblyAISync.provider == .assemblyAISync,
            "Sync live target must attribute errors to the Sync provider"
        )
        expect(
            DictateLiveUploadTarget.assemblyAISync.endpoint.absoluteString
                == "https://sync.assemblyai.com/transcribe",
            "Sync live target endpoint changed"
        )
        expect(
            DictateLiveUploadTarget.assemblyAISync.extraHeaders["X-AAI-Model"]
                == "universal-3-5-pro",
            "Sync live target must carry the model header"
        )
        expect(
            DictateLiveUploadTarget.assemblyAISync.requestTimeout == 60,
            "Sync live target timeout changed"
        )
    }

    private static func s1MiniPromptMatchesTheModelCard() {
        expect(
            DictateS1MiniPrompt.systemPrompt
                == "You are a text normalizer for speech-to-text transcripts. The input begins " +
                "with a control line specifying the styling, structure, and context settings; " +
                "clean the transcript to match those settings and output only the cleaned text.",
            "S1-mini system prompt must match the model card exactly"
        )
        expect(
            DictateS1MiniPrompt.controlLine()
                == "[Styling: semi-formal] [Structure: prose] [Context: general]",
            "S1-mini control line defaults changed"
        )
        expect(
            DictateS1MiniPrompt.userContent(transcript: "um hi")
                == "[Styling: semi-formal] [Structure: prose] [Context: general]\num hi",
            "S1-mini user content must be control line, newline, transcript"
        )
    }

    private static func s1MiniTokenCapTracksInputLength() {
        expect(
            DictateS1MiniPrompt.maximumTokens(forInputTokens: 100) == 162,
            "Token cap must be 1.3x input + 32"
        )
        expect(
            DictateS1MiniPrompt.maximumTokens(forInputTokens: 0) == 32,
            "Token cap must keep a floor for empty input"
        )
        expect(
            DictateS1MiniPrompt.maximumTokens(forInputTokens: -5) == 32,
            "Token cap must clamp negative input"
        )
    }

    private static func parakeetCatalogContainsOnlyLocalModel() {
        let models = DictateProviderCatalog.models(for: .localParakeet)
        expect(
            models == [DictateProviderCatalog.parakeetLocal],
            "Parakeet must expose only its on-device model"
        )
        expect(
            DictateProviderCatalog.defaultModelID(for: .localParakeet)
                == "parakeet-tdt-0.6b-v3",
            "Parakeet model id changed"
        )
    }

    private static func parakeetNeedsNoAPIKey() {
        expect(
            !DictateProvider.localParakeet.requiresAPIKey,
            "On-device transcription must not require an API key"
        )
        for provider in DictateProvider.allCases where provider != .localParakeet {
            expect(
                provider.requiresAPIKey,
                "\(provider.displayName) must still require an API key"
            )
        }
    }

    private static func parakeetWarmupIsLocalhostAndCredentialFree() {
        let request = DictateTranscriptionClient.warmupRequest(
            provider: .localParakeet
        )
        expect(
            request.url?.absoluteString == "http://127.0.0.1:17871/health",
            "Parakeet warmup must target the local sidecar"
        )
        expect(request.httpMethod == "GET", "Warmup must not invoke inference")
        expect(request.httpBody == nil, "Warmup must not send audio")
        expect(
            request.value(forHTTPHeaderField: "Authorization") == nil,
            "Warmup must not send a key"
        )
        expect(
            request.url?.host == "127.0.0.1",
            "Parakeet warmup must stay on loopback"
        )
    }

    private static func offlineFallbackTriggersOnlyWhenUnreachable() {
        for provider in DictateProvider.allCases {
            let unreachable = DictateTranscriptionError.networkUnavailable(provider)
            let failure = DictateTranscriptionError.networkFailure(provider)
            expect(
                unreachable.isOfflineFallbackTrigger,
                "networkUnavailable must trigger the offline fallback"
            )
            expect(
                failure.isOfflineFallbackTrigger,
                "networkFailure must trigger the offline fallback"
            )
            expect(
                !DictateTranscriptionError.timedOut(provider).isOfflineFallbackTrigger,
                "Timeouts must stay cloud errors, not fallback triggers"
            )
            expect(
                !DictateTranscriptionError.unauthorized(provider).isOfflineFallbackTrigger,
                "Auth failures must stay cloud errors, not fallback triggers"
            )
            expect(
                !DictateTranscriptionError
                    .serviceUnavailable(provider, statusCode: 503)
                    .isOfflineFallbackTrigger,
                "Server errors must stay cloud errors, not fallback triggers"
            )
        }
    }

    private static func onlineSwitchKeepsLastOnlineChoice() {
        // Forcing local remembers the online choice for the way back.
        var off = DictateOnlineMode.toggled(
            current: .assemblyAI, lastOnline: .assemblyAI, on: false
        )
        expect(
            off.provider == .localParakeet && off.lastOnline == .assemblyAI,
            "switching off must force Parakeet and remember AssemblyAI"
        )
        // Idempotent while already local.
        off = DictateOnlineMode.toggled(
            current: .localParakeet, lastOnline: .deepgram, on: false
        )
        expect(
            off.provider == .localParakeet && off.lastOnline == .deepgram,
            "switching off while local must preserve the memory"
        )
        // Switching on restores the remembered choice.
        let on = DictateOnlineMode.toggled(
            current: .localParakeet, lastOnline: .deepgram, on: true
        )
        expect(
            on.provider == .deepgram && on.lastOnline == .deepgram,
            "switching on must restore the remembered provider"
        )
        // A stale local memory sanitizes to the default.
        let sanitized = DictateOnlineMode.toggled(
            current: .localParakeet, lastOnline: .localParakeet, on: true
        )
        expect(
            sanitized.provider == .assemblyAI,
            "a local memory must sanitize to the Dictation default"
        )
        // Redundant on while online refreshes the memory.
        let refreshed = DictateOnlineMode.toggled(
            current: .openRouter, lastOnline: .deepgram, on: true
        )
        expect(
            refreshed.provider == .openRouter && refreshed.lastOnline == .openRouter,
            "switching on while online must keep and remember the current choice"
        )
    }

    private static func localModelsAreExcludedFromThePicker() {
        expect(
            !DictateProvider.onlineProviders.contains(.localParakeet),
            "Parakeet must not appear in the provider picker"
        )
        expect(
            DictateProvider.onlineProviders.count == DictateProvider.allCases.count - 1,
            "only the local provider is excluded from the picker"
        )
        expect(
            DictateProvider.localParakeet.isLocal,
            "Parakeet must report itself local"
        )
        for provider in DictateProvider.onlineProviders {
            expect(!provider.isLocal, "\(provider.displayName) must report itself online")
        }
    }

    private static func openRouterDefaultMigratesToMAI2() {
        expect(
            DictateProviderCatalog.maiTranscribe.id == "microsoft/mai-transcribe-2",
            "MAI Transcribe 2 must be the OpenRouter default"
        )
        expect(
            DictateOpenRouterModelMigration.storedModelID(
                "microsoft/mai-transcribe-1.5"
            ) == "microsoft/mai-transcribe-2",
            "The previous MAI default must migrate to MAI Transcribe 2"
        )
        expect(
            DictateOpenRouterModelMigration.storedModelID("vendor/custom")
                == "vendor/custom",
            "Custom OpenRouter model selections must be preserved"
        )
    }

    private static func HTTPFailuresUseStableLocalMappings() {
        assertHTTPError(
            statusCode: 401,
            code: "unauthorized",
            message: "OpenRouter rejected the API key. Check it in Super Settings → Dictate."
        )
        assertHTTPError(
            statusCode: 403,
            code: "forbidden",
            message: "OpenRouter denied access. Check your API key and model access."
        )
        assertHTTPError(
            statusCode: 413,
            code: "recordingTooLarge",
            message: "The recording is too large for OpenRouter."
        )
        assertHTTPError(
            statusCode: 429,
            code: "rateLimited",
            message: "OpenRouter's rate limit was reached. Try again shortly."
        )
        assertHTTPError(
            statusCode: 503,
            code: "serviceUnavailable:503",
            message: "OpenRouter is temporarily unavailable (HTTP 503). Try again."
        )
        assertHTTPError(
            statusCode: 422,
            code: "httpFailure:422",
            message: "OpenRouter could not transcribe the recording (HTTP 422)."
        )
    }

    private static func realTimeFactorCalculations() {
        let factor = DictateTranscriptionTiming.realTimeFactor(
            elapsedDuration: 0.5,
            audioDuration: 2
        )
        expect(factor == 0.25, "RTF must divide elapsed time by audio duration")
        expect(
            DictateTranscriptionTiming.realTimeFactor(
                elapsedDuration: 1,
                audioDuration: 0
            ) == nil,
            "RTF must reject zero-length audio"
        )
        expect(
            DictateTranscriptionTiming.realTimeFactor(
                elapsedDuration: -1,
                audioDuration: 2
            ) == nil,
            "RTF must reject negative elapsed time"
        )
    }

    private static func successfulDiscoveryReconcilesModels() {
        let selected = "vendor/current-transcriber"
        let preserved = DictateOpenRouterModelReconciler
            .reconcileSuccessfulDiscovery(
                [
                    DictateModel(id: "vendor/other", displayName: "Other"),
                    DictateModel(id: selected, displayName: "Current"),
                ],
                selectedModelID: selected
            )
        expect(
            preserved.selectedModelID == selected,
            "a still-discoverable selection must be preserved"
        )
        expect(
            preserved.models.first == DictateProviderCatalog.maiTranscribe,
            "the official default must be injected first"
        )

        let temporarilyMissing = "vendor/temporarily-missing-transcriber"
        let preservedMissing = DictateOpenRouterModelReconciler
            .reconcileSuccessfulDiscovery(
                [DictateModel(id: "vendor/new", displayName: "New")],
                selectedModelID: temporarilyMissing
            )
        expect(
            preservedMissing.selectedModelID == temporarilyMissing,
            "a custom selection absent from discovery must be preserved"
        )
        expect(
            preservedMissing.models.contains(where: { $0.id == temporarilyMissing }),
            "successful discovery must retain the custom selection as a fallback"
        )
        expect(
            preservedMissing.models.first == DictateProviderCatalog.maiTranscribe,
            "the injected default must remain first"
        )

        let empty = DictateOpenRouterModelReconciler
            .reconcileSuccessfulDiscovery([], selectedModelID: temporarilyMissing)
        expect(
            empty.models.contains(where: { $0.id == temporarilyMissing })
                && empty.models.first == DictateProviderCatalog.maiTranscribe,
            "an empty successful response must retain the custom model and default"
        )
        expect(
            empty.selectedModelID == temporarilyMissing,
            "an empty successful response must preserve the custom selection"
        )
    }

    private static func discoveryFallbackPreservesTheStoredSelection() {
        let stored = "vendor/temporarily-unavailable-model"
        let fallback = DictateOpenRouterModelReconciler.fallbackModels(
            preserving: stored
        )
        expect(
            fallback.first == DictateProviderCatalog.maiTranscribe,
            "the fallback default must remain first"
        )
        expect(
            fallback.contains(where: { $0.id == stored }),
            "fallback after discovery failure must preserve the stored selection"
        )
    }

    private static func assertHTTPError(
        statusCode: Int,
        code expectedCode: String,
        message expectedMessage: String
    ) {
        let error = DictateTranscriptionClient.httpError(
            statusCode: statusCode,
            provider: .openRouter
        )
        expect(errorCode(error) == expectedCode, "HTTP status mapped incorrectly")
        expect(
            error.localizedDescription == expectedMessage,
            "HTTP error message must be stable and locally defined"
        )
    }

    private static func errorCode(_ error: DictateTranscriptionError) -> String {
        switch error {
        case .unauthorized:
            return "unauthorized"
        case .forbidden:
            return "forbidden"
        case .recordingTooLarge:
            return "recordingTooLarge"
        case .rateLimited:
            return "rateLimited"
        case let .serviceUnavailable(_, statusCode):
            return "serviceUnavailable:\(statusCode)"
        case let .httpFailure(_, statusCode):
            return "httpFailure:\(statusCode)"
        default:
            return "unexpected"
        }
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        precondition(condition(), message, file: file, line: line)
    }
}
