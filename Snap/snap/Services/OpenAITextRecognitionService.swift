//
//  OpenAITextRecognitionService.swift
//  snap
//
//  Non-streaming OpenAI Responses OCR for a full-resolution PNG screenshot.
//

import CoreGraphics
import Foundation
import ImageIO

nonisolated enum OpenAITextRecognitionService {
    private static let endpoint = URL(string: "https://api.openai.com/v1/responses")!
    private static let timeoutInterval: TimeInterval = 300
    private static let maximumResponseBytes = 16 * 1_024 * 1_024
    private static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeoutInterval
        configuration.timeoutIntervalForResource = timeoutInterval
        configuration.waitsForConnectivity = true
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    static func recognizeText(
        in image: CGImage,
        configuration: LLMOCRConfiguration,
        session: URLSession? = nil,
        diagnostics: LLMOCRDiagnostics = .shared
    ) async throws -> String {
        let session = session ?? defaultSession
        let work = Task.detached(priority: .userInitiated) {
            try await performRecognition(
                in: image,
                configuration: configuration,
                session: session,
                diagnostics: diagnostics
            )
        }
        return try await withTaskCancellationHandler {
            let text = try await work.value
            try Task.checkCancellation()
            return text
        } onCancel: {
            work.cancel()
        }
    }

    private nonisolated static func performRecognition(
        in image: CGImage,
        configuration: LLMOCRConfiguration,
        session: URLSession,
        diagnostics: LLMOCRDiagnostics
    ) async throws -> String {
        let operationStart = DispatchTime.now().uptimeNanoseconds
        let correlationID = UUID().uuidString
        var pngData: Data?
        var includeSummary = configuration.includesReasoningEffort
            && configuration.reasoningEffort != .none
        var fallbackReason: String?

        for attempt in 1...2 {
            var entry = LLMOCRDiagnostics.Attempt(
                correlationID: correlationID,
                attempt: attempt,
                operationStartedUptime: operationStart,
                requestedModel: configuration.modelID,
                effectiveEffort: configuration.includesReasoningEffort
                    ? configuration.reasoningEffort.rawValue : "none",
                summaryRequested: includeSummary,
                imageWidth: image.width,
                imageHeight: image.height
            )
            entry.pngBytes = pngData?.count
            entry.fallbackReason = fallbackReason
            entry.responseByteLimit = maximumResponseBytes
            var encodingStart: UInt64?
            var networkStart: UInt64?
            var object: [String: Any]?
            let text: String

            do {
                try Task.checkCancellation()
                encodingStart = DispatchTime.now().uptimeNanoseconds
                if pngData == nil { pngData = try losslessPNGData(from: image) }
                entry.pngBytes = pngData?.count
                try Task.checkCancellation()
                let body = requestBody(
                    pngData: pngData!,
                    configuration: configuration,
                    includeReasoningSummary: includeSummary
                )
                let bodyData = try JSONSerialization.data(withJSONObject: body)
                entry.encodingMilliseconds = LLMOCRDiagnostics.milliseconds(since: encodingStart!)
                encodingStart = nil
                try Task.checkCancellation()

                var request = URLRequest(url: endpoint)
                request.httpMethod = "POST"
                request.timeoutInterval = timeoutInterval
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                request.httpBody = bodyData

                networkStart = DispatchTime.now().uptimeNanoseconds
                let (bytes, response) = try await session.bytes(for: request)
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse else {
                    throw OpenAITextRecognitionError.malformedResponse
                }
                entry.httpStatus = http.statusCode
                entry.requestID = http.value(forHTTPHeaderField: "x-request-id")
                entry.responseBytes = 0
                if http.expectedContentLength >= 0 {
                    entry.responseContentLength = http.expectedContentLength
                }
                try Task.checkCancellation()
                guard http.expectedContentLength <= maximumResponseBytes else {
                    throw OpenAITextRecognitionError.responseTooLarge
                }
                var data = Data()
                data.reserveCapacity(Int(max(0, http.expectedContentLength)))
                for try await byte in bytes {
                    try Task.checkCancellation()
                    entry.responseBytes = data.count + 1
                    guard data.count < maximumResponseBytes else {
                        throw OpenAITextRecognitionError.responseTooLarge
                    }
                    data.append(byte)
                }
                entry.networkMilliseconds = LLMOCRDiagnostics.milliseconds(since: networkStart!)
                networkStart = nil
                entry.responseData = data
                object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                try Task.checkCancellation()
                guard (200...299).contains(http.statusCode) else {
                    throw OpenAITextRecognitionError.http(statusCode: http.statusCode)
                }
                guard let object else { throw OpenAITextRecognitionError.malformedResponse }
                text = try extractedText(from: object)
                try Task.checkCancellation()
            } catch {
                if let encodingStart {
                    entry.encodingMilliseconds = LLMOCRDiagnostics.milliseconds(since: encodingStart)
                }
                if let networkStart {
                    entry.networkMilliseconds = LLMOCRDiagnostics.milliseconds(since: networkStart)
                }
                let cancelled = Task.isCancelled || error is CancellationError
                    || (error as? URLError)?.code == .cancelled
                let safeError = (error as? OpenAITextRecognitionError)
                    ?? OpenAITextRecognitionError.requestFailed
                entry.errorCode = cancelled ? "cancelled" : safeError.diagnosticCode
                entry.errorMessage = cancelled ? "The OCR request was cancelled." : safeError.localizedDescription
                entry.networkErrorCode = (error as? URLError)?.code.rawValue

                let retryReason = !cancelled && attempt == 1 && includeSummary && entry.httpStatus == 400
                    ? reasoningSummaryFallbackReason(in: object) : nil
                if let retryReason { entry.fallbackReason = retryReason }
                entry.finish(outcome: cancelled ? "cancelled" : "error")
                await diagnostics.record(entry, apiKey: configuration.apiKey)
                if cancelled || Task.isCancelled { throw CancellationError() }
                guard let retryReason else { throw safeError }
                includeSummary = false
                fallbackReason = retryReason
                continue
            }
            // One record per model/transport attempt, not per clipboard delivery.
            // Cancellation during persistence must prevent delivery, not rewrite its outcome.
            entry.finish(outcome: text.isEmpty ? "empty" : "success")
            await diagnostics.record(entry, apiKey: configuration.apiKey)
            try Task.checkCancellation()
            return text
        }
        throw OpenAITextRecognitionError.failedResponse
    }

    private nonisolated static func requestBody(
        pngData: Data,
        configuration: LLMOCRConfiguration,
        includeReasoningSummary: Bool
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": configuration.modelID,
            "store": false,
            "stream": false,
            "input": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": LLMOCRConfiguration.extractionPrompt,
                        ],
                        [
                            "type": "input_image",
                            "image_url": "data:image/png;base64,\(pngData.base64EncodedString())",
                            "detail": "high",
                        ],
                    ],
                ],
            ],
        ]
        if configuration.includesReasoningEffort {
            var reasoning = [
                "effort": configuration.reasoningEffort.rawValue,
            ]
            if includeReasoningSummary { reasoning["summary"] = "auto" }
            body["reasoning"] = reasoning
        }
        return body
    }

    private nonisolated static func reasoningSummaryFallbackReason(
        in object: [String: Any]?
    ) -> String? {
        guard let error = object?["error"] as? [String: Any] else { return nil }
        let parameter = (error["param"] as? String)?.lowercased()
        let details = [error["message"], error["code"]].compactMap { $0 as? String }
            .joined(separator: " ").lowercased().replacingOccurrences(of: "_", with: " ")
        guard parameter == "reasoning.summary"
            || details.contains("reasoning.summary")
            || details.contains("reasoning summary")
            || details.contains("reasoning summaries") else { return nil }
        if details.contains("verif") { return "reasoning_summary_requires_verification" }
        if ["unsupported", "not supported", "does not support", "unknown parameter",
            "unrecognized", "unavailable", "not available", "not allowed"].contains(where: details.contains) {
            return "reasoning_summary_unsupported"
        }
        return nil
    }

    private nonisolated static func losslessPNGData(from image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            "public.png" as CFString,
            1,
            nil
        ) else {
            throw OpenAITextRecognitionError.imageEncodingFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw OpenAITextRecognitionError.imageEncodingFailed
        }
        return data as Data
    }

    private nonisolated static func extractedText(from object: [String: Any]) throws -> String {
        switch object["status"] as? String {
        case "completed":
            break
        case "incomplete":
            throw OpenAITextRecognitionError.incompleteResponse
        case "failed":
            throw OpenAITextRecognitionError.failedResponse
        case "cancelled":
            throw CancellationError()
        default:
            throw OpenAITextRecognitionError.malformedResponse
        }
        guard let output = object["output"] as? [[String: Any]] else {
            throw OpenAITextRecognitionError.malformedResponse
        }

        var messages: [String] = []
        for item in output {
            guard item["type"] as? String == "message" else { continue }
            guard item["role"] as? String == "assistant" else { continue }
            guard let content = item["content"] as? [[String: Any]] else {
                throw OpenAITextRecognitionError.malformedResponse
            }
            var parts: [String] = []
            for part in content {
                switch part["type"] as? String {
                case "output_text":
                    guard let text = part["text"] as? String else {
                        throw OpenAITextRecognitionError.malformedResponse
                    }
                    parts.append(text)
                case "refusal":
                    throw OpenAITextRecognitionError.refusal
                default:
                    break
                }
            }
            let text = parts.joined()
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                messages.append(text)
            }
        }

        let joined = messages.joined(separator: "\n\n")
        return joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : joined
    }
}

