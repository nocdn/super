import Combine
import CoreGraphics
import Foundation
import os

@main
private enum LLMOCRTests {
    static func main() async {
        await recognitionRequestAndParsing()
        await reasoningSummaryFallback()
        await recognitionTransportCancels()
        await diagnosticsRotateAndClear()
        print("LLM OCR request and diagnostics tests passed")
        reasoningEffortsAreModelAware()
        await preferencesRefresh()
        print("LLM OCR tests passed")
    }

    private static func reasoningEffortsAreModelAware() {
        expect(LLMOCRConfiguration.defaultReasoningEffort, equals: .low)
        expect(LLMOCRModelCatalog.defaultReasoningEffort(for: "gpt-5.6-luna"), equals: .low)
        expect(
            LLMOCRModelCatalog.reasoningEfforts(for: "gpt-5.6-luna"),
            equals: [.max, .xhigh, .high, .medium, .low, .none]
        )
        expect(LLMOCRModelCatalog.reasoningEfforts(for: "gpt-4o"), equals: [.none])
        expect(LLMOCRModelCatalog.reasoningEfforts(for: "gpt-4.1"), equals: [.none])
        expect(
            LLMOCRModelCatalog.reasoningEfforts(for: "o3"),
            equals: [.high, .medium, .low]
        )
    }

