//
//  CalendarModels.swift
//  Ecosystem MCP
//

import CoreLocation
import EventKit
import Foundation

nonisolated struct CalendarInfo: Codable, Sendable, Equatable {
    var id: String
    var title: String
    var type: String
    var source: String
    var sourceType: String
    var allowsModifications: Bool
    var isSubscribed: Bool
    var isImmutable: Bool
    var color: String?
    var isDefault: Bool
    var entity: String

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case type
        case source
        case sourceType = "source_type"
        case allowsModifications = "allows_modifications"
        case isSubscribed = "is_subscribed"
        case isImmutable = "is_immutable"
        case color
        case isDefault = "is_default"
        case entity
    }
}

nonisolated struct CalendarAttendee: Codable, Sendable, Equatable {
    var name: String?
    var email: String?
    var role: String
    var type: String
    var status: String
    var isCurrentUser: Bool

    enum CodingKeys: String, CodingKey {
        case name
        case email
        case role
        case type
        case status
        case isCurrentUser = "is_current_user"
    }
}

nonisolated struct StructuredLocationInfo: Codable, Sendable, Equatable {
    var title: String?
    var latitude: Double?
    var longitude: Double?
    var radius: Double?
}

nonisolated struct CalendarEventRecord: Codable, Sendable, Equatable {
    var id: String
    var calendarItemId: String
    var calendarId: String
    var calendarName: String
    var title: String
    var start: String
    var end: String
    var isAllDay: Bool
    var location: String?
    var structuredLocation: StructuredLocationInfo?
    var notes: String?
    var url: String?
    var timeZone: String?
    var availability: String
    var status: String
    var hasRecurrence: Bool
    var isDetached: Bool
    var occurrenceStart: String?
    var recurrence: RecurrenceInfo?
    var alarmsMinutesBefore: [Int]
    var organizer: CalendarAttendee?
    var attendees: [CalendarAttendee]
    var createdAt: String?
    var lastModifiedAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case calendarItemId = "calendar_item_id"
        case calendarId = "calendar_id"
        case calendarName = "calendar_name"
        case title
        case start
        case end
        case isAllDay = "is_all_day"
        case location
        case structuredLocation = "structured_location"
        case notes
        case url
        case timeZone = "time_zone"
        case availability
        case status
        case hasRecurrence = "has_recurrence"
        case isDetached = "is_detached"
        case occurrenceStart = "occurrence_start"
        case recurrence
        case alarmsMinutesBefore = "alarms_minutes_before"
        case organizer
        case attendees
        case createdAt = "created_at"
        case lastModifiedAt = "last_modified_at"
    }
}

nonisolated struct CurrentTimeRecord: Codable, Sendable, Equatable {
    var datetime: String
    var timeZone: String
    var utcOffset: String
    var weekday: String

    enum CodingKeys: String, CodingKey {
        case datetime
        case timeZone = "time_zone"
        case utcOffset = "utc_offset"
        case weekday
    }
}

@MainActor
enum CalendarRecordMapping {
    static func calendarInfo(
        from calendar: EKCalendar,
        isDefault: Bool,
        entity: String = "event"
    ) -> CalendarInfo {
        CalendarInfo(
            id: calendar.calendarIdentifier,
            title: calendar.title,
            type: calendar.type.ecosystemLabel,
            source: calendar.source.title,
            sourceType: calendar.source.sourceType.ecosystemLabel,
            allowsModifications: calendar.allowsContentModifications,
            isSubscribed: calendar.isSubscribed,
            isImmutable: calendar.isImmutable,
            color: calendar.cgColor.flatMap(hexColor(from:)),
            isDefault: isDefault,
            entity: entity
        )
    }

