//
//  MCPProtocolHandler.swift
//  Ecosystem MCP
//

import Foundation

nonisolated struct MCPHandlerRequest: Sendable {
    var body: Data
    var clientName: String
    var protocolVersionHeader: String?
}

nonisolated struct MCPHandlerResponse: Sendable {
    var statusCode: Int
    var headers: [String: String]
    var body: Data
}

nonisolated struct MCPSessionSettings: Sendable {
    var calendarToolsEnabled: Bool
    var calendarWriteEnabled: Bool
    var calendarDeleteEnabled: Bool
    var calendarLookAheadDays: Int
    var reminderToolsEnabled: Bool
    var reminderWriteEnabled: Bool
    var reminderDeleteEnabled: Bool
    var includeCompletedReminders: Bool
    var auditToolCalls: Bool
}

nonisolated final class MCPProtocolHandler: Sendable {
    private let sessionID = UUID().uuidString
    private let serverName = "Ecosystem MCP"
    private let serverVersion = "1.0.0"
    private let supportedVersions = [
        "2024-11-05",
        "2025-03-26",
        "2025-06-18",
        "2025-11-25",
        "2026-07-28",
    ]

    func handle(_ request: MCPHandlerRequest, settings: MCPSessionSettings) async -> MCPHandlerResponse {
        let parsed: Any
        do {
            parsed = try MCPJSON.object(from: request.body)
        } catch {
            return jsonResponse(
                statusCode: 400,
                body: JSONRPCEnvelope(dictionary: [:]).response(
                    error: -32700,
                    message: "Parse error"
                )
            )
        }

        if let batch = parsed as? [Any] {
            var responses: [Any] = []
            for item in batch {
                guard let dictionary = item as? [String: Any] else { continue }
                if let response = await handleEnvelope(
                    JSONRPCEnvelope(dictionary: dictionary),
                    request: request,
                    settings: settings
                ) {
                    responses.append(response)
                }
            }
            if responses.isEmpty {
                return MCPHandlerResponse(statusCode: 202, headers: [:], body: Data())
            }
            return jsonResponse(statusCode: 200, body: responses)
        }

        guard let dictionary = parsed as? [String: Any] else {
            return jsonResponse(
                statusCode: 400,
                body: JSONRPCEnvelope(dictionary: [:]).response(
                    error: -32600,
                    message: "Invalid Request"
                )
            )
        }

        let envelope = JSONRPCEnvelope(dictionary: dictionary)
        if let response = await handleEnvelope(envelope, request: request, settings: settings) {
            return jsonResponse(statusCode: 200, body: response)
        }
        return MCPHandlerResponse(statusCode: 202, headers: [:], body: Data())
    }

    private func handleEnvelope(
        _ envelope: JSONRPCEnvelope,
        request: MCPHandlerRequest,
        settings: MCPSessionSettings
    ) async -> [String: Any]? {
        guard envelope.hasID else {
            return nil
        }
        guard let method = envelope.method, !method.isEmpty else {
            return envelope.response(error: -32600, message: "Invalid Request")
        }

        do {
            switch method {
            case "initialize":
                return envelope.response(result: try initializeResult(from: envelope, headerVersion: request.protocolVersionHeader))
            case "ping":
                return envelope.response(result: [String: Any]())
            case "tools/list":
                return envelope.response(result: [
                    "tools": MCPToolRouter.definitions(for: toolContext(settings)).map(\.catalogEntry),
                ])
            case "tools/call":
                return envelope.response(result: await callTool(envelope: envelope, request: request, settings: settings))
            case "resources/list":
                return envelope.response(result: ["resources": resourceCatalog(settings)])
            case "resources/read":
                return envelope.response(result: try await readResource(envelope: envelope, settings: settings))
            case "logging/setLevel", "notifications/initialized", "notifications/cancelled":
                return envelope.response(result: [String: Any]())
            default:
                return envelope.response(error: -32601, message: "Method not found: \(method)")
            }
        } catch {
            return envelope.response(error: -32603, message: error.localizedDescription)
        }
    }

    private func initializeResult(from envelope: JSONRPCEnvelope, headerVersion: String?) throws -> [String: Any] {
        let params = envelope.params as? [String: Any] ?? [:]
        let requested = (params["protocolVersion"] as? String) ?? headerVersion ?? "2025-03-26"
        let version = supportedVersions.contains(requested) ? requested : "2025-03-26"
        return [
            "protocolVersion": version,
            "capabilities": [
                "tools": ["listChanged": false],
                "resources": ["subscribe": false, "listChanged": false],
            ],
            "serverInfo": [
                "name": serverName,
                "version": serverVersion,
            ],
            "instructions": """
                This server exposes this Mac's Calendar and Reminders through EventKit. \
                Call get_current_time before building dates. \
                Prefer calendar_id from list_calendars and list_id from list_reminder_lists when titles collide. \
                Dates may be ISO 8601 with an offset or a local YYYY-MM-DD / YYYY-MM-DDTHH:mm:ss value. \
                Reminder due dates without a time are all-day; timed due dates include an alert at that time unless alarms_minutes_before is set. \
                For repeating events, pass occurrence_start and span=this_event or future_events. \
                Broad event list/search calls without end use the configured look-ahead window. \
                list_reminders defaults to incomplete unless completed reminders are included in Settings or filter is all/completed. \
                delete_event and delete_reminder are only available when deletion is enabled in Settings.
                """,
        ]
    }

    private func callTool(
        envelope: JSONRPCEnvelope,
        request: MCPHandlerRequest,
        settings: MCPSessionSettings
    ) async -> [String: Any] {
        let params = envelope.params as? [String: Any] ?? [:]
        guard let name = params["name"] as? String, !name.isEmpty else {
            return toolError("Tool name is required.")
        }
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        let started = Date()
        let result = await MCPToolRouter.call(
            name: name,
            arguments: arguments,
            context: toolContext(settings)
        )
        if settings.auditToolCalls {
            MCPAuditLog.record(
                tool: name,
                client: request.clientName,
                isError: result.isError,
                duration: Date().timeIntervalSince(started)
            )
        }
        var payload: [String: Any] = [
            "content": [
                ["type": "text", "text": result.text],
            ],
            "isError": result.isError,
        ]
        if !result.isError {
            payload["structuredContent"] = result.structured
        }
        return payload
    }

    private func readResource(
        envelope: JSONRPCEnvelope,
        settings: MCPSessionSettings
    ) async throws -> [String: Any] {
        let params = envelope.params as? [String: Any] ?? [:]
        guard let uri = params["uri"] as? String else {
            throw CalendarError.invalidInput("Resource uri is required.")
        }
        let text: String
        switch uri {
        case "ecosystem://time":
            text = try MCPJSON.prettyString(CalendarRecordMapping.currentTime())
        case "ecosystem://calendars":
            guard settings.calendarToolsEnabled else {
                throw CalendarError.invalidInput("Calendar tools are disabled in Ecosystem MCP Settings.")
            }
            let calendars = try await MainActor.run {
                try CalendarService.shared.listCalendars()
            }
            text = try MCPJSON.prettyString(calendars)
        case "ecosystem://reminder-lists":
            guard settings.reminderToolsEnabled else {
                throw CalendarError.invalidInput("Reminders tools are disabled in Ecosystem MCP Settings.")
            }
            let lists = try await MainActor.run {
                try ReminderService.shared.listLists()
            }
            text = try MCPJSON.prettyString(lists)
        default:
            throw CalendarError.notFound("Unknown resource URI: \(uri)")
        }
        return [
            "contents": [
                [
                    "uri": uri,
                    "mimeType": "application/json",
                    "text": text,
                ],
            ],
        ]
    }

    private func resourceCatalog(_ settings: MCPSessionSettings) -> [[String: Any]] {
        var resources: [[String: Any]] = [
            [
                "uri": "ecosystem://time",
                "name": "Current time",
                "description": "This Mac's current date, time, and time zone.",
                "mimeType": "application/json",
            ],
        ]
        if settings.calendarToolsEnabled {
            resources.insert(
                [
                    "uri": "ecosystem://calendars",
                    "name": "Event calendars",
                    "description": "Calendars available to Calendar tools.",
                    "mimeType": "application/json",
                ],
                at: 0
            )
        }
        if settings.reminderToolsEnabled {
            resources.append(
                [
                    "uri": "ecosystem://reminder-lists",
                    "name": "Reminder lists",
                    "description": "Reminder lists available to Reminders tools.",
                    "mimeType": "application/json",
                ]
            )
        }
        return resources
    }

    private func toolContext(_ settings: MCPSessionSettings) -> MCPToolContext {
        MCPToolContext(
            calendarToolsEnabled: settings.calendarToolsEnabled,
            calendarWriteEnabled: settings.calendarWriteEnabled,
            calendarDeleteEnabled: settings.calendarDeleteEnabled,
            calendarLookAheadDays: settings.calendarLookAheadDays,
            reminderToolsEnabled: settings.reminderToolsEnabled,
            reminderWriteEnabled: settings.reminderWriteEnabled,
            reminderDeleteEnabled: settings.reminderDeleteEnabled,
            includeCompletedReminders: settings.includeCompletedReminders
        )
    }

    private func toolError(_ message: String) -> [String: Any] {
        [
            "content": [["type": "text", "text": message]],
            "isError": true,
        ]
    }

    private func jsonResponse(statusCode: Int, body: Any) -> MCPHandlerResponse {
        let data = (try? MCPJSON.data(body)) ?? Data("{}".utf8)
        return MCPHandlerResponse(
            statusCode: statusCode,
            headers: [
                "Content-Type": "application/json",
                "Mcp-Session-Id": sessionID,
            ],
            body: data
        )
    }
}

nonisolated enum MCPAuditLog {
    static func record(tool: String, client: String, isError: Bool, duration: TimeInterval) {
        let milliseconds = Int((duration * 1000).rounded())
        NSLog(
            "Ecosystem MCP: tool=%@ client=%@ result=%@ duration_ms=%d",
            tool,
            client.isEmpty ? "-" : client,
            isError ? "error" : "ok",
            milliseconds
        )
    }
}
