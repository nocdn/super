//
//  LLMOCRDiagnostics.swift
//  snap
//
//  Private, local-only diagnostics for Snap's non-streaming OCR requests.
//

import Darwin
import Foundation
import OSLog

actor LLMOCRDiagnostics {
    nonisolated static let directoryURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Snap", isDirectory: true)
    nonisolated static let shared = LLMOCRDiagnostics()
    nonisolated static let maximumFileBytes = 10 * 1_024 * 1_024
    nonisolated static let maximumFileCount = 5

    private static let logger = Logger(subsystem: "bartoszbak.org.snap", category: "ocr-diagnostics")
    private let directory: URL
    private let fileByteLimit: Int
    private let fileCount: Int
    private let fileManager = FileManager.default
    private let timestamps: ISO8601DateFormatter

    init(
        directoryURL: URL = LLMOCRDiagnostics.directoryURL,
        maximumFileBytes: Int = LLMOCRDiagnostics.maximumFileBytes,
        maximumFileCount: Int = LLMOCRDiagnostics.maximumFileCount
    ) {
        precondition(maximumFileBytes > 0 && maximumFileCount > 0)
        directory = directoryURL
        fileByteLimit = maximumFileBytes
        fileCount = maximumFileCount
        let timestamps = ISO8601DateFormatter()
        timestamps.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.timestamps = timestamps
    }

    /// Permissions are set on a validated descriptor, never by following a
    /// possibly replaced directory pathname.
    func prepareDirectory() throws -> URL {
        let descriptor = try privateDirectoryDescriptor()
        close(descriptor)
        return directory
    }

    /// Only our exact current/rotated filenames, never a directory or a prefix glob.
    func clear() throws {
        let directoryDescriptor = try privateDirectoryDescriptor()
        defer { close(directoryDescriptor) }
        for index in 0..<fileCount {
            let name = fileName(index)
            if try existingLogFile(name, in: directoryDescriptor) {
                guard unlinkat(directoryDescriptor, name, 0) == 0 else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }
    }

    /// Durations are monotonic milliseconds measured before this entry's write.
    /// `total` is per attempt; `operation` also includes any prior fallback attempt.
    /// Response bytes stay in memory until allowlisting; they are never dumped to disk.
    nonisolated struct Attempt: Sendable {
        let correlationID: String
        let attempt: Int
        let operationStartedUptime: UInt64
        let requestedModel: String
        let effectiveEffort: String
        let summaryRequested: Bool
        let imageWidth: Int
        let imageHeight: Int
        let startedAt = Date()
        let startedUptime = DispatchTime.now().uptimeNanoseconds
        var endedAt = Date()
        var totalMilliseconds = 0.0
        var operationMilliseconds = 0.0
        var encodingMilliseconds = 0.0
        var networkMilliseconds = 0.0
        var pngBytes: Int?
        var httpStatus: Int?
        var requestID: String?
        var responseBytes: Int?
        var responseContentLength: Int64?
        var responseByteLimit: Int?
        var responseData: Data?
        var outcome = "error"
        var errorCode: String?
        var errorMessage: String?
        var networkErrorCode: Int?
        var fallbackReason: String?

        mutating func finish(outcome: String) {
            self.outcome = outcome
            endedAt = Date()
            totalMilliseconds = LLMOCRDiagnostics.milliseconds(since: startedUptime)
            operationMilliseconds = LLMOCRDiagnostics.milliseconds(since: operationStartedUptime)
        }
    }

    nonisolated static func milliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    /// No request body/headers reach this writer. A response is projected onto an
    /// allowlist *before* redaction/serialization; malformed bodies get metadata only.
    /// Awaiting the actor makes persistence best-effort but ordered, including errors.
    func record(_ attempt: Attempt, apiKey: String) {
        do {
            var image: [String: Any] = ["width": attempt.imageWidth, "height": attempt.imageHeight]
            image["png_bytes"] = attempt.pngBytes
            var record: [String: Any] = [
                "schema_version": 1,
                "correlation_id": attempt.correlationID,
                "attempt": attempt.attempt,
                "started_at": timestamps.string(from: attempt.startedAt),
                "ended_at": timestamps.string(from: attempt.endedAt),
                "durations_ms": [
                    "total": attempt.totalMilliseconds,
                    "operation": attempt.operationMilliseconds,
                    "encoding": attempt.encodingMilliseconds,
                    "network": attempt.networkMilliseconds,
                ],
                "requested_model": attempt.requestedModel,
                "request_prompt": LLMOCRConfiguration.extractionPrompt,
                "effective_effort": attempt.effectiveEffort,
                "summary_requested": attempt.summaryRequested,
                "image": image,
                "outcome": attempt.outcome,
                "outcome_scope": "model_request",
            ]
            record["http_status"] = attempt.httpStatus
            record["x_request_id"] = attempt.requestID
            record["error_code"] = attempt.errorCode
            record["error_message"] = attempt.errorMessage
            record["network_error_code"] = attempt.networkErrorCode
            record["fallback_reason"] = attempt.fallbackReason
            record["response_bytes"] = attempt.responseBytes
            record["response_content_length"] = attempt.responseContentLength
            record["response_byte_limit"] = attempt.responseByteLimit
            if attempt.errorCode == "response_too_large" {
                record["response_omitted"] = "response_exceeds_byte_limit"
            }
            if let data = attempt.responseData {
                record["response_bytes"] = data.count
                if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    record["response_format"] = "json_object"
                    record["response"] = Self.allowedResponse(object)
                } else {
                    record["response_format"] = "invalid_json_object"
                }
            }

            var safeRecord = record.mapValues { Self.redacted($0, apiKey: apiKey) }
            var line = try encodedLine(safeRecord)
            // No per-text truncation. Only an abnormally large record exceeding an
            // entire file loses its response, explicitly, to keep retention bounded.
            if line.count > fileByteLimit {
                safeRecord.removeValue(forKey: "response")
                safeRecord["response_omitted"] = "record_exceeds_file_limit"
                safeRecord["sanitized_record_bytes"] = line.count
                line = try encodedLine(safeRecord)
            }
            guard line.count <= fileByteLimit else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try append(line)
        } catch {
            // Never put OCR content, paths, keys, or underlying error descriptions in OSLog.
            Self.logger.error("Could not write Snap OCR diagnostics.")
        }
    }

    private func encodedLine(_ record: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }

    private func fileName(_ index: Int) -> String {
        index == 0 ? "ocr-requests.jsonl" : "ocr-requests.\(index).jsonl"
    }

    private func privateDirectoryDescriptor() throws -> Int32 {
        try fileManager.createDirectory(
            at: directory.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard mkdir(directory.path, mode_t(0o700)) == 0 || errno == EEXIST else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(),
              fchmod(descriptor, mode_t(0o700)) == 0 else {
            close(descriptor)
            throw CocoaError(.fileWriteNoPermission)
        }
        return descriptor
    }

    private func append(_ line: Data) throws {
        // Pin the directory for the entire operation. Replacing its pathname with
        // a symlink cannot redirect any file open, permission change, rename or delete.
        let directoryDescriptor = try privateDirectoryDescriptor()
        defer { close(directoryDescriptor) }
        var handle = try privateLogHandle(fileName(0), in: directoryDescriptor, create: true)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        if size > 0 && size + UInt64(line.count) > UInt64(fileByteLimit) {
            try handle.close()
            let oldest = fileName(fileCount - 1)
            if try existingLogFile(oldest, in: directoryDescriptor) {
                guard unlinkat(directoryDescriptor, oldest, 0) == 0 else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            if fileCount > 1 {
                for index in stride(from: fileCount - 2, through: 0, by: -1) {
                    let source = fileName(index)
                    if try existingLogFile(source, in: directoryDescriptor) {
                        guard renameat(directoryDescriptor, source, directoryDescriptor, fileName(index + 1)) == 0 else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                    }
                }
            }
            handle = try privateLogHandle(fileName(0), in: directoryDescriptor, create: true)
        }
        let offset = try handle.seekToEnd()
        do {
            try handle.write(contentsOf: line)
        } catch {
            // A partial disk write must not corrupt the next JSONL record.
            try? handle.truncate(atOffset: offset)
            throw error
        }
    }

    private func privateLogHandle(
        _ name: String,
        in directoryDescriptor: Int32,
        create: Bool = false
    ) throws -> FileHandle {
        let descriptor = openat(
            directoryDescriptor,
            name,
            O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (create ? O_WRONLY | O_APPEND | O_CREAT : O_RDONLY),
            mode_t(0o600)
        )
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1,
              info.st_uid == geteuid(),
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            try? handle.close()
            throw CocoaError(.fileWriteNoPermission)
        }
        return handle
    }

    private func existingLogFile(_ name: String, in directoryDescriptor: Int32) throws -> Bool {
        var info = stat()
        guard fstatat(directoryDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw CocoaError(.fileWriteNoPermission)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let handle = try privateLogHandle(name, in: directoryDescriptor)
        try handle.close()
        return true
    }

    private static func allowedResponse(_ object: [String: Any]) -> [String: Any] {
        var response = strings(in: object, keys: ["id", "model", "status"])
        if let error = object["error"] as? [String: Any] {
            response["error"] = strings(in: error, keys: ["code", "type", "param", "message"])
        } else if let message = object["error"] as? String {
            response["error"] = ["message": message]
        }
        if let details = object["incomplete_details"] as? [String: Any] {
            response["incomplete_details"] = strings(in: details, keys: ["reason"])
        }
        if let usage = object["usage"] as? [String: Any] {
            var allowed: [String: Any] = [:]
            for key in ["input_tokens", "output_tokens", "total_tokens"] {
                allowed[key] = usage[key] as? Int
            }
            for (key, detail) in [
                ("input_tokens_details", "cached_tokens"),
                ("output_tokens_details", "reasoning_tokens"),
            ] {
                if let count = (usage[key] as? [String: Any])?[detail] as? Int {
                    allowed[key] = [detail: count]
                }
            }
            response["usage"] = allowed
        }
        if let output = object["output"] as? [Any] {
            response["output"] = output.compactMap { raw -> [String: Any]? in
                guard let item = raw as? [String: Any],
                      let type = item["type"] as? String,
                      type == "message" || type == "reasoning" else { return nil }
                var allowed = strings(in: item, keys: ["id", "type", "role", "status"])
                if type == "message", let content = item["content"] as? [Any] {
                    allowed["content"] = content.compactMap { raw -> [String: Any]? in
                        guard let part = raw as? [String: Any],
                              let type = part["type"] as? String,
                              type == "output_text" || type == "refusal" else { return nil }
                        return strings(in: part, keys: ["type", type == "refusal" ? "refusal" : "text"])
                    }
                } else if type == "reasoning", let summary = item["summary"] as? [Any] {
                    // Only provider-exposed summaries, never encrypted_content or
                    // a fabricated/full hidden chain-of-thought.
                    allowed["summary"] = summary.compactMap { raw -> [String: Any]? in
                        guard let part = raw as? [String: Any], part["text"] is String else { return nil }
                        return strings(in: part, keys: ["type", "text"])
                    }
                }
                return allowed
            }
        }
        return response
    }

    private static func strings(in object: [String: Any], keys: [String]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in keys { result[key] = object[key] as? String }
        return result
    }

    private static func redacted(_ value: Any, apiKey: String) -> Any {
        if var text = value as? String {
            if !apiKey.isEmpty {
                text = text.replacingOccurrences(of: apiKey, with: "[REDACTED]")
            }
            text = text.replacingOccurrences(
                of: #"(?i)\bsk-[a-z0-9_-]+"#,
                with: "[REDACTED]",
                options: .regularExpression
            )
            return text.replacingOccurrences(
                of: #"(?i)data:[^\s,\"'<>]*,[^\s\"'<>]*"#,
                with: "[REDACTED DATA URL]",
                options: .regularExpression
            )
        }
        if let object = value as? [String: Any] {
            return object.mapValues { redacted($0, apiKey: apiKey) }
        }
        if let array = value as? [Any] {
            return array.map { redacted($0, apiKey: apiKey) }
        }
        return value
    }
}
