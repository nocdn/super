//
//  CalendarService.swift
//  Ecosystem MCP
//

import EventKit
import Foundation

nonisolated struct CalendarListQuery: Sendable {
    var includeReadOnly: Bool
}

nonisolated struct EventListQuery: Sendable {
    var start: String?
    var end: String?
    var calendarID: String?
    var calendarName: String?
    var query: String?
    var limit: Int?
    var lookAheadDays: Int
}

nonisolated struct CreateEventDraft: Sendable {
    var title: String
    var start: String
    var end: String
    var isAllDay: Bool?
    var location: String?
    var structuredLocation: StructuredLocationInfo?
    var notes: String?
    var url: String?
    var calendarID: String?
    var calendarName: String?
    var timeZone: String?
    var availability: String?
    var alarmsMinutesBefore: [Int]?
    var recurrence: RecurrenceInput?
}

nonisolated struct UpdateEventDraft: Sendable {
    var eventID: String
    var occurrenceStart: String?
    var title: String?
    var start: String?
    var end: String?
    var isAllDay: Bool?
    var location: String?
    var structuredLocation: StructuredLocationInfo?
    var notes: String?
    var url: String?
    var calendarID: String?
    var calendarName: String?
    var timeZone: String?
    var availability: String?
    var alarmsMinutesBefore: [Int]?
    var recurrence: RecurrenceInput?
    var span: EventMutationSpan
}

nonisolated enum EventMutationSpan: String, Sendable {
    case thisEvent = "this_event"
    case futureEvents = "future_events"
}

@MainActor
final class CalendarService {
    static let shared = CalendarService()

    private let store: EKEventStore
    private let maximumRangeDays = 366 * 4
    private let defaultLimit = 100
    private let maximumLimit = 500

    init(store: EKEventStore) {
        self.store = store
    }

    convenience init() {
        self.init(store: EventStoreService.store)
    }

