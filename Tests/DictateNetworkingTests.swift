import Foundation

@main
private enum DictateNetworkingTests {
    static func main() {
        sessionFactoryUsesIsolatedEphemeralConfiguration()
        transcriptionRequestsPreserveProviderSchemas()
        warmupRequestsAreCredentialFreeAndSameOrigin()
        deepgramCatalogContainsOnlyCurrentBatchModels()
        deepgramResponsesDecodeTheFirstTranscript()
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
    }

    private static func warmupRequestsAreCredentialFreeAndSameOrigin() {
        let endpoints: [(DictateProvider, String)] = [
            (.smallestAI, "https://api.smallest.ai/health"),
            (.deepgram, "https://api.deepgram.com/v1/models/bf05427e-a1f1-4ced-a976-38b2f3533d8d"),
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
