//
//  AppSettings.swift
//  Ecosystem MCP
//

import Combine
import Foundation

nonisolated enum CalendarLookAhead: Int, CaseIterable, Identifiable, Sendable {
    case thirtyDays = 30
    case ninetyDays = 90
    case oneYear = 365

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .thirtyDays: return "30 days"
        case .ninetyDays: return "90 days"
        case .oneYear: return "1 year"
        }
    }
}

nonisolated enum ServerNetworkAccess: String, CaseIterable, Identifiable, Sendable {
    case localhost
    case allInterfaces

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .localhost: return "Localhost only"
        case .allInterfaces: return "All interfaces"
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var calendarToolsEnabled: Bool {
        didSet { defaults.set(calendarToolsEnabled, forKey: PreferenceKey.calendarToolsEnabled) }
    }

    @Published var calendarWriteEnabled: Bool {
        didSet { defaults.set(calendarWriteEnabled, forKey: PreferenceKey.calendarWriteEnabled) }
    }

    @Published var calendarDeleteEnabled: Bool {
        didSet { defaults.set(calendarDeleteEnabled, forKey: PreferenceKey.calendarDeleteEnabled) }
    }

    @Published var calendarLookAhead: CalendarLookAhead {
        didSet { defaults.set(calendarLookAhead.rawValue, forKey: PreferenceKey.calendarLookAhead) }
    }

    @Published var reminderToolsEnabled: Bool {
        didSet { defaults.set(reminderToolsEnabled, forKey: PreferenceKey.reminderToolsEnabled) }
    }

    @Published var reminderWriteEnabled: Bool {
        didSet { defaults.set(reminderWriteEnabled, forKey: PreferenceKey.reminderWriteEnabled) }
    }

    @Published var reminderDeleteEnabled: Bool {
        didSet { defaults.set(reminderDeleteEnabled, forKey: PreferenceKey.reminderDeleteEnabled) }
    }

    @Published var includeCompletedReminders: Bool {
        didSet {
            defaults.set(
                includeCompletedReminders,
                forKey: PreferenceKey.includeCompletedReminders
            )
        }
    }

    @Published var notesToolsEnabled: Bool {
        didSet { defaults.set(notesToolsEnabled, forKey: PreferenceKey.notesToolsEnabled) }
    }

    @Published var notesWriteEnabled: Bool {
        didSet { defaults.set(notesWriteEnabled, forKey: PreferenceKey.notesWriteEnabled) }
    }

    @Published var notesDeleteEnabled: Bool {
        didSet { defaults.set(notesDeleteEnabled, forKey: PreferenceKey.notesDeleteEnabled) }
    }

    @Published var defaultNotesFolder: String {
        didSet { defaults.set(defaultNotesFolder, forKey: PreferenceKey.defaultNotesFolder) }
    }

    @Published var startServerOnLaunch: Bool {
        didSet { defaults.set(startServerOnLaunch, forKey: PreferenceKey.startServerOnLaunch) }
    }

    @Published var serverNetworkAccess: ServerNetworkAccess {
        didSet {
            defaults.set(
                serverNetworkAccess.rawValue,
                forKey: PreferenceKey.serverNetworkAccess
            )
        }
    }

    @Published var serverPort: Int {
        didSet {
            let normalized = min(max(serverPort, 1024), 65_535)
            if normalized != serverPort {
                serverPort = normalized
                return
            }
            defaults.set(serverPort, forKey: PreferenceKey.serverPort)
        }
    }

    @Published var requireAuthentication: Bool {
        didSet {
            defaults.set(
                requireAuthentication,
                forKey: PreferenceKey.requireAuthentication
            )
        }
    }

    @Published var auditToolCalls: Bool {
        didSet { defaults.set(auditToolCalls, forKey: PreferenceKey.auditToolCalls) }
    }

    @Published var cloudflareTunnelEnabled: Bool {
        didSet {
            defaults.set(
                cloudflareTunnelEnabled,
                forKey: PreferenceKey.cloudflareTunnelEnabled
            )
            if cloudflareTunnelEnabled {
                serverNetworkAccess = .localhost
                requireAuthentication = true
            }
        }
    }

    @Published var startCloudflareTunnelOnLaunch: Bool {
        didSet {
            defaults.set(
                startCloudflareTunnelOnLaunch,
                forKey: PreferenceKey.startCloudflareTunnelOnLaunch
            )
        }
    }

    @Published var restartCloudflareTunnelOnFailure: Bool {
        didSet {
            defaults.set(
                restartCloudflareTunnelOnFailure,
                forKey: PreferenceKey.restartCloudflareTunnelOnFailure
            )
        }
    }

    @Published var cloudflarePublicHostname: String {
        didSet {
            let normalized = Self.normalizedHostname(cloudflarePublicHostname)
            if normalized != cloudflarePublicHostname {
                cloudflarePublicHostname = normalized
                return
            }
            defaults.set(
                cloudflarePublicHostname,
                forKey: PreferenceKey.cloudflarePublicHostname
            )
        }
    }

    private let defaults: UserDefaults

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        defaults.register(defaults: [
            PreferenceKey.calendarToolsEnabled: true,
            PreferenceKey.calendarWriteEnabled: true,
            PreferenceKey.calendarDeleteEnabled: false,
            PreferenceKey.calendarLookAhead: CalendarLookAhead.ninetyDays.rawValue,
            PreferenceKey.reminderToolsEnabled: true,
            PreferenceKey.reminderWriteEnabled: true,
            PreferenceKey.reminderDeleteEnabled: false,
            PreferenceKey.includeCompletedReminders: false,
            PreferenceKey.notesToolsEnabled: true,
            PreferenceKey.notesWriteEnabled: true,
            PreferenceKey.notesDeleteEnabled: false,
            PreferenceKey.defaultNotesFolder: "",
            PreferenceKey.startServerOnLaunch: true,
            PreferenceKey.serverNetworkAccess: ServerNetworkAccess.localhost.rawValue,
            PreferenceKey.serverPort: 7357,
            PreferenceKey.requireAuthentication: true,
            PreferenceKey.auditToolCalls: true,
            PreferenceKey.cloudflareTunnelEnabled: true,
            PreferenceKey.startCloudflareTunnelOnLaunch: true,
            PreferenceKey.restartCloudflareTunnelOnFailure: true,
            PreferenceKey.cloudflarePublicHostname: "",
        ])

        calendarToolsEnabled = defaults.bool(forKey: PreferenceKey.calendarToolsEnabled)
        calendarWriteEnabled = defaults.bool(forKey: PreferenceKey.calendarWriteEnabled)
        calendarDeleteEnabled = defaults.bool(forKey: PreferenceKey.calendarDeleteEnabled)
        calendarLookAhead = CalendarLookAhead(
            rawValue: defaults.integer(forKey: PreferenceKey.calendarLookAhead)
        ) ?? .ninetyDays

        reminderToolsEnabled = defaults.bool(forKey: PreferenceKey.reminderToolsEnabled)
        reminderWriteEnabled = defaults.bool(forKey: PreferenceKey.reminderWriteEnabled)
        reminderDeleteEnabled = defaults.bool(forKey: PreferenceKey.reminderDeleteEnabled)
        includeCompletedReminders = defaults.bool(
            forKey: PreferenceKey.includeCompletedReminders
        )

        notesToolsEnabled = defaults.bool(forKey: PreferenceKey.notesToolsEnabled)
        notesWriteEnabled = defaults.bool(forKey: PreferenceKey.notesWriteEnabled)
        notesDeleteEnabled = defaults.bool(forKey: PreferenceKey.notesDeleteEnabled)
        defaultNotesFolder = defaults.string(forKey: PreferenceKey.defaultNotesFolder) ?? ""

        startServerOnLaunch = defaults.bool(forKey: PreferenceKey.startServerOnLaunch)
        serverNetworkAccess = ServerNetworkAccess(
            rawValue: defaults.string(forKey: PreferenceKey.serverNetworkAccess) ?? ""
        ) ?? .localhost
        serverPort = defaults.integer(forKey: PreferenceKey.serverPort)
        requireAuthentication = defaults.bool(forKey: PreferenceKey.requireAuthentication)
        auditToolCalls = defaults.bool(forKey: PreferenceKey.auditToolCalls)

        cloudflareTunnelEnabled = defaults.bool(forKey: PreferenceKey.cloudflareTunnelEnabled)
        startCloudflareTunnelOnLaunch = defaults.bool(
            forKey: PreferenceKey.startCloudflareTunnelOnLaunch
        )
        restartCloudflareTunnelOnFailure = defaults.bool(
            forKey: PreferenceKey.restartCloudflareTunnelOnFailure
        )
        cloudflarePublicHostname = Self.normalizedHostname(
            defaults.string(forKey: PreferenceKey.cloudflarePublicHostname) ?? ""
        )

        if cloudflareTunnelEnabled {
            serverNetworkAccess = .localhost
            requireAuthentication = true
        }
    }

    private static func normalizedHostname(_ value: String) -> String {
        var hostname = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if hostname.hasPrefix("https://") {
            hostname.removeFirst("https://".count)
        } else if hostname.hasPrefix("http://") {
            hostname.removeFirst("http://".count)
        }
        if let slash = hostname.firstIndex(of: "/") {
            hostname = String(hostname[..<slash])
        }
        return hostname
    }
}

