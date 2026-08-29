//
//  ReminderModels.swift
//  Ecosystem MCP
//

import EventKit
import Foundation

nonisolated struct ReminderRecord: Codable, Sendable, Equatable {
    var id: String
    var listId: String
    var listName: String
    var title: String
    var notes: String?
    var url: String?
    var location: String?
    var due: String?
    var start: String?
    var isAllDay: Bool
    var timeZone: String?
    var isCompleted: Bool
    var completionDate: String?
    var isOverdue: Bool
    var priority: Int
    var priorityLabel: String
    var hasRecurrence: Bool
    var recurrence: RecurrenceInfo?
    var alarmsMinutesBefore: [Int]
    var createdAt: String?
    var lastModifiedAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case listId = "list_id"
        case listName = "list_name"
        case title
        case notes
        case url
        case location
        case due
        case start
        case isAllDay = "is_all_day"
        case timeZone = "time_zone"
        case isCompleted = "is_completed"
        case completionDate = "completion_date"
        case isOverdue = "is_overdue"
        case priority
        case priorityLabel = "priority_label"
        case hasRecurrence = "has_recurrence"
        case recurrence
        case alarmsMinutesBefore = "alarms_minutes_before"
        case createdAt = "created_at"
        case lastModifiedAt = "last_modified_at"
    }
}

nonisolated struct ReminderSnapshot: Sendable {
    var record: ReminderRecord
    var dueDate: Date?
    var completionDate: Date?
}

nonisolated struct ReminderListQuery: Sendable {
    var listID: String?
    var listName: String?
    var filter: ReminderCompletionFilter
    var start: String?
    var end: String?
    var query: String?
    var limit: Int?
}

nonisolated enum ReminderCompletionFilter: String, Sendable {
    case all
    case incomplete
    case completed
    case overdue
}

nonisolated struct CreateReminderDraft: Sendable {
    var title: String
    var notes: String?
    var url: String?
    var location: String?
    var dueDate: String?
    var startDate: String?
    var isAllDay: Bool?
    var listID: String?
    var listName: String?
    var timeZone: String?
    var priority: Int?
    var alarmsMinutesBefore: [Int]?
    var recurrence: RecurrenceInput?
}

nonisolated struct UpdateReminderDraft: Sendable {
    var reminderID: String
    var title: String?
    var notes: String?
    var url: String?
    var location: String?
    var dueDate: String?
    var startDate: String?
    var clearDueDate: Bool
    var clearStartDate: Bool
    var isAllDay: Bool?
    var isCompleted: Bool?
    var listID: String?
    var listName: String?
    var timeZone: String?
    var priority: Int?
    var alarmsMinutesBefore: [Int]?
    var recurrence: RecurrenceInput?
}

nonisolated struct ReminderDeleteResult: Encodable, Sendable {
    var deleted: Bool
    var reminderId: String

    enum CodingKeys: String, CodingKey {
        case deleted
        case reminderId = "reminder_id"
    }
}

nonisolated struct BatchCompleteResult: Encodable, Sendable {
    var completed: Int
    var reminders: [ReminderRecord]
}

nonisolated enum ReminderPriority {
    static func label(for value: Int) -> String {
        switch value {
        case 0:
            return "none"
        case 1...4:
            return "high"
        case 5:
            return "medium"
        case 6...9:
            return "low"
        default:
            return "none"
        }
    }

    static func parse(from arguments: [String: Any]) throws -> Int? {
        if let value = MCPJSON.int(arguments, "priority") {
            return try validate(value)
        }
        guard let raw = MCPJSON.string(arguments, "priority")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        switch raw.lowercased() {
        case "none":
            return 0
        case "high":
            return 1
        case "medium":
            return 5
        case "low":
            return 9
        default:
            guard let value = Int(raw) else {
                throw CalendarError.invalidInput(
                    "Invalid priority '\(raw)'. Use 0-9, or none, high, medium, or low."
                )
            }
            return try validate(value)
        }
    }

    static func validate(_ value: Int) throws -> Int {
        guard (0...9).contains(value) else {
            throw CalendarError.invalidInput(
                "priority must be 0-9, or none, high, medium, or low."
            )
        }
        return value
    }
}

