//
//  CalendarMCPTools.swift
//  Ecosystem MCP
//

import Foundation

nonisolated struct MCPToolDefinition: @unchecked Sendable {
    var name: String
    var description: String
    var inputSchema: [String: Any]
    var requiresWrite: Bool
    var requiresDelete: Bool

    var catalogEntry: [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": inputSchema,
        ]
    }
}

nonisolated struct MCPToolResult: @unchecked Sendable {
    var text: String
    var structured: Any
    var isError: Bool
}

nonisolated struct CalendarDeleteResult: Encodable, Sendable {
    var deleted: Bool
    var eventId: String

    enum CodingKeys: String, CodingKey {
        case deleted
        case eventId = "event_id"
    }
}

nonisolated struct MCPToolContext: Sendable {
    var calendarToolsEnabled: Bool
    var calendarWriteEnabled: Bool
    var calendarDeleteEnabled: Bool
    var calendarLookAheadDays: Int
    var reminderToolsEnabled: Bool
    var reminderWriteEnabled: Bool
    var reminderDeleteEnabled: Bool
    var includeCompletedReminders: Bool
}

nonisolated enum CalendarMCPTools {
    static var all: [MCPToolDefinition] {
        [
            tool(
                "get_current_time",
                "Get this Mac's current date, time, weekday, and time zone. Call this before constructing dates for calendar or reminder tools."
            ),
            tool(
                "list_calendars",
                "List event calendars with ids, source (iCloud, Exchange, local, …), color, and whether they accept changes."
            ),
            tool(
                "list_events",
                "List events in a date range. If start/end are omitted, starts now and uses the configured default search window. Prefer calendar_id when names collide.",
                properties: [
                    "start": stringProp("Range start (ISO 8601 or YYYY-MM-DD). Defaults to now."),
                    "end": stringProp("Range end (ISO 8601 or YYYY-MM-DD). Defaults to start plus the configured look-ahead."),
                    "calendar_id": stringProp("Optional calendar identifier from list_calendars."),
                    "calendar_name": stringProp("Optional calendar title. Use calendar_id if more than one calendar shares the name."),
                    "query": stringProp("Optional text; all words must match title, notes, location, or URL."),
                    "limit": intProp("Maximum events to return (default 100, max 500)."),
                ]
            ),
            tool(
                "search_events",
                "Search event titles, notes, locations, and URLs. Date bounds default to now through the configured look-ahead.",
                properties: [
                    "query": stringProp("Search text. All whitespace-separated words must match."),
                    "start": stringProp("Optional range start (ISO 8601 or YYYY-MM-DD)."),
                    "end": stringProp("Optional range end (ISO 8601 or YYYY-MM-DD)."),
                    "calendar_id": stringProp("Optional calendar identifier."),
                    "calendar_name": stringProp("Optional calendar title."),
                    "limit": intProp("Maximum events to return (default 100, max 500)."),
                ],
                required: ["query"]
            ),
            tool(
                "get_event",
                "Read one event by EventKit event id. For a specific occurrence of a repeating series, also pass occurrence_start.",
                properties: [
                    "event_id": stringProp("Event identifier returned by list/search/get."),
                    "occurrence_start": stringProp("Optional start of a recurring occurrence to disambiguate the series."),
                ],
                required: ["event_id"]
            ),
            tool(
                "list_upcoming",
                "List the next upcoming events from now. No date range required.",
                properties: [
                    "count": intProp("How many events to return (default 10, max 500)."),
                    "calendar_id": stringProp("Optional calendar identifier."),
                    "calendar_name": stringProp("Optional calendar title."),
                ]
            ),
            tool(
                "today",
                "List events that occur today in the system time zone.",
                properties: calendarFilterProperties
            ),
            tool(
                "tomorrow",
                "List events that occur tomorrow in the system time zone.",
                properties: calendarFilterProperties
            ),
            tool(
                "create_event",
                "Create a calendar event. Title, start, and end are required. Uses the default calendar when calendar_id/name are omitted. All-day date-only ends are inclusive.",
                properties: eventWriteProperties.merging(
                    [
                        "title": stringProp("Event title."),
                        "start": stringProp("Start (ISO 8601 or YYYY-MM-DD)."),
                        "end": stringProp("End (ISO 8601 or YYYY-MM-DD). For all-day date-only values, the end day is included."),
                    ]
                ) { _, new in new },
                required: ["title", "start", "end"],
                requiresWrite: true
            ),
            tool(
                "update_event",
                "Update an existing event. Only send fields that should change. For repeating events, span defaults to this occurrence.",
                properties: eventWriteProperties.merging(
                    [
                        "event_id": stringProp("Event identifier to update."),
                        "occurrence_start": stringProp("Start of the occurrence when updating one instance of a repeating event."),
                        "title": stringProp("New title."),
                        "start": stringProp("New start (ISO 8601 or YYYY-MM-DD)."),
                        "end": stringProp("New end (ISO 8601 or YYYY-MM-DD)."),
                        "span": enumProp(
                            ["this_event", "future_events"],
                            "For repeating events: this_event (default) or future_events."
                        ),
                    ]
                ) { _, new in new },
                required: ["event_id"],
                requiresWrite: true
            ),
            tool(
                "move_event",
                "Move an event to a new start time, keeping duration unless new_end is set.",
                properties: [
                    "event_id": stringProp("Event identifier to move."),
                    "occurrence_start": stringProp("Start of the occurrence when moving one instance of a repeating event."),
                    "new_start": stringProp("New start (ISO 8601 or YYYY-MM-DD)."),
                    "new_end": stringProp("Optional new end. If omitted, the original duration is kept."),
                    "span": enumProp(
                        ["this_event", "future_events"],
                        "For repeating events: this_event (default) or future_events."
                    ),
                ],
                required: ["event_id", "new_start"],
                requiresWrite: true
            ),
            tool(
                "delete_event",
                "Permanently delete an event. For repeating events, span defaults to this occurrence only.",
                properties: [
                    "event_id": stringProp("Event identifier to delete."),
                    "occurrence_start": stringProp("Start of the occurrence when deleting one instance of a repeating event."),
                    "span": enumProp(
                        ["this_event", "future_events"],
                        "For repeating events: this_event (default) or future_events."
                    ),
                ],
                required: ["event_id"],
                requiresDelete: true
            ),
        ]
    }

    static func knows(_ name: String) -> Bool {
        all.contains { $0.name == name }
    }

    static func definitions(for context: MCPToolContext) -> [MCPToolDefinition] {
        guard context.calendarToolsEnabled else { return [] }
        return all.filter { tool in
            if tool.requiresDelete {
                return context.calendarWriteEnabled && context.calendarDeleteEnabled
            }
            if tool.requiresWrite {
                return context.calendarWriteEnabled
            }
            return true
        }
    }

    static func call(
        name: String,
        arguments: [String: Any],
        context: MCPToolContext
    ) async -> MCPToolResult {
        guard context.calendarToolsEnabled else {
            return errorResult("Calendar tools are disabled in Ecosystem MCP Settings.")
        }

        let allowed = definitions(for: context)
        guard let definition = allowed.first(where: { $0.name == name }) else {
            if all.contains(where: { $0.name == name }) {
                if name == "delete_event" {
                    return errorResult("Deleting events is disabled in Ecosystem MCP Settings.")
                }
                return errorResult("Calendar changes are disabled in Ecosystem MCP Settings.")
            }
            return errorResult("Unknown tool: \(name)")
        }

        do {
            let value: any Encodable = try await MainActor.run {
                try dispatch(definition.name, arguments: arguments, context: context)
            }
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
    ) throws -> any Encodable {
        let service = CalendarService.shared
        switch name {
        case "get_current_time":
            return CalendarRecordMapping.currentTime()
        case "list_calendars":
            return try service.listCalendars()
        case "list_events":
            return try service.listEvents(eventListQuery(arguments, context: context, requireQuery: false))
        case "search_events":
            return try service.listEvents(eventListQuery(arguments, context: context, requireQuery: true))
        case "get_event":
            guard let eventID = MCPJSON.string(arguments, "event_id"), !eventID.isEmpty else {
                throw CalendarError.invalidInput("event_id is required.")
            }
            return try service.getEvent(
                id: eventID,
                occurrenceStart: MCPJSON.string(arguments, "occurrence_start")
            )
        case "list_upcoming":
            return try service.upcomingEvents(
                count: MCPJSON.int(arguments, "count"),
                calendarID: MCPJSON.string(arguments, "calendar_id"),
                calendarName: MCPJSON.string(arguments, "calendar_name")
            )
        case "today":
            return try service.eventsRelative(
                daysFromNow: 0,
                calendarID: MCPJSON.string(arguments, "calendar_id"),
                calendarName: MCPJSON.string(arguments, "calendar_name")
            )
        case "tomorrow":
            return try service.eventsRelative(
                daysFromNow: 1,
                calendarID: MCPJSON.string(arguments, "calendar_id"),
                calendarName: MCPJSON.string(arguments, "calendar_name")
            )
        case "create_event":
            return try service.createEvent(createDraft(from: arguments))
        case "update_event":
            return try service.updateEvent(updateDraft(from: arguments))
        case "move_event":
            guard let eventID = MCPJSON.string(arguments, "event_id"), !eventID.isEmpty else {
                throw CalendarError.invalidInput("event_id is required.")
            }
            guard let newStart = MCPJSON.string(arguments, "new_start"), !newStart.isEmpty else {
                throw CalendarError.invalidInput("new_start is required.")
            }
            return try service.moveEvent(
                id: eventID,
                occurrenceStart: MCPJSON.string(arguments, "occurrence_start"),
                newStart: newStart,
                newEnd: MCPJSON.string(arguments, "new_end"),
                span: mutationSpan(from: arguments)
            )
        case "delete_event":
            guard let eventID = MCPJSON.string(arguments, "event_id"), !eventID.isEmpty else {
                throw CalendarError.invalidInput("event_id is required.")
            }
            try service.deleteEvent(
                id: eventID,
                occurrenceStart: MCPJSON.string(arguments, "occurrence_start"),
                span: mutationSpan(from: arguments)
            )
            return CalendarDeleteResult(deleted: true, eventId: eventID)
        default:
            throw CalendarError.invalidInput("Unknown tool: \(name)")
        }
    }

    private static func eventListQuery(
        _ arguments: [String: Any],
        context: MCPToolContext,
        requireQuery: Bool
    ) throws -> EventListQuery {
        let query = MCPJSON.string(arguments, "query")
        if requireQuery {
            guard let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CalendarError.invalidInput("query is required.")
            }
        }
        return EventListQuery(
            start: MCPJSON.string(arguments, "start"),
            end: MCPJSON.string(arguments, "end"),
            calendarID: MCPJSON.string(arguments, "calendar_id"),
            calendarName: MCPJSON.string(arguments, "calendar_name"),
            query: query,
            limit: MCPJSON.int(arguments, "limit"),
            lookAheadDays: context.calendarLookAheadDays
        )
    }

    private static func createDraft(from arguments: [String: Any]) throws -> CreateEventDraft {
        guard let title = MCPJSON.string(arguments, "title")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            throw CalendarError.invalidInput("title is required.")
        }
        guard let start = MCPJSON.string(arguments, "start"), !start.isEmpty else {
            throw CalendarError.invalidInput("start is required.")
        }
        guard let end = MCPJSON.string(arguments, "end"), !end.isEmpty else {
            throw CalendarError.invalidInput("end is required.")
        }
        return CreateEventDraft(
            title: title,
            start: start,
            end: end,
            isAllDay: MCPJSON.bool(arguments, "is_all_day"),
            location: MCPJSON.string(arguments, "location"),
            structuredLocation: structuredLocation(from: arguments),
            notes: MCPJSON.string(arguments, "notes"),
            url: MCPJSON.string(arguments, "url"),
            calendarID: MCPJSON.string(arguments, "calendar_id"),
            calendarName: MCPJSON.string(arguments, "calendar_name"),
            timeZone: MCPJSON.string(arguments, "time_zone"),
            availability: MCPJSON.string(arguments, "availability"),
            alarmsMinutesBefore: MCPJSON.intArray(arguments, "alarms_minutes_before"),
            recurrence: try recurrence(from: arguments)
        )
    }

    private static func updateDraft(from arguments: [String: Any]) throws -> UpdateEventDraft {
        guard let eventID = MCPJSON.string(arguments, "event_id"), !eventID.isEmpty else {
            throw CalendarError.invalidInput("event_id is required.")
        }
        return UpdateEventDraft(
            eventID: eventID,
            occurrenceStart: MCPJSON.string(arguments, "occurrence_start"),
            title: MCPJSON.string(arguments, "title"),
            start: MCPJSON.string(arguments, "start"),
            end: MCPJSON.string(arguments, "end"),
            isAllDay: MCPJSON.bool(arguments, "is_all_day"),
            location: MCPJSON.string(arguments, "location"),
            structuredLocation: structuredLocation(from: arguments),
            notes: MCPJSON.string(arguments, "notes"),
            url: MCPJSON.string(arguments, "url"),
            calendarID: MCPJSON.string(arguments, "calendar_id"),
            calendarName: MCPJSON.string(arguments, "calendar_name"),
            timeZone: MCPJSON.string(arguments, "time_zone"),
            availability: MCPJSON.string(arguments, "availability"),
            alarmsMinutesBefore: MCPJSON.intArray(arguments, "alarms_minutes_before"),
            recurrence: try recurrence(from: arguments),
            span: mutationSpan(from: arguments)
        )
    }

    private static func mutationSpan(from arguments: [String: Any]) -> EventMutationSpan {
        switch MCPJSON.string(arguments, "span") {
        case "future_events", "futureEvents", "all_future":
            return .futureEvents
        default:
            if MCPJSON.bool(arguments, "delete_future_events") == true
                || MCPJSON.bool(arguments, "apply_to_future_events") == true {
                return .futureEvents
            }
            return .thisEvent
        }
    }

    private static func structuredLocation(from arguments: [String: Any]) -> StructuredLocationInfo? {
        guard let object = MCPJSON.dictionary(arguments, "structured_location") else { return nil }
        return StructuredLocationInfo(
            title: MCPJSON.string(object, "title"),
            latitude: (object["latitude"] as? Double) ?? (object["latitude"] as? Int).map(Double.init),
            longitude: (object["longitude"] as? Double) ?? (object["longitude"] as? Int).map(Double.init),
            radius: (object["radius"] as? Double) ?? (object["radius"] as? Int).map(Double.init)
        )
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

nonisolated private let calendarFilterProperties: [String: Any] = [
    "calendar_id": stringProp("Optional calendar identifier."),
    "calendar_name": stringProp("Optional calendar title."),
]

nonisolated private let eventWriteProperties: [String: Any] = [
    "is_all_day": boolProp("Whether the event is all-day."),
    "location": stringProp("Location text."),
    "structured_location": [
        "type": "object",
        "description": "Optional coordinates for the location.",
        "properties": [
            "title": stringProp("Place name."),
            "latitude": ["type": "number", "description": "Latitude."],
            "longitude": ["type": "number", "description": "Longitude."],
            "radius": ["type": "number", "description": "Geofence radius in meters."],
        ],
    ],
    "notes": stringProp("Notes or description."),
    "url": stringProp("URL associated with the event."),
    "calendar_id": stringProp("Target calendar identifier. Uses the default calendar if omitted."),
    "calendar_name": stringProp("Target calendar title. Prefer calendar_id when names collide."),
    "time_zone": stringProp("IANA time zone identifier, for example Europe/London."),
    "availability": enumProp(["busy", "free", "tentative", "unavailable"], "Free/busy availability."),
    "alarms_minutes_before": [
        "type": "array",
        "items": ["type": "integer"],
        "description": "Alert offsets in minutes before the start, for example [15, 60].",
    ],
    "recurrence": [
        "type": "object",
        "description": "Repeating rule. Frequency is required.",
        "properties": [
            "frequency": enumProp(["daily", "weekly", "monthly", "yearly"], "How often the event repeats."),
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

nonisolated func stringProp(_ description: String) -> [String: Any] {
    ["type": "string", "description": description]
}

nonisolated func boolProp(_ description: String) -> [String: Any] {
    ["type": "boolean", "description": description]
}

nonisolated func intProp(_ description: String) -> [String: Any] {
    ["type": "integer", "description": description]
}

nonisolated func enumProp(_ values: [String], _ description: String) -> [String: Any] {
    ["type": "string", "enum": values, "description": description]
}