private enum PreferenceKey {
    static let calendarToolsEnabled = "calendarToolsEnabled"
    static let calendarWriteEnabled = "calendarWriteEnabled"
    static let calendarDeleteEnabled = "calendarDeleteEnabled"
    static let calendarLookAhead = "calendarLookAhead"
    static let reminderToolsEnabled = "reminderToolsEnabled"
    static let reminderWriteEnabled = "reminderWriteEnabled"
    static let reminderDeleteEnabled = "reminderDeleteEnabled"
    static let includeCompletedReminders = "includeCompletedReminders"
    static let notesToolsEnabled = "notesToolsEnabled"
    static let notesWriteEnabled = "notesWriteEnabled"
    static let notesDeleteEnabled = "notesDeleteEnabled"
    static let defaultNotesFolder = "defaultNotesFolder"
    static let startServerOnLaunch = "startServerOnLaunch"
    static let serverNetworkAccess = "serverNetworkAccess"
    static let serverPort = "serverPort"
    static let requireAuthentication = "requireAuthentication"
    static let auditToolCalls = "auditToolCalls"
    static let cloudflareTunnelEnabled = "cloudflareTunnelEnabled"
    static let startCloudflareTunnelOnLaunch = "startCloudflareTunnelOnLaunch"
    static let restartCloudflareTunnelOnFailure = "restartCloudflareTunnelOnFailure"
    static let cloudflarePublicHostname = "cloudflarePublicHostname"
}