    static func eventRecord(from event: EKEvent) -> CalendarEventRecord {
        let timeZone = event.timeZone ?? .current
        let identifier = event.eventIdentifier ?? event.calendarItemIdentifier
        return CalendarEventRecord(
            id: identifier,
            calendarItemId: event.calendarItemIdentifier,
            calendarId: event.calendar.calendarIdentifier,
            calendarName: event.calendar.title,
            title: event.title ?? "Untitled",
            start: event.isAllDay
                ? CalendarDateParsing.formatDateOnly(event.startDate, timeZone: timeZone)
                : CalendarDateParsing.format(event.startDate, timeZone: timeZone),
            end: event.isAllDay
                ? CalendarDateParsing.formatDateOnly(
                    Calendar.current.date(byAdding: .day, value: -1, to: event.endDate) ?? event.endDate,
                    timeZone: timeZone
                )
                : CalendarDateParsing.format(event.endDate, timeZone: timeZone),
            isAllDay: event.isAllDay,
            location: event.location,
            structuredLocation: structuredLocation(from: event.structuredLocation),
            notes: event.notes,
            url: event.url?.absoluteString,
            timeZone: event.timeZone?.identifier,
            availability: event.availability.ecosystemLabel,
            status: event.status.ecosystemLabel,
            hasRecurrence: event.hasRecurrenceRules,
            isDetached: event.isDetached,
            occurrenceStart: event.occurrenceDate.map { CalendarDateParsing.format($0, timeZone: timeZone) },
            recurrence: event.recurrenceRules?.first.map(CalendarRecurrence.info(from:)),
            alarmsMinutesBefore: (event.alarms ?? []).compactMap { alarm in
                guard alarm.relativeOffset <= 0 else { return nil }
                return Int((-alarm.relativeOffset / 60).rounded())
            },
            organizer: event.organizer.map(attendee(from:)),
            attendees: (event.attendees ?? []).map(attendee(from:)),
            createdAt: event.creationDate.map { CalendarDateParsing.format($0, timeZone: timeZone) },
            lastModifiedAt: event.lastModifiedDate.map { CalendarDateParsing.format($0, timeZone: timeZone) }
        )
    }

    nonisolated static func currentTime(now: Date = Date(), timeZone: TimeZone = .current) -> CurrentTimeRecord {
        let offsetSeconds = timeZone.secondsFromGMT(for: now)
        let sign = offsetSeconds >= 0 ? "+" : "-"
        let absolute = abs(offsetSeconds)
        let weekday = DateFormatter.localizedString(from: now, dateStyle: .full, timeStyle: .none)
        return CurrentTimeRecord(
            datetime: CalendarDateParsing.format(now, timeZone: timeZone),
            timeZone: timeZone.identifier,
            utcOffset: String(format: "%@%02d:%02d", sign, absolute / 3600, (absolute % 3600) / 60),
            weekday: weekday
        )
    }

    static func structuredLocation(from input: StructuredLocationInfo) -> EKStructuredLocation {
        let location = EKStructuredLocation(title: input.title ?? "")
        if let latitude = input.latitude, let longitude = input.longitude {
            location.geoLocation = CLLocation(latitude: latitude, longitude: longitude)
        }
        if let radius = input.radius {
            location.radius = radius
        }
        return location
    }

    private static func structuredLocation(from location: EKStructuredLocation?) -> StructuredLocationInfo? {
        guard let location else { return nil }
        let coordinate = location.geoLocation?.coordinate
        guard location.title != nil || coordinate != nil else { return nil }
        return StructuredLocationInfo(
            title: location.title,
            latitude: coordinate?.latitude,
            longitude: coordinate?.longitude,
            radius: location.radius > 0 ? location.radius : nil
        )
    }

    private static func attendee(from participant: EKParticipant) -> CalendarAttendee {
        let email = participant.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
        return CalendarAttendee(
            name: participant.name,
            email: email.isEmpty ? nil : email,
            role: participant.participantRole.ecosystemLabel,
            type: participant.participantType.ecosystemLabel,
            status: participant.participantStatus.ecosystemLabel,
            isCurrentUser: participant.isCurrentUser
        )
    }

    private static func hexColor(from color: CGColor) -> String? {
        guard let components = color.components, components.count >= 3 else { return nil }
        return String(
            format: "#%02X%02X%02X",
            Int((components[0] * 255).rounded()),
            Int((components[1] * 255).rounded()),
            Int((components[2] * 255).rounded())
        )
    }
}