    private static func recognitionRequestAndParsing() async {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let logs = TestLogs()
        let image = testImage()
        let configuration = LLMOCRConfiguration(
            apiKey: "dummy-request-key-without-sk-prefix",
            modelID: "gpt-5.6-luna",
            reasoningEffort: .medium
        )

        Mock.reset()
        let expectedText = """
            Heading

            paragraph one

                indented_code()
            """
        let summary = "Echoed \(configuration.apiKey)\n"
            + String(repeating: "Provider-exposed summary only.\n", count: 1_024)
        Mock.finish(status: 200, json: [
            "id": "resp-ocr-test",
            "model": "returned-model-version",
            "status": "completed",
            "usage": [
                "input_tokens": 80,
                "input_tokens_details": ["cached_tokens": 20],
                "output_tokens": 60,
                "output_tokens_details": ["reasoning_tokens": 40],
                "total_tokens": 140,
                "unknown": "NOT_ALLOWLISTED",
            ],
            "metadata": ["unknown": "NOT_ALLOWLISTED"],
            "output": [
                [
                    "type": "reasoning",
                    "summary": [["type": "summary_text", "text": summary]],
                    "encrypted_content": "ENCRYPTED_REASONING_MUST_NOT_BE_SAVED",
                ],
                assistant(expectedText),
            ],
        ])
        let text = try! await OpenAITextRecognitionService.recognizeText(
            in: image,
            configuration: configuration,
            session: session,
            diagnostics: logs.diagnostics
        )
        expect(text, equals: "Heading\n\nparagraph one\n\n    indented_code()")
        expect(Mock.requests.count, equals: 1)
        let request = Mock.requests[0]
        expect(request.url?.absoluteString, equals: "https://api.openai.com/v1/responses")
        expect(request.httpMethod, equals: "POST")
        expect(request.timeoutInterval, equals: 300)
        let body = requestJSON(request)
        expect(body["model"] as? String, equals: "gpt-5.6-luna")
        expect(body["store"] as? Bool, equals: false)
        expect(body["stream"] as? Bool, equals: false)
        expect(
            (body["reasoning"] as? [String: Any])?["effort"] as? String,
            equals: "medium"
        )
        expect((body["reasoning"] as? [String: Any])?["summary"] as? String, equals: "auto")
        expect(body["include"] == nil, equals: true)
        let content = ((body["input"] as? [[String: Any]])?.first?["content"]
            as? [[String: Any]]) ?? []
        expect(
            content.first(where: { $0["type"] as? String == "input_text" })?["text"] as? String,
            equals: expectedPrompt
        )
        guard let imageURL = content.first(where: {
            $0["type"] as? String == "input_image"
        })?["image_url"] as? String else {
            fail("missing image input")
        }
        expect(imageURL.hasPrefix("data:image/png;base64,"), equals: true)
        let png = Data(
            base64Encoded: String(imageURL.dropFirst("data:image/png;base64,".count))
        )
        expect(png?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true, equals: true)

        expect(logs.records().count, equals: 1)
        let entry = logs.records()[0]
        expect(entry["outcome"] as? String, equals: "success")
        expect(entry["outcome_scope"] as? String, equals: "model_request")
        expect(entry["request_prompt"] as? String, equals: expectedPrompt)
        expect(entry["requested_model"] as? String, equals: configuration.modelID)
        expect(entry["effective_effort"] as? String, equals: "medium")
        expect(entry["summary_requested"] as? Bool, equals: true)
        expect(entry["attempt"] as? Int, equals: 1)
        expect(UUID(uuidString: entry["correlation_id"] as? String ?? "") != nil, equals: true)
        let timestamps = ISO8601DateFormatter()
        timestamps.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        expect(timestamps.date(from: entry["started_at"] as? String ?? "") != nil, equals: true)
        expect(timestamps.date(from: entry["ended_at"] as? String ?? "") != nil, equals: true)
        let durations = entry["durations_ms"] as? [String: Double] ?? [:]
        expect((durations["network"] ?? 0) > 0, equals: true)
        expect((durations["encoding"] ?? 0) > 0, equals: true)
        expect((durations["total"] ?? 0) >= durations["network"]! + durations["encoding"]!, equals: true)
        expect((durations["operation"] ?? 0) >= (durations["total"] ?? 0), equals: true)
        let imageMetadata = entry["image"] as? [String: Int] ?? [:]
        expect(imageMetadata["width"], equals: 2)
        expect(imageMetadata["height"], equals: 2)
        expect(imageMetadata["png_bytes"], equals: png?.count)
        expect(entry["http_status"] as? Int, equals: 200)
        expect(entry["x_request_id"] as? String, equals: "req-ocr-test")
        let response = entry["response"] as? [String: Any] ?? [:]
        expect(response["id"] as? String, equals: "resp-ocr-test")
        expect(response["model"] as? String, equals: "returned-model-version")
        expect(response["status"] as? String, equals: "completed")
        let usage = response["usage"] as? [String: Any] ?? [:]
        expect(usage["total_tokens"] as? Int, equals: 140)
        expect((usage["output_tokens_details"] as? [String: Int])?["reasoning_tokens"], equals: 40)
        let output = response["output"] as? [[String: Any]] ?? []
        expect(
            (output[0]["summary"] as? [[String: String]])?.first?["text"]
                == summary.replacingOccurrences(of: configuration.apiKey, with: "[REDACTED]"),
            equals: true
        )
        expect(loggedText(entry), equals: expectedText)
        expect(logs.contents().contains("ENCRYPTED_REASONING_MUST_NOT_BE_SAVED"), equals: false)
        expect(logs.contents().contains("NOT_ALLOWLISTED"), equals: false)
        expect(logs.contents().contains("image_url"), equals: false)
        expect(logs.contents().contains("Authorization"), equals: false)

        Mock.reset()
        let longText = "Second block\n" + String(repeating: "    indented_code()\n", count: 2_048)
        Mock.finish(status: 200, json: [
            "status": "completed",
            "output": [
                assistant("First block"),
                assistant(longText),
            ],
        ])
        let joined = try! await OpenAITextRecognitionService.recognizeText(
            in: image,
            configuration: configuration,
            session: session,
            diagnostics: logs.diagnostics
        )
        expect(joined == "First block\n\n" + longText, equals: true)
        expect(loggedText(logs.records().last!) == joined, equals: true)

        Mock.reset()
        Mock.finish(status: 200, json: completed("   \n\t  "))
        expect(
            try! await OpenAITextRecognitionService.recognizeText(
                in: image,
                configuration: configuration,
                session: session,
                diagnostics: logs.diagnostics
            ),
            equals: ""
        )
        expect(logs.records().last?["outcome"] as? String, equals: "empty")
        Mock.reset()
        Mock.finish(status: 200, json: ["status": "completed", "output": []])
        expect(
            try! await OpenAITextRecognitionService.recognizeText(
                in: image,
                configuration: configuration,
                session: session,
                diagnostics: logs.diagnostics
            ),
            equals: ""
        )

        await expectFailure(in: image, configuration: configuration, session: session, diagnostics: logs.diagnostics, json: [
            "error": ["message": "Bad key \(configuration.apiKey); sk-other-dummy; data:image/png;base64,aGVsbG8="],
        ], status: 401) { error in
            error.matchesHTTP(401, "OpenAI rejected the API key.")
        }
        let errorResponse = logs.records().last?["response"] as? [String: Any] ?? [:]
        let errorDetails = errorResponse["error"] as? [String: String] ?? [:]
        expect(errorDetails["message"] == "Bad key [REDACTED]; [REDACTED]; [REDACTED DATA URL]", equals: true)
        expect(logs.contents().contains(configuration.apiKey), equals: false)
        expect(logs.contents().contains("sk-other-dummy"), equals: false)
        expect(logs.contents().contains("aGVsbG8="), equals: false)
        await expectFailure(in: image, configuration: configuration, session: session, diagnostics: logs.diagnostics, json: [
            "error": ["message": "model not found"],
        ], status: 404) { error in
            error.matchesHTTP(404, "OpenAI could not find that model.")
        }
        await expectFailure(
            in: image,
            configuration: configuration,
            session: session,
            diagnostics: logs.diagnostics,
            json: [
                "status": "incomplete",
                "incomplete_details": ["reason": "max_output_tokens"],
                "output": [assistant("should not copy")],
            ]
        ) { if case .incompleteResponse = $0 { return true }; return false }
        let incomplete = logs.records().last!
        expect(incomplete["outcome"] as? String, equals: "error")
        expect(incomplete["error_code"] as? String, equals: "incomplete_response")
        expect(loggedText(incomplete), equals: "should not copy")
        expect(
            ((incomplete["response"] as? [String: Any])?["incomplete_details"] as? [String: String])?["reason"],
            equals: "max_output_tokens"
        )
        await expectFailure(
            in: image, configuration: configuration, session: session, diagnostics: logs.diagnostics,
            json: [
                "status": "failed",
                "error": ["code": "server_error", "message": "Failed after reasoning"],
                "output": [],
            ]
        ) { if case .failedResponse = $0 { return true }; return false }
        expect(logs.records().last?["error_code"] as? String, equals: "failed_response")
        await expectFailure(
            in: image,
            configuration: configuration,
            session: session,
            diagnostics: logs.diagnostics,
            json: [
                "status": "completed",
                "output": [assistant(refusal: "I cannot help with that")],
            ]
        ) { if case .refusal = $0 { return true }; return false }
        let refusal = logs.records().last!
        expect(refusal["error_code"] as? String, equals: "refusal")
        let refusedOutput = (refusal["response"] as? [String: Any])?["output"] as? [[String: Any]] ?? []
        expect((refusedOutput[0]["content"] as? [[String: String]])?[0]["refusal"], equals: "I cannot help with that")
        await expectFailure(
            in: image,
            configuration: configuration,
            session: session,
            diagnostics: logs.diagnostics,
            json: ["output": [assistant("partial without status")]]
        ) { if case .malformedResponse = $0 { return true }; return false }
        await expectFailure(
            in: image,
            configuration: configuration,
            session: session,
            diagnostics: logs.diagnostics,
            json: [
                "status": "completed",
                "output": [[
                    "type": "message",
                    "role": "assistant",
                    "content": [["type": "output_text", "text": 123]],
                ]],
            ]
        ) { if case .malformedResponse = $0 { return true }; return false }
        await expectFailure(
            in: image,
            configuration: configuration,
            session: session,
            diagnostics: logs.diagnostics,
            json: [:],
            rawData: Data("not JSON: \(configuration.apiKey) data:image/png;base64,aGVsbG8=".utf8)
        ) { if case .malformedResponse = $0 { return true }; return false }
        let malformed = logs.records().last!
        expect(malformed["response_format"] as? String, equals: "invalid_json_object")
        expect(malformed["response"] == nil, equals: true)
        expect((malformed["response_bytes"] as? Int ?? 0) > 0, equals: true)
        expect(logs.contents().contains(configuration.apiKey), equals: false)
        expect(logs.contents().contains("aGVsbG8="), equals: false)

        let countBeforeOverflow = logs.records().count
        let oversizedLength = 16 * 1_024 * 1_024 + 1
        await expectFailure(
            in: image, configuration: configuration, session: session, diagnostics: logs.diagnostics,
            json: [:], rawData: Data("must not parse".utf8),
            responseHeaders: ["Content-Length": String(oversizedLength)]
        ) { if case .responseTooLarge = $0 { return true }; return false }
        expect(logs.records().count, equals: countBeforeOverflow + 1)
        let overflow = logs.records().last!
        expect(overflow["error_code"] as? String, equals: "response_too_large")
        expect(overflow["http_status"] as? Int, equals: 200)
        expect(overflow["x_request_id"] as? String, equals: "req-ocr-test")
        expect(overflow["response_content_length"] as? Int, equals: oversizedLength)
        expect(overflow["response_bytes"] as? Int, equals: 0)
        expect(overflow["response_byte_limit"] as? Int, equals: oversizedLength - 1)
        expect(overflow["response_omitted"] as? String, equals: "response_exceeds_byte_limit")
        expect(overflow["response"] == nil, equals: true)
    }