nonisolated enum OpenAIHTTPErrorMessage {
    static func message(for statusCode: Int) -> String {
        switch statusCode {
        case 400:
            return "OpenAI rejected the request."
        case 401, 403:
            return "OpenAI rejected the API key."
        case 404:
            return "OpenAI could not find that model."
        case 429:
            return "OpenAI's rate limit was reached."
        default:
            return "OpenAI HTTP \(statusCode)."
        }
    }
}

nonisolated enum OpenAITextRecognitionError: LocalizedError, Sendable {
    case http(statusCode: Int)
    case malformedResponse
    case incompleteResponse
    case failedResponse
    case refusal
    case imageEncodingFailed
    case requestFailed
    case responseTooLarge

    var diagnosticCode: String {
        switch self {
        case .http: return "http"
        case .malformedResponse: return "malformed_response"
        case .incompleteResponse: return "incomplete_response"
        case .failedResponse: return "failed_response"
        case .refusal: return "refusal"
        case .imageEncodingFailed: return "image_encoding_failed"
        case .requestFailed: return "request_failed"
        case .responseTooLarge: return "response_too_large"
        }
    }

    var errorDescription: String? {
        switch self {
        case .http(let statusCode):
            return OpenAIHTTPErrorMessage.message(for: statusCode)
        case .malformedResponse:
            return "OpenAI returned a malformed response."
        case .incompleteResponse:
            return "OpenAI returned an incomplete response."
        case .failedResponse:
            return "OpenAI could not complete the response."
        case .refusal:
            return "OpenAI refused to extract text from the screenshot."
        case .imageEncodingFailed:
            return "Snap could not encode the screenshot as PNG."
        case .requestFailed:
            return "Snap could not complete the OpenAI request."
        case .responseTooLarge:
            return "OpenAI returned too much response data."
        }
    }
}