nonisolated enum ReminderDateComponents {
    static func make(from parsed: ParsedCalendarDate, timeZone: TimeZone, isAllDay: Bool) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var components: DateComponents
        if isAllDay || parsed.isDateOnly {
            components = calendar.dateComponents([.year, .month, .day], from: parsed.date)
        } else {
            components = calendar.dateComponents(
                [.year, .month, .day, .hour, .minute, .second],
                from: parsed.date
            )
        }
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = timeZone
        return components
    }

    static func date(from components: DateComponents?) -> Date? {
        guard let components else { return nil }
        var calendar = components.calendar ?? Calendar(identifier: .gregorian)
        if calendar.identifier != .gregorian {
            calendar = Calendar(identifier: .gregorian)
        }
        if let timeZone = components.timeZone {
            calendar.timeZone = timeZone
        }
        return calendar.date(from: components)
    }

    static func format(_ components: DateComponents?) -> String? {
        guard let components, let date = date(from: components) else { return nil }
        let timeZone = components.timeZone ?? .current
        if components.hour == nil {
            return CalendarDateParsing.formatDateOnly(date, timeZone: timeZone)
        }
        return CalendarDateParsing.format(date, timeZone: timeZone)
    }

    static func timeZoneIdentifier(from components: DateComponents?) -> String? {
        components?.timeZone?.identifier
    }
}

nonisolated enum ReminderRecordMapping {
    static func snapshot(from reminder: EKReminder) -> ReminderSnapshot {
        let dueComponents = reminder.dueDateComponents
        let startComponents = reminder.startDateComponents
        let dueDate = ReminderDateComponents.date(from: dueComponents)
        let timeZone = dueComponents?.timeZone ?? reminder.timeZone ?? .current
        let isAllDay = dueComponents != nil && dueComponents?.hour == nil
        let isCompleted = reminder.isCompleted
        let isOverdue: Bool
        if isCompleted || dueDate == nil {
            isOverdue = false
        } else if isAllDay, let dueDate {
            isOverdue = dueDate < Calendar.current.startOfDay(for: Date())
        } else if let dueDate {
            isOverdue = dueDate < Date()
        } else {
            isOverdue = false
        }

        let record = ReminderRecord(
            id: reminder.calendarItemIdentifier,
            listId: reminder.calendar.calendarIdentifier,
            listName: reminder.calendar.title,
            title: reminder.title ?? "Untitled",
            notes: reminder.notes,
            url: reminder.url?.absoluteString,
            location: reminder.location,
            due: ReminderDateComponents.format(dueComponents),
            start: ReminderDateComponents.format(startComponents),
            isAllDay: isAllDay,
            timeZone: ReminderDateComponents.timeZoneIdentifier(from: dueComponents)
                ?? reminder.timeZone?.identifier,
            isCompleted: isCompleted,
            completionDate: reminder.completionDate.map {
                CalendarDateParsing.format($0, timeZone: timeZone)
            },
            isOverdue: isOverdue,
            priority: reminder.priority,
            priorityLabel: ReminderPriority.label(for: reminder.priority),
            hasRecurrence: reminder.hasRecurrenceRules,
            recurrence: reminder.recurrenceRules?.first.map(CalendarRecurrence.info(from:)),
            alarmsMinutesBefore: (reminder.alarms ?? []).compactMap { alarm in
                guard alarm.relativeOffset <= 0 else { return nil }
                return Int((-alarm.relativeOffset / 60).rounded())
            },
            createdAt: reminder.creationDate.map { CalendarDateParsing.format($0, timeZone: timeZone) },
            lastModifiedAt: reminder.lastModifiedDate.map {
                CalendarDateParsing.format($0, timeZone: timeZone)
            }
        )
        return ReminderSnapshot(
            record: record,
            dueDate: dueDate,
            completionDate: reminder.completionDate
        )
    }

    static func record(from reminder: EKReminder) -> ReminderRecord {
        snapshot(from: reminder).record
    }
}
