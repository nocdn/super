//
//  MCPToolRouter.swift
//  Ecosystem MCP
//

import Foundation

nonisolated enum MCPToolRouter {
    static func definitions(for context: MCPToolContext) -> [MCPToolDefinition] {
        guard context.calendarToolsEnabled || context.reminderToolsEnabled else {
            return []
        }
        let calendarTools = CalendarMCPTools.definitions(for: context)
        var tools: [MCPToolDefinition] = []
        if let currentTime = calendarTools.first(where: { $0.name == "get_current_time" }) {
            tools.append(currentTime)
        } else {
            tools.append(currentTimeTool)
        }
        tools.append(contentsOf: calendarTools.filter { $0.name != "get_current_time" })
        tools.append(contentsOf: ReminderMCPTools.definitions(for: context))
        return tools
    }

    static func call(
        name: String,
        arguments: [String: Any],
        context: MCPToolContext
    ) async -> MCPToolResult {
        if name == "get_current_time" {
            guard context.calendarToolsEnabled || context.reminderToolsEnabled else {
                return errorResult("Calendar and Reminders tools are disabled in Ecosystem MCP Settings.")
            }
            do {
                let value = CalendarRecordMapping.currentTime()
                return MCPToolResult(
                    text: try MCPJSON.prettyString(value),
                    structured: try MCPJSON.object(value),
                    isError: false
                )
            } catch {
                return errorResult(error.localizedDescription)
            }
        }
        if CalendarMCPTools.knows(name) {
            return await CalendarMCPTools.call(name: name, arguments: arguments, context: context)
        }
        if ReminderMCPTools.knows(name) {
            return await ReminderMCPTools.call(name: name, arguments: arguments, context: context)
        }
        return errorResult("Unknown tool: \(name)")
    }

    private static var currentTimeTool: MCPToolDefinition {
        MCPToolDefinition(
            name: "get_current_time",
            description: "Get this Mac's current date, time, weekday, and time zone. Call this before constructing dates for calendar or reminder tools.",
            inputSchema: [
                "type": "object",
                "properties": [String: Any](),
                "additionalProperties": false,
            ],
            requiresWrite: false,
            requiresDelete: false
        )
    }

    private static func errorResult(_ message: String) -> MCPToolResult {
        MCPToolResult(
            text: message,
            structured: ["error": message],
            isError: true
        )
    }
}
