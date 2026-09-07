//
//  ReminderMCPTools.swift
//  Ecosystem MCP
//

import Foundation

nonisolated enum ReminderMCPTools {
    static var all: [MCPToolDefinition] {
        [
            tool(
                "list_reminder_lists",
                "List reminder lists with ids, source (iCloud, Exchange, local, …), color, and whether they accept changes. Prefer list_id when titles collide."
            ),
            tool(
                "list_reminders",
                "List reminders. Defaults to incomplete unless Settings include completed by default, or filter is all/completed. Prefer list_id from list_reminder_lists.",
                properties: reminderFilterProperties.merging(
                    [
                        "filter": enumProp(
                            ["all", "incomplete", "completed", "overdue"],
                            "Completion filter. Defaults to incomplete, or all if completed reminders are included by default."
                        ),
                        "completed": boolProp("Optional shortcut: true for completed, false for incomplete."),
                        "start": stringProp("Optional range start (ISO 8601 or YYYY-MM-DD). Due dates for incomplete/all; completion dates for completed."),
                        "end": stringProp("Optional range end (ISO 8601 or YYYY-MM-DD)."),
                        "query": stringProp("Optional text; all words must match title, notes, location, or URL."),
                        "limit": intProp("Maximum reminders to return (default 100, max 500)."),
                    ]
                ) { _, new in new }
            ),
            tool(
                "search_reminders",
                "Search reminder titles, notes, locations, and URLs. Uses the same default completion filter as list_reminders.",
                properties: reminderFilterProperties.merging(
                    [
                        "query": stringProp("Search text. All whitespace-separated words must match."),
                        "filter": enumProp(
                            ["all", "incomplete", "completed", "overdue"],
                            "Optional completion filter."
                        ),
                        "completed": boolProp("Optional shortcut: true for completed, false for incomplete."),
                        "start": stringProp("Optional range start (ISO 8601 or YYYY-MM-DD)."),
                        "end": stringProp("Optional range end (ISO 8601 or YYYY-MM-DD)."),
                        "limit": intProp("Maximum reminders to return (default 100, max 500)."),
                    ]
                ) { _, new in new },
                required: ["query"]
            ),
            tool(
                "get_reminder",
                "Read one reminder by EventKit calendar item id.",
                properties: [
                    "reminder_id": stringProp("Reminder identifier returned by list/search/get."),
                ],
                required: ["reminder_id"]
            ),
            tool(
                "list_overdue_reminders",
                "List incomplete reminders whose due date is in the past.",
                properties: reminderFilterProperties.merging(
                    [
                        "limit": intProp("Maximum reminders to return (default 100, max 500)."),
                    ]
                ) { _, new in new }
            ),
            tool(
                "create_reminder",
                "Create a reminder. Title is required. Uses the default list when list_id/name are omitted. Date-only due dates are all-day. Timed due dates get an alert at that time unless alarms_minutes_before is set.",
                properties: reminderWriteProperties.merging(
                    [
                        "title": stringProp("Reminder title."),
                    ]
                ) { _, new in new },
                required: ["title"],
                requiresWrite: true
            ),
            tool(
                "update_reminder",
                "Update an existing reminder. Only send fields that should change. Use clear_due_date / clear_start_date to remove dates.",
                properties: reminderWriteProperties.merging(
                    [
                        "reminder_id": stringProp("Reminder identifier to update."),
                        "clear_due_date": boolProp("If true, remove the due date."),
                        "clear_start_date": boolProp("If true, remove the start date."),
                        "is_completed": boolProp("Mark complete or incomplete."),
                    ]
                ) { _, new in new },
                required: ["reminder_id"],
                requiresWrite: true
            ),
            tool(
                "complete_reminder",
                "Mark a reminder as completed.",
                properties: [
                    "reminder_id": stringProp("Reminder identifier to complete."),
                ],
                required: ["reminder_id"],
                requiresWrite: true
            ),
            tool(
                "uncomplete_reminder",
                "Mark a completed reminder as incomplete.",
                properties: [
                    "reminder_id": stringProp("Reminder identifier to reopen."),
                ],
                required: ["reminder_id"],
                requiresWrite: true
            ),
            tool(
                "batch_complete_reminders",
                "Mark several reminders completed in one EventKit commit (max 100).",
                properties: [
                    "reminder_ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Reminder identifiers to complete.",
                    ],
                ],
                required: ["reminder_ids"],
                requiresWrite: true
            ),
            tool(
                "delete_reminder",
                "Permanently delete a reminder.",
                properties: [
                    "reminder_id": stringProp("Reminder identifier to delete."),
                ],
                required: ["reminder_id"],
                requiresDelete: true
            ),
        ]
    }

    static func knows(_ name: String) -> Bool {
        all.contains { $0.name == name }
    }

    static func definitions(for context: MCPToolContext) -> [MCPToolDefinition] {
        guard context.reminderToolsEnabled else { return [] }
        return all.filter { tool in
            if tool.requiresDelete {
                return context.reminderWriteEnabled && context.reminderDeleteEnabled
            }
            if tool.requiresWrite {
                return context.reminderWriteEnabled
            }
            return true
        }
    }

    static func call(
        name: String,
        arguments: [String: Any],
        context: MCPToolContext
    ) async -> MCPToolResult {
        guard context.reminderToolsEnabled else {
            return errorResult("Reminders tools are disabled in Ecosystem MCP Settings.")
        }

        let allowed = definitions(for: context)
        guard let definition = allowed.first(where: { $0.name == name }) else {
            if all.contains(where: { $0.name == name }) {
                if name == "delete_reminder" {
                    return errorResult("Deleting reminders is disabled in Ecosystem MCP Settings.")
                }
                return errorResult("Reminder changes are disabled in Ecosystem MCP Settings.")
            }
            return errorResult("Unknown tool: \(name)")
        }

        do {
            let value: any Encodable = try await dispatch(
                definition.name,
                arguments: arguments,
                context: context
            )
            let text = try MCPJSON.prettyString(value)
            return MCPToolResult(text: text, structured: try MCPJSON.object(value), isError: false)
        } catch {
            return errorResult(error.localizedDescription)
        }
    }

    @MainActor
    private static func dispatch(
        _ name: String,
        arguments: [String: Any],
        context: MCPToolContext
    ) async throws -> any Encodable {
        let service = ReminderService.shared
        switch name {
        case "list_reminder_lists":
            return try service.listLists()
        case "list_reminders":
            return try await service.listReminders(listQuery(arguments, context: context, requireQuery: false))
        case "search_reminders":
            return try await service.searchReminders(listQuery(arguments, context: context, requireQuery: true))
        case "get_reminder":
            return try service.getReminder(id: try requireReminderID(arguments))
        case "list_overdue_reminders":
            return try await service.overdueReminders(
                listID: listID(from: arguments),
                listName: listName(from: arguments),
                limit: MCPJSON.int(arguments, "limit")
            )
        case "create_reminder":
            return try service.createReminder(try createDraft(from: arguments))
        case "update_reminder":
            return try service.updateReminder(try updateDraft(from: arguments))
        case "complete_reminder":
            return try service.completeReminder(id: try requireReminderID(arguments), completed: true)
        case "uncomplete_reminder":
            return try service.completeReminder(id: try requireReminderID(arguments), completed: false)
        case "batch_complete_reminders":
            let ids = MCPJSON.stringArray(arguments, "reminder_ids")
                ?? MCPJSON.stringArray(arguments, "ids")
                ?? []
            return try service.completeReminders(ids: ids)
        case "delete_reminder":
            let reminderID = try requireReminderID(arguments)
            try service.deleteReminder(id: reminderID)
            return ReminderDeleteResult(deleted: true, reminderId: reminderID)
        default:
            throw CalendarError.invalidInput("Unknown tool: \(name)")
        }
    }

    private static func listQuery(
        _ arguments: [String: Any],
        context: MCPToolContext,
        requireQuery: Bool
    ) throws -> ReminderListQuery {
        let query = MCPJSON.string(arguments, "query")
        if requireQuery {
            guard let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CalendarError.invalidInput("query is required.")
            }
        }
        return ReminderListQuery(
            listID: listID(from: arguments),
            listName: listName(from: arguments),
            filter: try completionFilter(from: arguments, includeCompletedByDefault: context.includeCompletedReminders),
            start: MCPJSON.string(arguments, "start"),
            end: MCPJSON.string(arguments, "end"),
            query: query,
            limit: MCPJSON.int(arguments, "limit")
        )
    }

    private static func createDraft(from arguments: [String: Any]) throws -> CreateReminderDraft {
        guard let title = MCPJSON.string(arguments, "title")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            throw CalendarError.invalidInput("title is required.")
        }
        return CreateReminderDraft(
            title: title,
            notes: MCPJSON.string(arguments, "notes"),
            url: MCPJSON.string(arguments, "url"),
            location: MCPJSON.string(arguments, "location"),
            dueDate: MCPJSON.string(arguments, "due_date"),
            startDate: MCPJSON.string(arguments, "start_date"),
            isAllDay: MCPJSON.bool(arguments, "is_all_day"),
            listID: listID(from: arguments),
            listName: listName(from: arguments),
            timeZone: MCPJSON.string(arguments, "time_zone"),
            priority: try ReminderPriority.parse(from: arguments),
            alarmsMinutesBefore: MCPJSON.intArray(arguments, "alarms_minutes_before"),
            recurrence: try recurrence(from: arguments)
        )
    }

    private static func updateDraft(from arguments: [String: Any]) throws -> UpdateReminderDraft {
        UpdateReminderDraft(
            reminderID: try requireReminderID(arguments),
            title: MCPJSON.string(arguments, "title"),
            notes: MCPJSON.string(arguments, "notes"),
            url: MCPJSON.string(arguments, "url"),
            location: MCPJSON.string(arguments, "location"),
            dueDate: MCPJSON.string(arguments, "due_date"),
            startDate: MCPJSON.string(arguments, "start_date"),
            clearDueDate: MCPJSON.bool(arguments, "clear_due_date") == true,
            clearStartDate: MCPJSON.bool(arguments, "clear_start_date") == true,
            isAllDay: MCPJSON.bool(arguments, "is_all_day"),
            isCompleted: MCPJSON.bool(arguments, "is_completed"),
            listID: listID(from: arguments),
            listName: listName(from: arguments),
            timeZone: MCPJSON.string(arguments, "time_zone"),
            priority: try ReminderPriority.parse(from: arguments),
            alarmsMinutesBefore: MCPJSON.intArray(arguments, "alarms_minutes_before"),
            recurrence: try recurrence(from: arguments)
        )
    }

    private static func requireReminderID(_ arguments: [String: Any]) throws -> String {
        if let id = MCPJSON.string(arguments, "reminder_id"), !id.isEmpty {
            return id
        }
        if let id = MCPJSON.string(arguments, "id"), !id.isEmpty {
            return id
        }
        throw CalendarError.invalidInput("reminder_id is required.")
    }

    private static func listID(from arguments: [String: Any]) -> String? {
        MCPJSON.string(arguments, "list_id") ?? MCPJSON.string(arguments, "calendar_id")
    }

    private static func listName(from arguments: [String: Any]) -> String? {
        MCPJSON.string(arguments, "list_name") ?? MCPJSON.string(arguments, "calendar_name")
    }

    private static func completionFilter(
        from arguments: [String: Any],
        includeCompletedByDefault: Bool
    ) throws -> ReminderCompletionFilter {
        if let raw = MCPJSON.string(arguments, "filter")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            switch raw.lowercased() {
            case "all":
                return .all
            case "incomplete", "open", "todo":
                return .incomplete
            case "completed", "complete", "done":
                return .completed
            case "overdue":
                return .overdue
            default:
                throw CalendarError.invalidInput(
                    "Invalid filter '\(raw)'. Use all, incomplete, completed, or overdue."
                )
            }
        }
        if let completed = MCPJSON.bool(arguments, "completed") {
            return completed ? .completed : .incomplete
        }
        return includeCompletedByDefault ? .all : .incomplete
    }

    private static func recurrence(from arguments: [String: Any]) throws -> RecurrenceInput? {
        guard let object = MCPJSON.dictionary(arguments, "recurrence") else { return nil }
        guard let frequency = MCPJSON.string(object, "frequency") else {
            throw CalendarError.invalidInput("recurrence.frequency is required.")
        }
        return RecurrenceInput(
            frequency: frequency,
            interval: MCPJSON.int(object, "interval"),
            daysOfWeek: MCPJSON.intArray(object, "days_of_week"),
            daysOfMonth: MCPJSON.intArray(object, "days_of_month"),
            monthsOfYear: MCPJSON.intArray(object, "months_of_year"),
            weeksOfYear: MCPJSON.intArray(object, "weeks_of_year"),
            setPositions: MCPJSON.intArray(object, "set_positions"),
            occurrenceCount: MCPJSON.int(object, "occurrence_count"),
            endDate: MCPJSON.string(object, "end_date")
        )
    }

    private static func errorResult(_ message: String) -> MCPToolResult {
        MCPToolResult(
            text: message,
            structured: ["error": message],
            isError: true
        )
    }

    private static func tool(
        _ name: String,
        _ description: String,
        properties: [String: Any] = [:],
        required: [String] = [],
        requiresWrite: Bool = false,
        requiresDelete: Bool = false
    ) -> MCPToolDefinition {
        var schema: [String: Any] = [
            "type": "object",
            "properties": properties,
            "additionalProperties": false,
        ]
        if !required.isEmpty {
            schema["required"] = required
        }
        return MCPToolDefinition(
            name: name,
            description: description,
            inputSchema: schema,
            requiresWrite: requiresWrite,
            requiresDelete: requiresDelete
        )
    }
}

