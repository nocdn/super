//
//  PermissionService.swift
//  Ecosystem MCP
//

import AppKit
import Combine
import CoreServices
import EventKit
import Foundation

nonisolated enum EcosystemPermissionStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case writeOnly
    case denied
    case restricted
    case targetNotRunning
    case unavailable

    var displayName: String {
        switch self {
        case .notDetermined: return "Not requested"
        case .authorized: return "Allowed"
        case .writeOnly: return "Write only"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        case .targetNotRunning: return "Notes not running"
        case .unavailable: return "Unavailable"
        }
    }

    var isFullyAuthorized: Bool {
        self == .authorized
    }
}

@MainActor
final class PermissionService: ObservableObject {
    static let shared = PermissionService()

    @Published private(set) var calendarStatus: EcosystemPermissionStatus = .notDetermined
    @Published private(set) var remindersStatus: EcosystemPermissionStatus = .notDetermined
    @Published private(set) var notesStatus: EcosystemPermissionStatus = .notDetermined

    private let eventStore = EventStoreService.store
    private let notesBundleIdentifier = "com.apple.Notes"

    private init() {
        refresh()
    }

    func refresh() {
        calendarStatus = Self.status(for: EKEventStore.authorizationStatus(for: .event))
        remindersStatus = Self.status(for: EKEventStore.authorizationStatus(for: .reminder))
        refreshNotesStatus()
    }

    func requestCalendarAccess() {
        Task {
            do {
                _ = try await eventStore.requestFullAccessToEvents()
            } catch {
                NSLog("Ecosystem MCP: Calendar permission request failed: %@", error.localizedDescription)
            }
            refresh()
        }
    }

    func requestRemindersAccess() {
        Task {
            do {
                _ = try await eventStore.requestFullAccessToReminders()
            } catch {
                NSLog("Ecosystem MCP: Reminders permission request failed: %@", error.localizedDescription)
            }
            refresh()
        }
    }

    func requestNotesAccess() {
        guard let notesURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: notesBundleIdentifier
        ) else {
            notesStatus = .unavailable
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false

        NSWorkspace.shared.openApplication(at: notesURL, configuration: configuration) { [weak self] _, error in
            guard let self else { return }

            if let error {
                Task { @MainActor in
                    self.notesStatus = .unavailable
                    NSLog("Ecosystem MCP: Could not launch Notes for permission request: %@", error.localizedDescription)
                }
                return
            }

            Task.detached(priority: .userInitiated) {
                let status = Self.appleEventsStatus(
                    targetBundleIdentifier: self.notesBundleIdentifier,
                    askUserIfNeeded: true
                )
                await MainActor.run {
                    self.notesStatus = status
                }
            }
        }
    }

    func openCalendarPrivacySettings() {
        openPrivacySettings(anchor: "Privacy_Calendars")
    }

    func openRemindersPrivacySettings() {
        openPrivacySettings(anchor: "Privacy_Reminders")
    }

    func openAutomationPrivacySettings() {
        openPrivacySettings(anchor: "Privacy_Automation")
    }

    private func refreshNotesStatus() {
        guard !NSRunningApplication.runningApplications(
            withBundleIdentifier: notesBundleIdentifier
        ).isEmpty else {
            notesStatus = .targetNotRunning
            return
        }

        let bundleIdentifier = notesBundleIdentifier
        Task.detached(priority: .utility) {
            let status = Self.appleEventsStatus(
                targetBundleIdentifier: bundleIdentifier,
                askUserIfNeeded: false
            )
            await MainActor.run {
                self.notesStatus = status
            }
        }
    }

    private func openPrivacySettings(anchor: String) {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        ) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    nonisolated private static func status(
        for authorizationStatus: EKAuthorizationStatus
    ) -> EcosystemPermissionStatus {
        switch authorizationStatus {
        case .notDetermined:
            return .notDetermined
        case .restricted:
            return .restricted
        case .denied:
            return .denied
        case .fullAccess:
            return .authorized
        case .writeOnly:
            return .writeOnly
        @unknown default:
            return .unavailable
        }
    }

    nonisolated private static func appleEventsStatus(
        targetBundleIdentifier: String,
        askUserIfNeeded: Bool
    ) -> EcosystemPermissionStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: targetBundleIdentifier)
        guard let targetDescriptor = target.aeDesc else {
            return .unavailable
        }

        let result = AEDeterminePermissionToAutomateTarget(
            targetDescriptor,
            typeWildCard,
            typeWildCard,
            askUserIfNeeded
        )

        if result == noErr {
            return .authorized
        }
        if result == OSStatus(errAEEventWouldRequireUserConsent) {
            return .notDetermined
        }
        if result == OSStatus(errAEEventNotPermitted) {
            return .denied
        }
        if result == OSStatus(procNotFound) {
            return .targetNotRunning
        }
        return .unavailable
    }
}