    private static func reasoningSummaryFallback() async {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let logs = TestLogs()
        let image = testImage()
        let configuration = LLMOCRConfiguration(
            apiKey: "sk-test-dummy",
            modelID: "gpt-5.6-luna",
            reasoningEffort: .medium
        )
        Mock.reset()
        Mock.finish(status: 400, json: [
            "error": ["param": "reasoning.summary", "code": "unsupported_parameter"],
        ])
        Mock.finish(status: 200, json: completed("Fallback output"))
        expect(
            try! await OpenAITextRecognitionService.recognizeText(
                in: image, configuration: configuration, session: session, diagnostics: logs.diagnostics
            ),
            equals: "Fallback output"
        )
        expect(Mock.requests.count, equals: 2)
        var firstBody = requestJSON(Mock.requests[0])
        let secondBody = requestJSON(Mock.requests[1])
        var reasoning = firstBody["reasoning"] as? [String: String] ?? [:]
        expect(reasoning.removeValue(forKey: "summary"), equals: "auto")
        firstBody["reasoning"] = reasoning
        expect(NSDictionary(dictionary: firstBody).isEqual(to: secondBody), equals: true)
        let entries = logs.records()
        expect(entries.count, equals: 2)
        expect(entries[0]["correlation_id"] as? String, equals: entries[1]["correlation_id"] as? String)
        expect(entries[0]["attempt"] as? Int, equals: 1)
        expect(entries[1]["attempt"] as? Int, equals: 2)
        expect(entries[0]["summary_requested"] as? Bool, equals: true)
        expect(entries[1]["summary_requested"] as? Bool, equals: false)
        expect(entries[0]["outcome"] as? String, equals: "error")
        expect(entries[1]["outcome"] as? String, equals: "success")
        for entry in entries {
            expect(entry["fallback_reason"] as? String, equals: "reasoning_summary_unsupported")
        }

        // Summary-specific organization verification is eligible, but even another
        // identical 400 cannot cause a third request.
        Mock.reset()
        for _ in 0..<2 {
            Mock.finish(status: 400, json: [
                "error": ["message": "Your organization must be verified to generate reasoning summaries."],
            ])
        }
        Mock.finish(status: 200, json: completed("A third request must never happen"))
        do {
            _ = try await OpenAITextRecognitionService.recognizeText(
                in: image, configuration: configuration, session: session, diagnostics: logs.diagnostics
            )
            fail("expected rejected fallback to fail")
        } catch let error as OpenAITextRecognitionError {
            expect(error.matchesHTTP(400, "OpenAI rejected the request."), equals: true)
        } catch { fail("unexpected fallback error type") }
        expect(Mock.requests.count, equals: 2)
        let rejected = Array(logs.records().suffix(2))
        expect(rejected[0]["fallback_reason"] as? String, equals: "reasoning_summary_requires_verification")
        expect(rejected[1]["summary_requested"] as? Bool, equals: false)
        expect(rejected[1]["outcome"] as? String, equals: "error")

        // Not every mention of reasoning, summary, or organization verification is
        // a summary-parameter failure. Other 400s must remain a single request.
        await expectFailure(
            in: image, configuration: configuration, session: session, diagnostics: logs.diagnostics,
            json: ["error": [
                "param": "reasoning.effort",
                "message": "Your organization must be verified to use this model. Request summary: invalid effort.",
            ]],
            status: 400
        ) { $0.matchesHTTP(400, "OpenAI rejected the request.") }
        expect(logs.records().last?["fallback_reason"] == nil, equals: true)

        for model in ["gpt-5.6-luna", "gpt-4o"] {
            Mock.reset()
            Mock.finish(status: 200, json: completed("No reasoning"))
            _ = try! await OpenAITextRecognitionService.recognizeText(
                in: image,
                configuration: LLMOCRConfiguration(apiKey: "sk-test-dummy", modelID: model, reasoningEffort: .none),
                session: session,
                diagnostics: logs.diagnostics
            )
            let body = requestJSON(Mock.requests[0])
            let reasoning = body["reasoning"] as? [String: String]
            expect(reasoning?["summary"] == nil, equals: true)
            expect(reasoning?["effort"], equals: model == "gpt-4o" ? nil : "none")
            expect(logs.records().last?["effective_effort"] as? String, equals: "none")
            expect(logs.records().last?["summary_requested"] as? Bool, equals: false)
        }
    }

