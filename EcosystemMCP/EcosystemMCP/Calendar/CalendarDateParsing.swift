//
//  CalendarDateParsing.swift
//  Ecosystem MCP
//

import Foundation

nonisolated struct ParsedCalendarDate: Equatable, Sendable {
    let date: Date
    let isDateOnly: Bool
}

nonisolated enum CalendarDateParsing {
    static func parse(_ string: String, timeZone: TimeZone = .current) throws -> ParsedCalendarDate {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CalendarError.invalidInput("Date value is empty.")
        }

        if let date = isoDate(from: trimmed, fractionalSeconds: true)
            ?? isoDate(from: trimmed, fractionalSeconds: false) {
            return ParsedCalendarDate(date: date, isDateOnly: false)
        }

        if let date = localDateTime(from: trimmed, timeZone: timeZone, format: "yyyy-MM-dd'T'HH:mm:ss")
            ?? localDateTime(from: trimmed, timeZone: timeZone, format: "yyyy-MM-dd HH:mm:ss")
            ?? localDateTime(from: trimmed, timeZone: timeZone, format: "yyyy-MM-dd'T'HH:mm")
            ?? localDateTime(from: trimmed, timeZone: timeZone, format: "yyyy-MM-dd HH:mm") {
            return ParsedCalendarDate(date: date, isDateOnly: false)
        }

        if let date = localDateOnly(from: trimmed, timeZone: timeZone) {
            return ParsedCalendarDate(date: date, isDateOnly: true)
        }

        throw CalendarError.invalidInput(
            "Invalid date '\(trimmed)'. Use ISO 8601 (2026-08-29T15:00:00+01:00) or a local date (2026-08-29)."
        )
    }

    static func require(_ string: String, label: String, timeZone: TimeZone = .current) throws -> ParsedCalendarDate {
        do {
            return try parse(string, timeZone: timeZone)
        } catch {
            throw CalendarError.invalidInput("Invalid \(label): \(string)")
        }
    }

    static func format(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    static func formatDateOnly(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }

    private static func isoDate(from string: String, fractionalSeconds: Bool) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractionalSeconds
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter.date(from: string)
    }

    private static func localDateTime(
        from string: String,
        timeZone: TimeZone,
        format: String
    ) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.date(from: string)
    }

    private static func localDateOnly(from string: String, timeZone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: string), string.count == 10 else {
            return nil
        }
        return date
    }
}