    func listCalendars(includeReadOnly: Bool = true) throws -> [CalendarInfo] {
        try requireFullAccess()
        let defaultID = store.defaultCalendarForNewEvents?.calendarIdentifier
        return store.calendars(for: .event)
            .filter { includeReadOnly || $0.allowsContentModifications }
            .map {
                CalendarRecordMapping.calendarInfo(
                    from: $0,
                    isDefault: $0.calendarIdentifier == defaultID,
                    entity: "event"
                )
            }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    func listEvents(_ query: EventListQuery) throws -> [CalendarEventRecord] {
        try requireFullAccess()
        let range = try dateRange(start: query.start, end: query.end, lookAheadDays: query.lookAheadDays)
        let calendars = try optionalCalendars(id: query.calendarID, name: query.calendarName)
        let predicate = store.predicateForEvents(
            withStart: range.start,
            end: range.end,
            calendars: calendars
        )
        var events = store.events(matching: predicate)
            .sorted { $0.compareStartDate(with: $1) == .orderedAscending }

        if let queryText = query.query?.trimmingCharacters(in: .whitespacesAndNewlines),
           !queryText.isEmpty {
            let terms = queryText.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
            events = events.filter { event in
                let haystack = [event.title, event.location, event.notes, event.url?.absoluteString]
                    .compactMap { $0?.lowercased() }
                    .joined(separator: "\n")
                return terms.allSatisfy { haystack.contains($0) }
            }
        }

        return Array(events.prefix(clampedLimit(query.limit))).map(CalendarRecordMapping.eventRecord(from:))
    }

    func upcomingEvents(count: Int?, calendarID: String?, calendarName: String?) throws -> [CalendarEventRecord] {
        try listEvents(
            EventListQuery(
                start: CalendarDateParsing.format(Date()),
                end: nil,
                calendarID: calendarID,
                calendarName: calendarName,
                query: nil,
                limit: count ?? 10,
                lookAheadDays: 365
            )
        )
    }

    func eventsRelative(daysFromNow: Int, calendarID: String?, calendarName: String?) throws -> [CalendarEventRecord] {
        let calendar = Calendar.current
        guard let target = calendar.date(byAdding: .day, value: daysFromNow, to: Date()) else {
            throw CalendarError.operationFailed("Could not compute the requested day.")
        }
        let start = calendar.startOfDay(for: target)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else {
            throw CalendarError.operationFailed("Could not compute the requested day.")
        }
        return try listEvents(
            EventListQuery(
                start: CalendarDateParsing.format(start),
                end: CalendarDateParsing.format(end),
                calendarID: calendarID,
                calendarName: calendarName,
                query: nil,
                limit: maximumLimit,
                lookAheadDays: 1
            )
        )
    }

    func getEvent(id: String, occurrenceStart: String?) throws -> CalendarEventRecord {
        try requireFullAccess()
        return CalendarRecordMapping.eventRecord(from: try resolveEvent(id: id, occurrenceStart: occurrenceStart))
    }

    func createEvent(_ draft: CreateEventDraft) throws -> CalendarEventRecord {
        try requireFullAccess()
        let event = EKEvent(eventStore: store)
        event.title = draft.title
        event.calendar = try writableCalendar(id: draft.calendarID, name: draft.calendarName)
        try applySchedule(
            to: event,
            start: draft.start,
            end: draft.end,
            isAllDay: draft.isAllDay ?? false,
            timeZoneIdentifier: draft.timeZone
        )
        event.location = draft.location
        if let structured = draft.structuredLocation {
            event.structuredLocation = CalendarRecordMapping.structuredLocation(from: structured)
        }
        event.notes = draft.notes
        if let urlString = draft.url, !urlString.isEmpty {
            event.url = URL(string: urlString)
        }
        if let availability = draft.availability {
            event.availability = try Self.availability(from: availability)
        }
        applyAlarms(draft.alarmsMinutesBefore, to: event)
        if let recurrence = draft.recurrence {
            event.addRecurrenceRule(try CalendarRecurrence.rule(from: recurrence))
        }
        try store.save(event, span: .thisEvent, commit: true)
        return CalendarRecordMapping.eventRecord(from: event)
    }

    func updateEvent(_ draft: UpdateEventDraft) throws -> CalendarEventRecord {
        try requireFullAccess()
        let event = try resolveEvent(id: draft.eventID, occurrenceStart: draft.occurrenceStart)
        try requireWritable(event.calendar)

        if let title = draft.title {
            event.title = title
        }
        if draft.start != nil || draft.end != nil || draft.isAllDay != nil || draft.timeZone != nil {
            try applySchedule(
                to: event,
                start: draft.start ?? CalendarDateParsing.format(event.startDate),
                end: draft.end ?? CalendarDateParsing.format(event.endDate),
                isAllDay: draft.isAllDay ?? event.isAllDay,
                timeZoneIdentifier: draft.timeZone ?? event.timeZone?.identifier,
                replacingExisting: true
            )
        }
        if let location = draft.location {
            event.location = location
        }
        if let structured = draft.structuredLocation {
            event.structuredLocation = CalendarRecordMapping.structuredLocation(from: structured)
        }
        if let notes = draft.notes {
            event.notes = notes
        }
        if let urlString = draft.url {
            event.url = urlString.isEmpty ? nil : URL(string: urlString)
        }
        if draft.calendarID != nil || draft.calendarName != nil {
            event.calendar = try writableCalendar(id: draft.calendarID, name: draft.calendarName)
        }
        if let availability = draft.availability {
            event.availability = try Self.availability(from: availability)
        }
        if let alarms = draft.alarmsMinutesBefore {
            replaceAlarms(alarms, on: event)
        }
        if let recurrence = draft.recurrence {
            event.recurrenceRules?.forEach { event.removeRecurrenceRule($0) }
            event.addRecurrenceRule(try CalendarRecurrence.rule(from: recurrence))
        }

        try store.save(event, span: draft.span.ekSpan, commit: true)
        return CalendarRecordMapping.eventRecord(from: event)
    }

    func deleteEvent(id: String, occurrenceStart: String?, span: EventMutationSpan) throws {
        try requireFullAccess()
        let event = try resolveEvent(id: id, occurrenceStart: occurrenceStart)
        try requireWritable(event.calendar)
        try store.remove(event, span: span.ekSpan, commit: true)
    }

    func moveEvent(
        id: String,
        occurrenceStart: String?,
        newStart: String,
        newEnd: String?,
        span: EventMutationSpan
    ) throws -> CalendarEventRecord {
        try requireFullAccess()
        let event = try resolveEvent(id: id, occurrenceStart: occurrenceStart)
        try requireWritable(event.calendar)
        let parsedStart = try CalendarDateParsing.require(newStart, label: "new_start")
        let duration = event.endDate.timeIntervalSince(event.startDate)
        event.startDate = parsedStart.date
        if let newEnd {
            event.endDate = try CalendarDateParsing.require(newEnd, label: "new_end").date
        } else {
            event.endDate = parsedStart.date.addingTimeInterval(duration)
        }
        try store.save(event, span: span.ekSpan, commit: true)
        return CalendarRecordMapping.eventRecord(from: event)
    }

    private func requireFullAccess() throws {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            return
        case .writeOnly:
            throw CalendarError.permissionRequired(
                "Calendar is write-only. Grant Full Access in Settings so events can be searched and read."
            )
        case .notDetermined:
            throw CalendarError.permissionRequired(
                "Calendar access has not been granted. Open Ecosystem MCP Settings and request Calendar access."
            )
        case .denied, .restricted:
            throw CalendarError.accessDenied(
                "Calendar access is denied. Enable it in System Settings > Privacy & Security > Calendars."
            )
        @unknown default:
            throw CalendarError.accessDenied("Calendar access is unavailable.")
        }
    }