    private static func recognitionTransportCancels() async {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let logs = TestLogs()
        let configuration = LLMOCRConfiguration(
            apiKey: "sk-test-dummy", modelID: "gpt-5.6-luna", reasoningEffort: .medium
        )
        Mock.reset()
        let release = Gate()
        Mock.push { loader in
            await release.wait()
            if Task.isCancelled { return }
            loader.finish(status: 200, json: completed("SHOULD_NOT_SEE"))
        }
        let reader = Task {
            try await OpenAITextRecognitionService.recognizeText(
                in: testImage(),
                configuration: configuration,
                session: session,
                diagnostics: logs.diagnostics
            )
        }
        await until("recognition request started") { Mock.requests.count == 1 }
        reader.cancel()
        await until("URLProtocol.stopLoading") { Mock.stopCount > 0 }
        await release.open()
        do {
            let text = try await reader.value
            fail("cancelled recognition succeeded with \(text.debugDescription)")
        } catch is CancellationError {
            ()
        } catch let error as URLError where error.code == .cancelled {
            ()
        } catch {
            fail("unexpected cancellation error")
        }
        expect(Mock.requests.count, equals: 1)
        let entries = logs.records()
        expect(entries.count, equals: 1)
        expect(entries[0]["outcome"] as? String, equals: "cancelled")
        expect(entries[0]["outcome_scope"] as? String, equals: "model_request")
        expect(entries[0]["error_code"] as? String, equals: "cancelled")
        let durations = entries[0]["durations_ms"] as? [String: Double] ?? [:]
        expect((durations["network"] ?? 0) > 0, equals: true)
        expect(logs.contents().contains("SHOULD_NOT_SEE"), equals: false)

        Mock.reset()
        Mock.push { loader in
            loader.fail(URLError(.cannotConnectToHost, userInfo: [
                NSLocalizedDescriptionKey: "Unsafe echo \(configuration.apiKey)",
            ]))
        }
        do {
            _ = try await OpenAITextRecognitionService.recognizeText(
                in: testImage(), configuration: configuration, session: session, diagnostics: logs.diagnostics
            )
            fail("expected transport failure")
        } catch let error as OpenAITextRecognitionError {
            expect(error.localizedDescription == "Snap could not complete the OpenAI request.", equals: true)
        } catch { fail("unexpected transport error type") }
        expect(Mock.requests.count, equals: 1)
        expect(logs.records().last?["outcome"] as? String, equals: "error")
        expect(logs.records().last?["network_error_code"] as? Int, equals: URLError.cannotConnectToHost.rawValue)
        expect(logs.contents().contains("Unsafe echo"), equals: false)
        expect(logs.contents().contains(configuration.apiKey), equals: false)
    }

