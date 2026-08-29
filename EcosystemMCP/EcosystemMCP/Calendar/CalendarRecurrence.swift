//
//  CalendarRecurrence.swift
//  Ecosystem MCP
//

import EventKit
import Foundation

nonisolated struct RecurrenceInput: Codable, Sendable, Equatable {
    var frequency: String
    var interval: Int?
    var daysOfWeek: [Int]?
    var daysOfMonth: [Int]?
    var monthsOfYear: [Int]?
    var weeksOfYear: [Int]?
    var setPositions: [Int]?
    var occurrenceCount: Int?
    var endDate: String?

    enum CodingKeys: String, CodingKey {
        case frequency
        case interval
        case daysOfWeek = "days_of_week"
        case daysOfMonth = "days_of_month"
        case monthsOfYear = "months_of_year"
        case weeksOfYear = "weeks_of_year"
        case setPositions = "set_positions"
        case occurrenceCount = "occurrence_count"
        case endDate = "end_date"
    }
}

nonisolated struct RecurrenceInfo: Codable, Sendable, Equatable {
    var frequency: String
    var interval: Int
    var occurrenceCount: Int?
    var endDate: String?

    enum CodingKeys: String, CodingKey {
        case frequency
        case interval
        case occurrenceCount = "occurrence_count"
        case endDate = "end_date"
    }
}

@MainActor
enum CalendarRecurrence {
    static func rule(from input: RecurrenceInput) throws -> EKRecurrenceRule {
        let frequency: EKRecurrenceFrequency
        switch input.frequency.lowercased() {
        case "daily":
            frequency = .daily
        case "weekly":
            frequency = .weekly
        case "monthly":
            frequency = .monthly
        case "yearly":
            frequency = .yearly
        default:
            throw CalendarError.invalidInput(
                "Invalid recurrence frequency '\(input.frequency)'. Use daily, weekly, monthly, or yearly."
            )
        }

        let interval = max(input.interval ?? 1, 1)
        let end = try recurrenceEnd(from: input)

        let daysOfWeek = input.daysOfWeek?.compactMap { weekday -> EKRecurrenceDayOfWeek? in
            guard let ekWeekday = ekWeekday(from: weekday) else { return nil }
            return EKRecurrenceDayOfWeek(ekWeekday)
        }
        let daysOfMonth = input.daysOfMonth?.map { NSNumber(value: $0) }
        let monthsOfYear = input.monthsOfYear?.map { NSNumber(value: $0) }
        let weeksOfYear = input.weeksOfYear?.map { NSNumber(value: $0) }
        let setPositions = input.setPositions?.map { NSNumber(value: $0) }

        let hasAdvanced = daysOfWeek != nil
            || daysOfMonth != nil
            || monthsOfYear != nil
            || weeksOfYear != nil
            || setPositions != nil

        if hasAdvanced {
            return EKRecurrenceRule(
                recurrenceWith: frequency,
                interval: interval,
                daysOfTheWeek: daysOfWeek,
                daysOfTheMonth: daysOfMonth,
                monthsOfTheYear: monthsOfYear,
                weeksOfTheYear: weeksOfYear,
                daysOfTheYear: nil,
                setPositions: setPositions,
                end: end
            )
        }

        return EKRecurrenceRule(recurrenceWith: frequency, interval: interval, end: end)
    }

    nonisolated static func info(from rule: EKRecurrenceRule) -> RecurrenceInfo {
        RecurrenceInfo(
            frequency: rule.frequency.ecosystemLabel,
            interval: rule.interval,
            occurrenceCount: {
                guard let count = rule.recurrenceEnd?.occurrenceCount, count > 0 else { return nil }
                return count
            }(),
            endDate: rule.recurrenceEnd?.endDate.map { CalendarDateParsing.format($0) }
        )
    }

    private static func recurrenceEnd(from input: RecurrenceInput) throws -> EKRecurrenceEnd? {
        if let count = input.occurrenceCount {
            return EKRecurrenceEnd(occurrenceCount: count)
        }
        guard let endDate = input.endDate else { return nil }
        return EKRecurrenceEnd(end: try CalendarDateParsing.require(endDate, label: "recurrence end_date").date)
    }

    private static func ekWeekday(from value: Int) -> EKWeekday? {
        switch value {
        case 1: return .sunday
        case 2: return .monday
        case 3: return .tuesday
        case 4: return .wednesday
        case 5: return .thursday
        case 6: return .friday
        case 7: return .saturday
        default: return nil
        }
    }
}