    private func resolveEvent(id: String, occurrenceStart: String?) throws -> EKEvent {
        if let occurrenceStart {
            let occurrence = try CalendarDateParsing.require(occurrenceStart, label: "occurrence_start").date
            let calendar = Calendar.current
            let windowStart = calendar.date(byAdding: .day, value: -1, to: occurrence) ?? occurrence
            let windowEnd = calendar.date(byAdding: .day, value: 1, to: occurrence) ?? occurrence
            let predicate = store.predicateForEvents(withStart: windowStart, end: windowEnd, calendars: nil)
            if let match = store.events(matching: predicate).first(where: { event in
                let identifier = event.eventIdentifier ?? event.calendarItemIdentifier
                return identifier == id && abs(event.startDate.timeIntervalSince(occurrence)) < 2
            }) {
                return match
            }
        }

        if let event = store.event(withIdentifier: id) {
            return event
        }
        if let event = store.calendarItem(withIdentifier: id) as? EKEvent {
            return event
        }
        throw CalendarError.notFound("Event '\(id)' was not found.")
    }

    private func optionalCalendars(id: String?, name: String?) throws -> [EKCalendar]? {
        if id == nil && name == nil {
            return nil
        }
        return [try resolveCalendar(id: id, name: name)]
    }

    private func writableCalendar(id: String?, name: String?) throws -> EKCalendar {
        if id == nil && name == nil {
            guard let calendar = store.defaultCalendarForNewEvents else {
                throw CalendarError.invalidInput(
                    "No default calendar is configured. Pass calendar_id or calendar_name."
                )
            }
            try requireWritable(calendar)
            return calendar
        }
        let calendar = try resolveCalendar(id: id, name: name)
        try requireWritable(calendar)
        return calendar
    }

    private func resolveCalendar(id: String?, name: String?) throws -> EKCalendar {
        let calendars = store.calendars(for: .event)
        if let id, !id.isEmpty {
            guard let calendar = calendars.first(where: { $0.calendarIdentifier == id }) else {
                throw CalendarError.notFound("Calendar id '\(id)' was not found.")
            }
            return calendar
        }
        guard let name, !name.isEmpty else {
            throw CalendarError.invalidInput("Pass calendar_id or calendar_name.")
        }
        let matches = calendars.filter { $0.title.caseInsensitiveCompare(name) == .orderedSame }
        guard let calendar = matches.first else {
            throw CalendarError.notFound("Calendar named '\(name)' was not found.")
        }
        if matches.count > 1 {
            let ids = matches.map(\.calendarIdentifier).joined(separator: ", ")
            throw CalendarError.invalidInput(
                "Multiple calendars are named '\(name)'. Use calendar_id instead. Matching ids: \(ids)."
            )
        }
        return calendar
    }