    private static func diagnosticsRotateAndClear() async {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let logs = TestLogs(maximumFileBytes: 4_096)
        let directory = try! await logs.diagnostics.prepareDirectory()
        let unrelated = directory.appendingPathComponent("ocr-requests.keep.jsonl")
        try! Data("keep".utf8).write(to: unrelated)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let configuration = LLMOCRConfiguration(
            apiKey: "sk-test-dummy", modelID: "gpt-5.6-luna", reasoningEffort: .low
        )
        let padding = String(repeating: "x", count: 1_100)
        for index in 1...7 {
            Mock.reset()
            Mock.finish(status: 200, json: completed("\(padding)\(index)"))
            _ = try! await OpenAITextRecognitionService.recognizeText(
                in: testImage(), configuration: configuration, session: session, diagnostics: logs.diagnostics
            )
        }
        let expectedFiles = Set(["ocr-requests.jsonl", "ocr-requests.keep.jsonl"]
            + (1...4).map { "ocr-requests.\($0).jsonl" })
        expect(Set(try! FileManager.default.contentsOfDirectory(atPath: directory.path)), equals: expectedFiles)
        expect(permissions(of: directory), equals: 0o700)
        for index in 0..<5 {
            let name = index == 0 ? "ocr-requests.jsonl" : "ocr-requests.\(index).jsonl"
            let url = directory.appendingPathComponent(name)
            expect(permissions(of: url), equals: 0o600)
            expect((try! Data(contentsOf: url)).count <= 4_096, equals: true)
            let entries = logs.records(fileName: name)
            expect(entries.count, equals: 1)
            expect(loggedText(entries[0]) == "\(padding)\(7 - index)", equals: true)
        }
        try! await logs.diagnostics.clear()
        expect(try! FileManager.default.contentsOfDirectory(atPath: directory.path), equals: [unrelated.lastPathComponent])
        expect(try! String(contentsOf: unrelated, encoding: .utf8), equals: "keep")

        // A response larger than an entire file is explicitly metadata-only, not
        // silently truncated; normal API-sized text was tested above with the real limit.
        Mock.reset()
        let oversized = String(repeating: "large output ", count: 500)
        Mock.finish(status: 200, json: completed(oversized))
        expect(
            try! await OpenAITextRecognitionService.recognizeText(
                in: testImage(), configuration: configuration, session: session, diagnostics: logs.diagnostics
            ) == oversized,
            equals: true
        )
        expect(logs.records()[0]["response_omitted"] as? String, equals: "record_exceeds_file_limit")
        expect(logs.records()[0]["response"] == nil, equals: true)

        let blocked = directory.appendingPathComponent("not-a-directory")
        try! Data("untouched".utf8).write(to: blocked)
        let redirected = TestLogs()
        try! FileManager.default.createSymbolicLink(at: redirected.directory, withDestinationURL: directory)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let contentsBeforeRedirect = logs.contents()
        for location in [blocked, redirected.directory] {
            let failingDiagnostics = LLMOCRDiagnostics(directoryURL: location)
            do {
                _ = try await failingDiagnostics.prepareDirectory()
                fail("expected unsafe log directory to be rejected")
            } catch {}
            do {
                try await failingDiagnostics.clear()
                fail("expected unsafe log directory to be rejected")
            } catch {}
            Mock.reset()
            Mock.finish(status: 200, json: completed("Logging failure does not fail OCR"))
            expect(
                try! await OpenAITextRecognitionService.recognizeText(
                    in: testImage(), configuration: configuration, session: session, diagnostics: failingDiagnostics
                ),
                equals: "Logging failure does not fail OCR"
            )
        }
        expect(try! String(contentsOf: blocked, encoding: .utf8), equals: "untouched")
        expect(logs.contents() == contentsBeforeRedirect, equals: true)
        expect(permissions(of: directory), equals: 0o755)
    }