nonisolated private let reminderFilterProperties: [String: Any] = [
    "list_id": stringProp("Optional reminder list identifier from list_reminder_lists."),
    "list_name": stringProp("Optional reminder list title. Use list_id if more than one list shares the name."),
    "calendar_id": stringProp("Alias for list_id."),
    "calendar_name": stringProp("Alias for list_name."),
]

nonisolated private let reminderWriteProperties: [String: Any] = [
    "notes": stringProp("Notes or description."),
    "url": stringProp("URL associated with the reminder."),
    "location": stringProp("Location text."),
    "due_date": stringProp("Due date (ISO 8601 or YYYY-MM-DD). Date-only values are all-day."),
    "start_date": stringProp("Optional start date (ISO 8601 or YYYY-MM-DD). Not required on macOS when a due date is set."),
    "is_all_day": boolProp("Whether the due/start dates are all-day. Inferred from date-only values when omitted."),
    "list_id": stringProp("Target list identifier. Uses the default reminder list if omitted."),
    "list_name": stringProp("Target list title. Prefer list_id when names collide."),
    "calendar_id": stringProp("Alias for list_id."),
    "calendar_name": stringProp("Alias for list_name."),
    "time_zone": stringProp("IANA time zone identifier, for example Europe/London. Always set on due dates so they are not floating."),
    "priority": [
        "description": "0=none, 1-4=high, 5=medium, 6-9=low. Also accepts none, high, medium, or low.",
        "oneOf": [
            ["type": "integer", "minimum": 0, "maximum": 9],
            ["type": "string"],
        ],
    ],
    "alarms_minutes_before": [
        "type": "array",
        "items": ["type": "integer"],
        "description": "Alert offsets in minutes before the due date, for example [0, 60].",
    ],
    "recurrence": [
        "type": "object",
        "description": "Repeating rule. Frequency is required.",
        "properties": [
            "frequency": enumProp(["daily", "weekly", "monthly", "yearly"], "How often the reminder repeats."),
            "interval": intProp("Repeat every N frequency units (default 1)."),
            "days_of_week": [
                "type": "array",
                "items": ["type": "integer"],
                "description": "Weekdays as 1=Sunday through 7=Saturday.",
            ],
            "days_of_month": [
                "type": "array",
                "items": ["type": "integer"],
                "description": "Days of the month (1-31, negative from the end).",
            ],
            "months_of_year": [
                "type": "array",
                "items": ["type": "integer"],
                "description": "Months (1-12).",
            ],
            "occurrence_count": intProp("Stop after this many occurrences."),
            "end_date": stringProp("Optional recurrence end (ISO 8601)."),
        ],
        "required": ["frequency"],
    ],
]