nonisolated enum LLMOCRModelDiscoveryClient {
    private static let endpoint = URL(string: "https://api.openai.com/v1/models")!
    private static let maximumResponseBytes = 5_000_000

    struct DiscoveryError: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    static func availableModels(
        apiKey: String,
        session: URLSession
    ) async throws -> [LLMOCRModel] {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 45
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }

        guard let http = response as? HTTPURLResponse else {
            throw DiscoveryError(message: "OpenAI returned an invalid response.")
        }
        guard data.count <= maximumResponseBytes else {
            throw DiscoveryError(message: "OpenAI returned too much model data.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw DiscoveryError(
                message: OpenAIHTTPErrorMessage.message(for: http.statusCode)
            )
        }

        let list: OpenAIModelList
        do {
            list = try JSONDecoder().decode(OpenAIModelList.self, from: data)
        } catch {
            throw DiscoveryError(message: "OpenAI returned malformed model data.")
        }

        let now = Date().timeIntervalSince1970
        return list.data.compactMap { model in
            if let shutdownDate = model.shutdownDate, shutdownDate <= now {
                return nil
            }
            guard LLMOCRModelCatalog.isSupportedImageModel(id: model.id) else {
                return nil
            }
            return LLMOCRModel(
                id: model.id,
                displayName: model.id == LLMOCRModelCatalog.defaultModel.id
                    ? LLMOCRModelCatalog.defaultModel.displayName
                    : model.id
            )
        }
    }

    private struct OpenAIModelList: Decodable {
        let data: [OpenAIModel]
    }

    private struct OpenAIModel: Decodable {
        let id: String
        let shutdownDate: TimeInterval?

        private enum CodingKeys: String, CodingKey {
            case id
            case shutdownDate = "shutdown_date"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            if let timestamp = try? container.decodeIfPresent(
                TimeInterval.self,
                forKey: .shutdownDate
            ) {
                shutdownDate = timestamp
            } else if let value = try? container.decode(
                String.self,
                forKey: .shutdownDate
            ) {
                shutdownDate = TimeInterval(value)
                    ?? ISO8601DateFormatter().date(from: value)?.timeIntervalSince1970
                    ?? ISO8601DateFormatter().date(
                        from: value + "T00:00:00Z"
                    )?.timeIntervalSince1970
            } else {
                shutdownDate = nil
            }
        }
    }
}