    @MainActor
    private static func preferencesRefresh() async {
        let suiteName = "snap.ocr.llm.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let keyStore = MemoryKeyStore()
        let session = makeSession()
        defer {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let preferences = LLMOCRPreferences(
            defaults: defaults,
            keyStore: keyStore,
            session: session
        )
        expect(preferences.modelID, equals: "gpt-5.6-luna")
        expect(preferences.reasoningEffort, equals: .low)
        expect(preferences.apiKeyStatusText, equals: "Saved automatically in Keychain.")
        expect(preferences.canRefreshModels, equals: false)

        Mock.reset()
        preferences.setAPIKey("sk-test-dummy")
        expect(Mock.requests.isEmpty, equals: true)

        Mock.finish(status: 200, json: [
            "data": [
                ["id": "gpt-4o"],
                ["id": "gpt-4.1"],
                ["id": "o1-mini"],
                ["id": "o3-mini"],
                ["id": "whisper-1"],
                ["id": "dall-e-3"],
                ["id": "o3"],
            ],
        ])
        preferences.refreshModels()
        await until("model refresh finished") { !preferences.isLoadingModels }
        let ids = Set(preferences.models.map(\.id))
        expect(ids.contains("gpt-4o"), equals: true)
        expect(ids.contains("gpt-4.1"), equals: true)
        expect(ids.contains("o3"), equals: true)
        expect(ids.contains("gpt-5.6-luna"), equals: true)
        expect(ids.contains("o1-mini"), equals: false)
        expect(ids.contains("whisper-1"), equals: false)
        expect(preferences.modelID, equals: "gpt-5.6-luna")
        expect(Mock.requests.last?.url?.path, equals: "/v1/models")

        preferences.setModelID("gpt-4o")
        expect(preferences.reasoningEffort, equals: .none)
        expect(defaults.string(forKey: "snap.ocr.llm.model"), equals: "gpt-4o")

        Mock.reset()
        Mock.finish(status: 429, json: [
            "error": ["message": "Rate limit for sk-test-dummy"],
        ])
        preferences.refreshModels()
        await until("failed refresh finished") { !preferences.isLoadingModels }
        expect(Set(preferences.models.map(\.id)).contains("gpt-4o"), equals: true)
        expect(preferences.modelID, equals: "gpt-4o")
        expect(
            preferences.modelStatusText.contains("OpenAI's rate limit was reached."),
            equals: true
        )
        expect(preferences.modelStatusText.contains("sk-test-dummy"), equals: false)

        Mock.reset()
        let releaseStale = Gate()
        Mock.push { loader in
            await releaseStale.wait()
            loader.finish(status: 200, json: ["data": [["id": "gpt-4.1"]]])
        }
        preferences.setAPIKey("sk-second")
        preferences.refreshModels()
        preferences.setAPIKey("sk-third")
        await releaseStale.open()
        try? await Task.sleep(nanoseconds: 50_000_000)
        expect(preferences.models.contains(where: { $0.id == "gpt-4.1" }), equals: false)
        expect(preferences.modelID, equals: "gpt-4o")

        keyStore.failsToSave = true
        preferences.setAPIKey("sk-unsaved")
        expect(preferences.apiKey, equals: "sk-third")
        expect(keyStore.key, equals: "sk-third")
        preferences.setAPIKey("")
        expect(preferences.apiKey, equals: "sk-third")
        expect(keyStore.key, equals: "sk-third")
        expect(preferences.apiKeyStatusText == "Saved automatically in Keychain.", equals: false)
    }

    private static func expectFailure(
        in image: CGImage,
        configuration: LLMOCRConfiguration,
        session: URLSession,
        diagnostics: LLMOCRDiagnostics,
        json: [String: Any],
        status: Int = 200,
        rawData: Data? = nil,
        responseHeaders: [String: String] = [:],
        matches: (OpenAITextRecognitionError) -> Bool
    ) async {
        Mock.reset()
        Mock.finish(
            status: status, data: rawData ?? (try! JSONSerialization.data(withJSONObject: json)),
            headers: responseHeaders
        )
        do {
            _ = try await OpenAITextRecognitionService.recognizeText(
                in: image,
                configuration: configuration,
                session: session,
                diagnostics: diagnostics
            )
            fail("expected recognition to fail")
        } catch let error as OpenAITextRecognitionError {
            expect(matches(error), equals: true)
        } catch {
            fail("unexpected error type")
        }
        expect(Mock.requests.count, equals: 1)
    }
}

private struct TestLogs {
    let directory: URL
    let diagnostics: LLMOCRDiagnostics

