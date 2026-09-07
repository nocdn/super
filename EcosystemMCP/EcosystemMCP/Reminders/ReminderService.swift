//
//  ReminderService.swift
//  Ecosystem MCP
//

import EventKit
import Foundation

@MainActor
final class ReminderService {
    static let shared = ReminderService()

    private let store: EKEventStore
    private let defaultLimit = 100
    private let maximumLimit = 500
    private let maximumBatch = 100

    init(store: EKEventStore) {
        self.store = store
    }

    convenience init() {
        self.init(store: EventStoreService.store)
    }

    func listLists(includeReadOnly: Bool = true) throws -> [CalendarInfo] {
        try requireFullAccess()
        let defaultID = store.defaultCalendarForNewReminders()?.calendarIdentifier
        return store.calendars(for: .reminder)
            .filter { includeReadOnly || $0.allowsContentModifications }
            .map {
                CalendarRecordMapping.calendarInfo(
                    from: $0,
                    isDefault: $0.calendarIdentifier == defaultID,
                    entity: "reminder"
                )
            }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    func listReminders(_ query: ReminderListQuery) async throws -> [ReminderRecord] {
        try requireFullAccess()
        let calendars = try optionalLists(id: query.listID, name: query.listName)
        let range = try dateRange(start: query.start, end: query.end)
        let predicate = try fetchPredicate(
            filter: query.filter,
            range: range,
            calendars: calendars
        )
        var snapshots = try await fetchSnapshots(matching: predicate)
        if query.filter == .all, let range {
            snapshots = snapshots.filter { snapshot in
                guard let dueDate = snapshot.dueDate else { return false }
                return dueDate >= range.start && dueDate < range.end
            }
        }
        return applyQuery(snapshots, query: query.query, limit: query.limit)
    }

    func searchReminders(_ query: ReminderListQuery) async throws -> [ReminderRecord] {
        guard let text = query.query?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            throw CalendarError.invalidInput("query is required.")
        }
        return try await listReminders(query)
    }

    func overdueReminders(listID: String?, listName: String?, limit: Int?) async throws -> [ReminderRecord] {
        try await listReminders(
            ReminderListQuery(
                listID: listID,
                listName: listName,
                filter: .overdue,
                start: nil,
                end: nil,
                query: nil,
                limit: limit
            )
        )
    }

    func getReminder(id: String) throws -> ReminderRecord {
        try requireFullAccess()
        return ReminderRecordMapping.record(from: try resolveReminder(id: id))
    }

    func createReminder(_ draft: CreateReminderDraft) throws -> ReminderRecord {
        try requireFullAccess()
        let reminder = EKReminder(eventStore: store)
        reminder.title = draft.title
        reminder.calendar = try writableList(id: draft.listID, name: draft.listName)
        reminder.notes = draft.notes
        reminder.location = draft.location
        if let urlString = draft.url, !urlString.isEmpty {
            reminder.url = URL(string: urlString)
        }
        if let priority = draft.priority {
            reminder.priority = priority
        }
        let timeZone = try resolveTimeZone(draft.timeZone, existing: nil)
        try applyDueDate(
            draft.dueDate,
            isAllDay: draft.isAllDay,
            timeZone: timeZone,
            to: reminder,
            addDefaultAlarm: draft.alarmsMinutesBefore == nil
        )
        if let startDate = draft.startDate {
            reminder.startDateComponents = try dateComponents(
                from: startDate,
                label: "start_date",
                isAllDay: draft.isAllDay,
                timeZone: timeZone
            )
        }
        applyAlarms(draft.alarmsMinutesBefore, to: reminder)
        if let recurrence = draft.recurrence {
            reminder.addRecurrenceRule(try CalendarRecurrence.rule(from: recurrence))
        }
        try store.save(reminder, commit: true)
        return ReminderRecordMapping.record(from: reminder)
    }

