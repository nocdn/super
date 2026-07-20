import Combine
import Foundation

nonisolated enum SuperPreferenceKey {
    static let brightScreenReminderDelay = "super.reminders.bright-screen-delay"
    static let noSleepLidCloseReminderDelay = "super.reminders.no-sleep-lid-close-delay"
    static let purePasteStripNewlines = "super.pure-paste.strip-newlines"
    static let purePasteStripSpaces = "super.pure-paste.strip-spaces"
    static let miniBrowserShortcut = "super.shortcuts.mini-browser"
    static let brightScreenShortcut = "super.shortcuts.bright-screen"
    static let noSleepLidCloseShortcut = "super.shortcuts.no-sleep-lid-close"
    static let purePasteShortcut = "super.shortcuts.pure-paste"
}

nonisolated enum ReminderDelay: Int, CaseIterable, Identifiable, Sendable {
    case oneMinute = 60
    case fifteenMinutes = 900
    case thirtyMinutes = 1_800
    case oneHour = 3_600
    case twoHours = 7_200
    case fourHours = 14_400

    var id: Int { rawValue }
    var timeInterval: TimeInterval { TimeInterval(rawValue) }

    var displayName: String {
        switch self {
        case .oneMinute: return "1 minute"
        case .fifteenMinutes: return "15 minutes"
        case .thirtyMinutes: return "30 minutes"
        case .oneHour: return "1 hour"
        case .twoHours: return "2 hours"
        case .fourHours: return "4 hours"
        }
    }
}

@MainActor
final class SuperSettings: ObservableObject {
    static let shared = SuperSettings()

    @Published var brightScreenReminderDelay: ReminderDelay {
        didSet {
            defaults.set(
                brightScreenReminderDelay.rawValue,
                forKey: SuperPreferenceKey.brightScreenReminderDelay
            )
        }
    }

    @Published var noSleepLidCloseReminderDelay: ReminderDelay {
        didSet {
            defaults.set(
                noSleepLidCloseReminderDelay.rawValue,
                forKey: SuperPreferenceKey.noSleepLidCloseReminderDelay
            )
        }
    }

    /// When enabled, Pure Paste removes leading and trailing newline characters
    /// from the plain-text payload before pasting.
    @Published var purePasteStripNewlines: Bool {
        didSet {
            defaults.set(
                purePasteStripNewlines,
                forKey: SuperPreferenceKey.purePasteStripNewlines
            )
        }
    }

    /// When enabled, Pure Paste removes leading and trailing space characters
    /// (ASCII space / Unicode spaces, not newlines) before pasting.
    @Published var purePasteStripSpaces: Bool {
        didSet {
            defaults.set(
                purePasteStripSpaces,
                forKey: SuperPreferenceKey.purePasteStripSpaces
            )
        }
    }

    @Published var miniBrowserShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(miniBrowserShortcut, key: SuperPreferenceKey.miniBrowserShortcut)
        }
    }

    @Published var brightScreenShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(brightScreenShortcut, key: SuperPreferenceKey.brightScreenShortcut)
        }
    }

    @Published var noSleepLidCloseShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(
                noSleepLidCloseShortcut,
                key: SuperPreferenceKey.noSleepLidCloseShortcut
            )
        }
    }

    @Published var purePasteShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(purePasteShortcut, key: SuperPreferenceKey.purePasteShortcut)
        }
    }

    private let defaults: UserDefaults

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            SuperPreferenceKey.brightScreenReminderDelay: ReminderDelay.oneHour.rawValue,
            SuperPreferenceKey.noSleepLidCloseReminderDelay: ReminderDelay.twoHours.rawValue,
            SuperPreferenceKey.purePasteStripNewlines: false,
            SuperPreferenceKey.purePasteStripSpaces: true,
            SuperPreferenceKey.miniBrowserShortcut: Self.encodedShortcut(.defaultMiniBrowser),
            SuperPreferenceKey.brightScreenShortcut: Self.encodedShortcut(.defaultBrightScreen),
            SuperPreferenceKey.noSleepLidCloseShortcut: Self.encodedShortcut(.defaultNoSleepLidClose),
            SuperPreferenceKey.purePasteShortcut: Self.encodedShortcut(.defaultPurePaste),
        ])

        brightScreenReminderDelay = ReminderDelay(
            rawValue: defaults.integer(forKey: SuperPreferenceKey.brightScreenReminderDelay)
        ) ?? .oneHour
        noSleepLidCloseReminderDelay = ReminderDelay(
            rawValue: defaults.integer(forKey: SuperPreferenceKey.noSleepLidCloseReminderDelay)
        ) ?? .twoHours
        purePasteStripNewlines = defaults.object(forKey: SuperPreferenceKey.purePasteStripNewlines) as? Bool
            ?? false
        purePasteStripSpaces = defaults.object(forKey: SuperPreferenceKey.purePasteStripSpaces) as? Bool
            ?? true
        miniBrowserShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.miniBrowserShortcut,
            fallback: .defaultMiniBrowser
        )
        brightScreenShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.brightScreenShortcut,
            fallback: .defaultBrightScreen
        )
        noSleepLidCloseShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.noSleepLidCloseShortcut,
            fallback: .defaultNoSleepLidClose
        )
        purePasteShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.purePasteShortcut,
            fallback: .defaultPurePaste
        )
    }

    func shortcut(for action: SuperShortcutAction) -> SuperShortcut? {
        switch action {
        case .toggleMiniBrowser: return miniBrowserShortcut
        case .toggleBrightScreen: return brightScreenShortcut
        case .toggleNoSleepLidClose: return noSleepLidCloseShortcut
        case .pastePlainText: return purePasteShortcut
        }
    }

    func setShortcut(_ shortcut: SuperShortcut?, for action: SuperShortcutAction) {
        switch action {
        case .toggleMiniBrowser: miniBrowserShortcut = shortcut
        case .toggleBrightScreen: brightScreenShortcut = shortcut
        case .toggleNoSleepLidClose: noSleepLidCloseShortcut = shortcut
        case .pastePlainText: purePasteShortcut = shortcut
        }
    }

    func conflictDescription(
        for shortcut: SuperShortcut,
        excluding excludedAction: SuperShortcutAction
    ) -> String? {
        if let action = SuperShortcutAction.allCases.first(where: {
            $0 != excludedAction && self.shortcut(for: $0) == shortcut
        }) {
            return action.title
        }

        return WindowManagementController.reservedShortcutDescription(for: shortcut)
    }

    private static func encodedShortcut(_ shortcut: SuperShortcut?) -> Data {
        (try? JSONEncoder().encode(StoredSuperShortcut(shortcut: shortcut))) ?? Data()
    }

    private static func decodedShortcut(
        from defaults: UserDefaults,
        key: String,
        fallback: SuperShortcut?
    ) -> SuperShortcut? {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode(StoredSuperShortcut.self, from: data) else {
            return fallback
        }
        return stored.shortcut
    }

    private func shortcutDidChange(_ shortcut: SuperShortcut?, key: String) {
        defaults.set(Self.encodedShortcut(shortcut), forKey: key)
        SuperGlobalHotKeyController.shared.shortcutsDidChange()
    }
}