    init(maximumFileBytes: Int = LLMOCRDiagnostics.maximumFileBytes) {
        guard let root = ProcessInfo.processInfo.environment["SNAP_LLM_OCR_TEST_DIRECTORY"] else {
            fail("Run tests through Snap/Scripts/test-llm-ocr.sh for isolated storage")
        }
        directory = URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        diagnostics = LLMOCRDiagnostics(directoryURL: directory, maximumFileBytes: maximumFileBytes)
    }

    func contents(fileName: String = "ocr-requests.jsonl") -> String {
        try! String(contentsOf: directory.appendingPathComponent(fileName), encoding: .utf8)
    }

    func records(fileName: String = "ocr-requests.jsonl") -> [[String: Any]] {
        contents(fileName: fileName).split(separator: "\n").map {
            (try! JSONSerialization.jsonObject(with: Data($0.utf8))) as! [String: Any]
        }
    }
}

private func loggedText(_ entry: [String: Any]) -> String {
    let output = (entry["response"] as? [String: Any])?["output"] as? [[String: Any]] ?? []
    return output.filter { $0["type"] as? String == "message" }.map {
        ($0["content"] as? [[String: String]] ?? []).compactMap { $0["text"] }.joined()
    }.joined(separator: "\n\n")
}

private func permissions(of url: URL) -> Int {
    let attributes = try! FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
}

extension OpenAITextRecognitionError {
    fileprivate func matchesHTTP(_ statusCode: Int, _ message: String) -> Bool {
        guard case .http(let code) = self else { return false }
        return code == statusCode && localizedDescription == message
    }
}

@MainActor
private final class MemoryKeyStore: LLMOCRKeyStoring {
    var key = ""
    var failsToSave = false
    func loadAPIKey() throws -> String { key }
    func saveAPIKey(_ value: String) throws {
        if failsToSave { throw CocoaError(.fileWriteNoPermission) }
        key = value
    }
}

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let waiters = self.waiters
        self.waiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

nonisolated private final class Mock: Sendable {
    struct Response: Sendable {
        var status: Int
        var body: Data
        var headers: [String: String] = [:]
        var script: (@Sendable (OCRTestURLProtocol) async -> Void)?
    }

    private struct State {
        var responses: [Response] = []
        var loaders: [OCRTestURLProtocol] = []
        var requests: [URLRequest] = []
        var stops = 0
    }

    static let shared = Mock()
    private let state = OSAllocatedUnfairLock(initialState: State())
    static var requests: [URLRequest] { shared.state.withLock { $0.requests } }
    static var stopCount: Int { shared.state.withLock { $0.stops } }

    static func reset() {
        shared.state.withLock { $0 = State() }
    }

    static func finish(status: Int, json: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        finish(status: status, data: body)
    }

    static func finish(status: Int, data: Data, headers: [String: String] = [:]) {
        shared.state.withLock {
            $0.responses.append(Response(status: status, body: data, headers: headers, script: nil))
        }
    }

    static func push(_ script: @escaping @Sendable (OCRTestURLProtocol) async -> Void) {
        shared.state.withLock {
            $0.responses.append(Response(status: 200, body: Data(), script: script))
        }
    }

    static func bind(_ loader: OCRTestURLProtocol) {
        shared.state.withLock { $0.loaders.append(loader) }
    }

    static func noteRequest(_ request: URLRequest) {
        shared.state.withLock { $0.requests.append(request) }
    }

    static func noteStop() {
        shared.state.withLock { $0.stops += 1 }
    }

    static func serve() async {
        let pair: (OCRTestURLProtocol, Response)? = shared.state.withLock { state in
            guard !state.loaders.isEmpty, !state.responses.isEmpty else { return nil }
            return (state.loaders.removeFirst(), state.responses.removeFirst())
        }
        guard let (loader, response) = pair else { return }
        if let script = response.script {
            await script(loader)
        } else {
            loader.finish(status: response.status, data: response.body, headers: response.headers)
        }
    }
}

nonisolated private final class OCRTestURLProtocol: URLProtocol, @unchecked Sendable {
    private var work: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Mock.noteRequest(request)
        Mock.bind(self)
        work = Task { await Mock.serve() }
    }