    func updateReminder(_ draft: UpdateReminderDraft) throws -> ReminderRecord {
        try requireFullAccess()
        let reminder = try resolveReminder(id: draft.reminderID)
        try requireWritable(reminder.calendar)

        if let title = draft.title {
            reminder.title = title
        }
        if let notes = draft.notes {
            reminder.notes = notes
        }
        if let location = draft.location {
            reminder.location = location
        }
        if let urlString = draft.url {
            reminder.url = urlString.isEmpty ? nil : URL(string: urlString)
        }
        if draft.listID != nil || draft.listName != nil {
            reminder.calendar = try writableList(id: draft.listID, name: draft.listName)
        }
        if let priority = draft.priority {
            reminder.priority = priority
        }
        if let isCompleted = draft.isCompleted {
            reminder.isCompleted = isCompleted
        }

        let timeZone = try resolveTimeZone(
            draft.timeZone,
            existing: reminder.dueDateComponents?.timeZone ?? reminder.timeZone
        )
        if draft.clearDueDate {
            reminder.dueDateComponents = nil
        } else if draft.dueDate != nil || draft.isAllDay != nil || draft.timeZone != nil {
            let due = draft.dueDate ?? ReminderDateComponents.format(reminder.dueDateComponents)
            if let due {
                try applyDueDate(
                    due,
                    isAllDay: draft.isAllDay,
                    timeZone: timeZone,
                    to: reminder,
                    addDefaultAlarm: false
                )
            }
        }
        if draft.clearStartDate {
            reminder.startDateComponents = nil
        } else if let startDate = draft.startDate {
            reminder.startDateComponents = try dateComponents(
                from: startDate,
                label: "start_date",
                isAllDay: draft.isAllDay,
                timeZone: timeZone
            )
        }
        if let alarms = draft.alarmsMinutesBefore {
            replaceAlarms(alarms, on: reminder)
        }
        if let recurrence = draft.recurrence {
            reminder.recurrenceRules?.forEach { reminder.removeRecurrenceRule($0) }
            reminder.addRecurrenceRule(try CalendarRecurrence.rule(from: recurrence))
        }

        try store.save(reminder, commit: true)
        return ReminderRecordMapping.record(from: reminder)
    }

    func completeReminder(id: String, completed: Bool) throws -> ReminderRecord {
        try requireFullAccess()
        let reminder = try resolveReminder(id: id)
        try requireWritable(reminder.calendar)
        reminder.isCompleted = completed
        try store.save(reminder, commit: true)
        return ReminderRecordMapping.record(from: reminder)
    }

    func completeReminders(ids: [String]) throws -> BatchCompleteResult {
        try requireFullAccess()
        var seen = Set<String>()
        let uniqueIDs = ids.compactMap { id -> String? in
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
        guard !uniqueIDs.isEmpty else {
            throw CalendarError.invalidInput("reminder_ids is required.")
        }
        if uniqueIDs.count > maximumBatch {
            throw CalendarError.invalidInput(
                "Complete at most \(maximumBatch) reminders at once."
            )
        }
        let reminders = try uniqueIDs.map { try resolveReminder(id: $0) }
        for reminder in reminders {
            try requireWritable(reminder.calendar)
        }
        do {
            for reminder in reminders {
                reminder.isCompleted = true
                try store.save(reminder, commit: false)
            }
            try store.commit()
        } catch {
            store.reset()
            throw CalendarError.operationFailed(
                "Could not complete reminders: \(error.localizedDescription)"
            )
        }
        return BatchCompleteResult(
            completed: reminders.count,
            reminders: reminders.map(ReminderRecordMapping.record(from:))
        )
    }

    func deleteReminder(id: String) throws {
        try requireFullAccess()
        let reminder = try resolveReminder(id: id)
        try requireWritable(reminder.calendar)
        try store.remove(reminder, commit: true)
    }

    private func requireFullAccess() throws {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess:
            return
        case .writeOnly:
            throw CalendarError.permissionRequired(
                "Reminders is write-only. Grant Full Access in Settings so reminders can be searched and read."
            )
        case .notDetermined:
            throw CalendarError.permissionRequired(
                "Reminders access has not been granted. Open Ecosystem MCP Settings and request Reminders access."
            )
        case .denied, .restricted:
            throw CalendarError.accessDenied(
                "Reminders access is denied. Enable it in System Settings > Privacy & Security > Reminders."
            )
        @unknown default:
            throw CalendarError.accessDenied("Reminders access is unavailable.")
        }
    }

