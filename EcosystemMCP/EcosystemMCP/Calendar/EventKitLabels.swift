//
//  EventKitLabels.swift
//  Ecosystem MCP
//

import EventKit
import Foundation

extension EKEventAvailability {
    nonisolated var ecosystemLabel: String {
        switch self {
        case .notSupported: return "not_supported"
        case .busy: return "busy"
        case .free: return "free"
        case .tentative: return "tentative"
        case .unavailable: return "unavailable"
        @unknown default: return "unknown"
        }
    }
}

extension EKEventStatus {
    nonisolated var ecosystemLabel: String {
        switch self {
        case .none: return "none"
        case .confirmed: return "confirmed"
        case .tentative: return "tentative"
        case .canceled: return "cancelled"
        @unknown default: return "unknown"
        }
    }
}

extension EKParticipantRole {
    nonisolated var ecosystemLabel: String {
        switch self {
        case .unknown: return "unknown"
        case .required: return "required"
        case .optional: return "optional"
        case .chair: return "chair"
        case .nonParticipant: return "non_participant"
        @unknown default: return "unknown"
        }
    }
}

extension EKParticipantType {
    nonisolated var ecosystemLabel: String {
        switch self {
        case .unknown: return "unknown"
        case .person: return "person"
        case .room: return "room"
        case .resource: return "resource"
        case .group: return "group"
        @unknown default: return "unknown"
        }
    }
}

extension EKParticipantStatus {
    nonisolated var ecosystemLabel: String {
        switch self {
        case .unknown: return "unknown"
        case .pending: return "pending"
        case .accepted: return "accepted"
        case .declined: return "declined"
        case .tentative: return "tentative"
        case .delegated: return "delegated"
        case .completed: return "completed"
        case .inProcess: return "in_process"
        @unknown default: return "unknown"
        }
    }
}

extension EKCalendarType {
    nonisolated var ecosystemLabel: String {
        switch self {
        case .local: return "local"
        case .calDAV: return "caldav"
        case .exchange: return "exchange"
        case .subscription: return "subscription"
        case .birthday: return "birthday"
        @unknown default: return "unknown"
        }
    }
}

extension EKSourceType {
    nonisolated var ecosystemLabel: String {
        switch self {
        case .local: return "local"
        case .exchange: return "exchange"
        case .calDAV: return "caldav"
        case .mobileMe: return "icloud"
        case .subscribed: return "subscribed"
        case .birthdays: return "birthdays"
        @unknown default: return "unknown"
        }
    }
}

extension EKRecurrenceFrequency {
    nonisolated var ecosystemLabel: String {
        switch self {
        case .daily: return "daily"
        case .weekly: return "weekly"
        case .monthly: return "monthly"
        case .yearly: return "yearly"
        @unknown default: return "unknown"
        }
    }
}