    private func requireWritable(_ calendar: EKCalendar) throws {
        guard calendar.allowsContentModifications else {
            throw CalendarError.operationFailed(
                "Calendar '\(calendar.title)' does not allow changes."
            )
        }
    }

    private func applySchedule(
        to event: EKEvent,
        start: String,
        end: String,
        isAllDay: Bool,
        timeZoneIdentifier: String?,
        replacingExisting: Bool = false
    ) throws {
        let parsedStart = try CalendarDateParsing.require(start, label: "start")
        let parsedEnd = try CalendarDateParsing.require(end, label: "end")
        let timeZone: TimeZone
        if let timeZoneIdentifier {
            guard let resolved = TimeZone(identifier: timeZoneIdentifier) else {
                throw CalendarError.invalidInput("Unknown time zone '\(timeZoneIdentifier)'.")
            }
            timeZone = resolved
        } else {
            timeZone = event.timeZone ?? .current
        }
        event.timeZone = isAllDay ? nil : timeZone

        if isAllDay || (parsedStart.isDateOnly && parsedEnd.isDateOnly) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let startDay = calendar.startOfDay(for: parsedStart.date)
            var endDay = calendar.startOfDay(for: parsedEnd.date)
            if parsedEnd.isDateOnly || !replacingExisting {
                // Date-only all-day ranges are inclusive; EventKit stores an exclusive end.
                endDay = calendar.date(byAdding: .day, value: 1, to: endDay) ?? endDay
            }
            if endDay <= startDay {
                endDay = calendar.date(byAdding: .day, value: 1, to: startDay) ?? startDay
            }
            event.isAllDay = true
            event.startDate = startDay
            event.endDate = endDay
            return
        }

        guard parsedEnd.date > parsedStart.date else {
            throw CalendarError.invalidInput("end must be after start.")
        }
        event.isAllDay = false
        event.startDate = parsedStart.date
        event.endDate = parsedEnd.date
    }

    private func applyAlarms(_ minutes: [Int]?, to item: EKCalendarItem) {
        minutes?.forEach { item.addAlarm(EKAlarm(relativeOffset: TimeInterval(-$0 * 60))) }
    }

    private func replaceAlarms(_ minutes: [Int], on item: EKCalendarItem) {
        item.alarms?.forEach { item.removeAlarm($0) }
        applyAlarms(minutes, to: item)
    }

    private func dateRange(start: String?, end: String?, lookAheadDays: Int) throws -> (start: Date, end: Date) {
        let now = Date()
        let resolvedStart = try start.map {
            try CalendarDateParsing.require($0, label: "start").date
        } ?? now
        let resolvedEnd: Date
        if let end {
            resolvedEnd = try CalendarDateParsing.require(end, label: "end").date
        } else {
            resolvedEnd = Calendar.current.date(byAdding: .day, value: lookAheadDays, to: resolvedStart) ?? resolvedStart
        }
        guard resolvedEnd > resolvedStart else {
            throw CalendarError.invalidInput("end must be after start.")
        }
        let days = Calendar.current.dateComponents([.day], from: resolvedStart, to: resolvedEnd).day ?? 0
        if days > maximumRangeDays {
            throw CalendarError.invalidInput(
                "EventKit only searches spans of about four years. Narrow the date range."
            )
        }
        return (resolvedStart, resolvedEnd)
    }

    private func clampedLimit(_ limit: Int?) -> Int {
        min(max(limit ?? defaultLimit, 1), maximumLimit)
    }

    private static func availability(from value: String) throws -> EKEventAvailability {
        switch value.lowercased() {
        case "busy": return .busy
        case "free": return .free
        case "tentative": return .tentative
        case "unavailable": return .unavailable
        default:
            throw CalendarError.invalidInput(
                "Invalid availability '\(value)'. Use busy, free, tentative, or unavailable."
            )
        }
    }
}

private extension EventMutationSpan {
    var ekSpan: EKSpan {
        switch self {
        case .thisEvent: return .thisEvent
        case .futureEvents: return .futureEvents
        }
    }
}