    /// EventKit's reminder fetch is asynchronous. Waiting on that completion from
    /// the main actor deadlocks because the fetch still needs the main run loop.
    /// Hop off the main actor, then map `EKReminder` to sendable records in the
    /// completion — do not send EventKit objects across isolation.
    private func fetchSnapshots(matching predicate: NSPredicate) async throws -> [ReminderSnapshot] {
        nonisolated(unsafe) let store = store
        nonisolated(unsafe) let predicate = predicate
        return try await Task.detached(priority: .userInitiated) {
            try await withCheckedThrowingContinuation { continuation in
                _ = store.fetchReminders(matching: predicate) { reminders in
                    guard let reminders else {
                        continuation.resume(
                            throwing: CalendarError.operationFailed("EventKit failed to fetch reminders.")
                        )
                        return
                    }
                    continuation.resume(returning: reminders.map(ReminderRecordMapping.snapshot(from:)))
                }
            }
        }.value
    }

    private func fetchPredicate(
        filter: ReminderCompletionFilter,
        range: (start: Date, end: Date)?,
        calendars: [EKCalendar]?
    ) throws -> NSPredicate {
        switch filter {
        case .all:
            return store.predicateForReminders(in: calendars)
        case .incomplete:
            return store.predicateForIncompleteReminders(
                withDueDateStarting: range?.start,
                ending: range?.end,
                calendars: calendars
            )
        case .completed:
            return store.predicateForCompletedReminders(
                withCompletionDateStarting: range?.start,
                ending: range?.end,
                calendars: calendars
            )
        case .overdue:
            return store.predicateForIncompleteReminders(
                withDueDateStarting: nil,
                ending: Date(),
                calendars: calendars
            )
        }
    }

    private func applyQuery(
        _ snapshots: [ReminderSnapshot],
        query: String?,
        limit: Int?
    ) -> [ReminderRecord] {
        var snapshots = snapshots
        if let queryText = query?.trimmingCharacters(in: .whitespacesAndNewlines), !queryText.isEmpty {
            let terms = queryText.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
            snapshots = snapshots.filter { snapshot in
                let record = snapshot.record
                let haystack = [record.title, record.notes, record.location, record.url]
                    .compactMap { $0?.lowercased() }
                    .joined(separator: "\n")
                return terms.allSatisfy { haystack.contains($0) }
            }
        }
        snapshots.sort { lhs, rhs in
            if lhs.record.isCompleted != rhs.record.isCompleted {
                return !lhs.record.isCompleted && rhs.record.isCompleted
            }
            switch (lhs.dueDate, rhs.dueDate) {
            case (nil, nil):
                break
            case (nil, .some):
                return false
            case (.some, nil):
                return true
            case let (left?, right?):
                if left != right {
                    return left < right
                }
            }
            return lhs.record.title.localizedCaseInsensitiveCompare(rhs.record.title) == .orderedAscending
        }
        return Array(snapshots.prefix(clampedLimit(limit))).map(\.record)
    }

    private func resolveReminder(id: String) throws -> EKReminder {
        if let reminder = store.calendarItem(withIdentifier: id) as? EKReminder {
            return reminder
        }
        throw CalendarError.notFound("Reminder '\(id)' was not found.")
    }

    private func optionalLists(id: String?, name: String?) throws -> [EKCalendar]? {
        if id == nil && name == nil {
            return nil
        }
        return [try resolveList(id: id, name: name)]
    }

    private func writableList(id: String?, name: String?) throws -> EKCalendar {
        if id == nil && name == nil {
            guard let calendar = store.defaultCalendarForNewReminders() else {
                throw CalendarError.invalidInput(
                    "No default reminder list is configured. Pass list_id or list_name."
                )
            }
            try requireWritable(calendar)
            return calendar
        }
        let calendar = try resolveList(id: id, name: name)
        try requireWritable(calendar)
        return calendar
    }