    override func stopLoading() {
        work?.cancel()
        Mock.noteStop()
    }

    func finish(status: Int, json: [String: Any]) {
        finish(
            status: status,
            data: (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        )
    }

    func finish(status: Int, data: Data, headers: [String: String] = [:]) {
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.openai.com/v1/responses")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "x-request-id": "req-ocr-test"]
                .merging(headers) { _, supplied in supplied }
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    func fail(_ error: Error) {
        client?.urlProtocol(self, didFailWithError: error)
    }
}

private func makeSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [OCRTestURLProtocol.self]
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: configuration)
}

nonisolated private func completed(
    _ text: String,
    status: String = "completed"
) -> [String: Any] {
    ["status": status, "output": [assistant(text)]]
}

nonisolated private func assistant(_ text: String) -> [String: Any] {
    [
        "type": "message",
        "role": "assistant",
        "content": [["type": "output_text", "text": text]],
    ]
}

nonisolated private func assistant(refusal: String) -> [String: Any] {
    [
        "type": "message",
        "role": "assistant",
        "content": [["type": "refusal", "refusal": refusal]],
    ]
}

private func testImage() -> CGImage {
    var pixels: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255]
    let data = CFDataCreate(kCFAllocatorDefault, &pixels, pixels.count)!
    let provider = CGDataProvider(data: data)!
    return CGImage(
        width: 2,
        height: 2,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: 8,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )!
}

private func requestJSON(_ request: URLRequest) -> [String: Any] {
    let data: Data
    if let body = request.httpBody {
        data = body
    } else if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var collected = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4_096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4_096)
            guard count > 0 else { break }
            collected.append(buffer, count: count)
        }
        data = collected
    } else {
        return [:]
    }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

private func until(_ label: String, _ condition: () -> Bool) async {
    let deadline = DispatchTime.now() + .seconds(2)
    while !condition() {
        if DispatchTime.now() > deadline {
            preconditionFailure("timed out: \(label)")
        }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
}

private func expect<Value: Equatable>(_ actual: Value, equals expected: Value) {
    guard actual == expected else {
        FileHandle.standardError.write(
            Data("Expected \(expected), got \(actual)\n".utf8)
        )
        exit(1)
    }
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

private let expectedPrompt = """
    Extract every readable text element from this screenshot. Output only the extracted content as clean plain text, with no introduction, no explanation, and no code fence around the whole answer. Preserve the original reading order and structure intelligently: keep paragraphs separated by blank lines, keep list bullets or numbering, preserve headings, use plain text tables only when they improve readability, and preserve code indentation when the screenshot contains code. DO NOT EVER use Markdown formatting such as bold, italic, strikethrough, blockquotes, links, or decorative headings; tables are okay (THIS IS VERY IMPORTANT). If the screenshot contains an image with visible text inside it, transcribe that image text as [image: extracted text]. If the image text is unclear, unrealistic to transcribe accurately, or there is too much image text to extract reliably, write [image] instead. Do not describe images or UI elements unless their visible text is part of the content. If no text is readable, output an empty string.
    """