    private func resolveList(id: String?, name: String?) throws -> EKCalendar {
        let lists = store.calendars(for: .reminder)
        if let id, !id.isEmpty {
            guard let calendar = lists.first(where: { $0.calendarIdentifier == id }) else {
                throw CalendarError.notFound("Reminder list id '\(id)' was not found.")
            }
            return calendar
        }
        guard let name, !name.isEmpty else {
            throw CalendarError.invalidInput("Pass list_id, list_name, calendar_id, or calendar_name.")
        }
        let matches = lists.filter { $0.title.caseInsensitiveCompare(name) == .orderedSame }
        guard let calendar = matches.first else {
            throw CalendarError.notFound("Reminder list named '\(name)' was not found.")
        }
        if matches.count > 1 {
            let ids = matches.map(\.calendarIdentifier).joined(separator: ", ")
            throw CalendarError.invalidInput(
                "Multiple reminder lists are named '\(name)'. Use list_id instead. Matching ids: \(ids)."
            )
        }
        return calendar
    }

    private func requireWritable(_ calendar: EKCalendar) throws {
        guard calendar.allowsContentModifications else {
            throw CalendarError.operationFailed(
                "Reminder list '\(calendar.title)' does not allow changes."
            )
        }
    }

    private func applyDueDate(
        _ value: String?,
        isAllDay: Bool?,
        timeZone: TimeZone,
        to reminder: EKReminder,
        addDefaultAlarm: Bool
    ) throws {
        guard let value, !value.isEmpty else { return }
        let parsed = try CalendarDateParsing.require(value, label: "due_date", timeZone: timeZone)
        let allDay = isAllDay ?? parsed.isDateOnly
        reminder.dueDateComponents = ReminderDateComponents.make(
            from: parsed,
            timeZone: timeZone,
            isAllDay: allDay
        )
        if addDefaultAlarm, !allDay, reminder.alarms?.isEmpty ?? true {
            reminder.addAlarm(EKAlarm(absoluteDate: parsed.date))
        }
    }

    private func dateComponents(
        from value: String,
        label: String,
        isAllDay: Bool?,
        timeZone: TimeZone
    ) throws -> DateComponents {
        let parsed = try CalendarDateParsing.require(value, label: label, timeZone: timeZone)
        return ReminderDateComponents.make(
            from: parsed,
            timeZone: timeZone,
            isAllDay: isAllDay ?? parsed.isDateOnly
        )
    }

    private func resolveTimeZone(_ identifier: String?, existing: TimeZone?) throws -> TimeZone {
        if let identifier {
            guard let timeZone = TimeZone(identifier: identifier) else {
                throw CalendarError.invalidInput("Unknown time zone '\(identifier)'.")
            }
            return timeZone
        }
        return existing ?? .current
    }

    private func applyAlarms(_ minutes: [Int]?, to item: EKCalendarItem) {
        minutes?.forEach { item.addAlarm(EKAlarm(relativeOffset: TimeInterval(-$0 * 60))) }
    }

    private func replaceAlarms(_ minutes: [Int], on item: EKCalendarItem) {
        item.alarms?.forEach { item.removeAlarm($0) }
        applyAlarms(minutes, to: item)
    }

    private func dateRange(start: String?, end: String?) throws -> (start: Date, end: Date)? {
        if start == nil && end == nil {
            return nil
        }
        let resolvedStart = try start.map {
            try CalendarDateParsing.require($0, label: "start").date
        } ?? .distantPast
        let resolvedEnd: Date
        if let end {
            resolvedEnd = try CalendarDateParsing.require(end, label: "end").date
        } else {
            resolvedEnd = .distantFuture
        }
        guard resolvedEnd > resolvedStart else {
            throw CalendarError.invalidInput("end must be after start.")
        }
        return (resolvedStart, resolvedEnd)
    }

    private func clampedLimit(_ limit: Int?) -> Int {
        min(max(limit ?? defaultLimit, 1), maximumLimit)
    }
}
