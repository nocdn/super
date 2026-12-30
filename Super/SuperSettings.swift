import SharedUI
import Combine
import Foundation

nonisolated enum SuperPreferenceKey {
    static let brightScreenReminderDelay = "super.reminders.bright-screen-delay"
    static let noSleepLidCloseReminderDelay = "super.reminders.no-sleep-lid-close-delay"
    static let maxFanSpeedReminderDelay = "super.reminders.max-fan-speed-delay"
    static let purePasteStripNewlines = "super.pure-paste.strip-newlines"
    static let purePasteStripSpaces = "super.pure-paste.strip-spaces"
    static let purePasteAutomaticallyPurify = "super.pure-paste.automatically-purify"
    static let purePasteConvertHEICImages = "super.pure-paste.convert-heic-images"
    static let contextMenuAirDrop = ContextMenuPreferences.airDropEnabled
    static let contextMenuDimensions = ContextMenuPreferences.dimensionsEnabled
    static let contextMenuTranscribe = ContextMenuPreferences.transcribeEnabled
    static let clipboardJSScript = "super.clipboard-js.script"
    static let miniBrowserShortcut = "super.shortcuts.mini-browser"
    static let brightScreenShortcut = "super.shortcuts.bright-screen"
    static let noSleepLidCloseShortcut = "super.shortcuts.no-sleep-lid-close"
    static let timedNoSleepLidCloseShortcut = "super.shortcuts.timed-no-sleep-lid-close"
    static let noSleepTimerLastDuration = "super.no-sleep.timer-last-duration"
    static let purePasteShortcut = "super.shortcuts.pure-paste"
    static let maxFanSpeedShortcut = "super.shortcuts.max-fan-speed"
    static let lowerFanSpeedShortcut = "super.shortcuts.lower-fan-speed"
    static let agentQuotaUsageShortcut = "super.shortcuts.agent-quota-usage"
    static let addToDictationDictionaryShortcut = "super.shortcuts.add-to-dictation-dictionary"
    static let trackpadCornerActions = "super.trackpad-corners.actions"
    static let trackpadCornerSize = "super.trackpad-corners.size-millimetres"
    static let appWheelShortcut = "super.shortcuts.app-wheel"
    static let appWheelFourFingerHold = "super.app-wheel.four-finger-hold"
    static let appWheelPlacementMemory = "super.app-wheel.placement-memory"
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
    static let defaultClipboardJSScript = "input"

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

    @Published var maxFanSpeedReminderDelay: ReminderDelay {
        didSet {
            defaults.set(
                maxFanSpeedReminderDelay.rawValue,
                forKey: SuperPreferenceKey.maxFanSpeedReminderDelay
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

    /// When enabled, Pure Paste rewrites the clipboard on copy so a normal paste
    /// already uses purified plain text. The dedicated paste shortcut is disabled.
    @Published var purePasteAutomaticallyPurify: Bool {
        didSet {
            defaults.set(
                purePasteAutomaticallyPurify,
                forKey: SuperPreferenceKey.purePasteAutomaticallyPurify
            )
        }
    }

    /// When enabled, Pure Paste replaces a copied HEIC/HEIF image on the
    /// clipboard with a high-quality JPEG of the same photo.
    @Published var purePasteConvertHEICImages: Bool {
        didSet {
            defaults.set(
                purePasteConvertHEICImages,
                forKey: SuperPreferenceKey.purePasteConvertHEICImages
            )
        }
    }

    /// When enabled, Finder’s file context menu includes an AirDrop action via Super’s Finder Sync extension.
    @Published var contextMenuAirDropEnabled: Bool {
        didSet {
            defaults.set(
                contextMenuAirDropEnabled,
                forKey: SuperPreferenceKey.contextMenuAirDrop
            )
            ContextMenuPreferences.writeAirDropEnabled(contextMenuAirDropEnabled)
        }
    }

    /// When enabled, Finder’s file context menu shows image/video dimensions and copies them on click.
    @Published var contextMenuDimensionsEnabled: Bool {
        didSet {
            defaults.set(
                contextMenuDimensionsEnabled,
                forKey: SuperPreferenceKey.contextMenuDimensions
            )
            ContextMenuPreferences.writeDimensionsEnabled(contextMenuDimensionsEnabled)
        }
    }

    /// When enabled, Finder’s context menu for audio and video files offers Transcribe,
    /// which copies a Dictate transcript of them.
    @Published var contextMenuTranscribeEnabled: Bool {
        didSet {
            defaults.set(
                contextMenuTranscribeEnabled,
                forKey: SuperPreferenceKey.contextMenuTranscribe
            )
            ContextMenuPreferences.writeTranscribeEnabled(contextMenuTranscribeEnabled)
        }
    }

    @Published var clipboardJSScript: String {
        didSet {
            defaults.set(
                clipboardJSScript,
                forKey: SuperPreferenceKey.clipboardJSScript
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

    @Published var timedNoSleepLidCloseShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(
                timedNoSleepLidCloseShortcut,
                key: SuperPreferenceKey.timedNoSleepLidCloseShortcut
            )
        }
    }

    @Published var purePasteShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(purePasteShortcut, key: SuperPreferenceKey.purePasteShortcut)
        }
    }

    @Published var addToDictationDictionaryShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(addToDictationDictionaryShortcut, key: SuperPreferenceKey.addToDictationDictionaryShortcut)
        }
    }

    @Published var maxFanSpeedShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(maxFanSpeedShortcut, key: SuperPreferenceKey.maxFanSpeedShortcut)
        }
    }

    @Published var lowerFanSpeedShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(lowerFanSpeedShortcut, key: SuperPreferenceKey.lowerFanSpeedShortcut)
        }
    }

    @Published var agentQuotaUsageShortcut: SuperShortcut? {
        didSet {
            shortcutDidChange(agentQuotaUsageShortcut, key: SuperPreferenceKey.agentQuotaUsageShortcut)
        }
    }

    /// Nil means the wheel has no keyboard shortcut.
    @Published var trackpadCornerActions: [TrackpadCorner: TrackpadCornerAction] {
        didSet {
            let stored = Dictionary(uniqueKeysWithValues: trackpadCornerActions.map { ($0.rawValue, $1.rawValue) })
            defaults.set(stored, forKey: SuperPreferenceKey.trackpadCornerActions)
        }
    }

    /// Side of each corner's area, in millimetres.
    @Published var trackpadCornerSize: Int {
        didSet {
            defaults.set(trackpadCornerSize, forKey: SuperPreferenceKey.trackpadCornerSize)
        }
    }

    @Published var appWheelShortcut: AppWheelShortcut? {
        didSet {
            let data = try? JSONEncoder().encode(StoredAppWheelShortcut(shortcut: appWheelShortcut))
            defaults.set(data, forKey: SuperPreferenceKey.appWheelShortcut)
        }
    }

    var trackpadCornerLayout: TrackpadCornerLayout {
        Self.trackpadCornerLayout(actions: trackpadCornerActions, size: trackpadCornerSize)
    }

    static func trackpadCornerLayout(
        actions: [TrackpadCorner: TrackpadCornerAction],
        size: Int
    ) -> TrackpadCornerLayout {
        TrackpadCornerLayout(
            size: CGFloat(size),
            activeCorners: Set(actions.filter { $0.value != .disabled }.keys)
        )
    }

    @Published var appWheelFourFingerHoldEnabled: Bool {
        didSet {
            defaults.set(appWheelFourFingerHoldEnabled, forKey: SuperPreferenceKey.appWheelFourFingerHold)
        }
    }

    @Published var appWheelPlacementMemory: AppWheelPlacementMemory {
        didSet {
            let data = try? JSONEncoder().encode(appWheelPlacementMemory)
            defaults.set(data, forKey: SuperPreferenceKey.appWheelPlacementMemory)
        }
    }

    private let defaults: UserDefaults

    private init(defaults: UserDefaults = .standard) {
        let lowerFanSpeedShortcutWasStored = defaults.object(
            forKey: SuperPreferenceKey.lowerFanSpeedShortcut
        ) != nil
        let dictionaryShortcutWasStored = defaults.object(forKey: SuperPreferenceKey.addToDictationDictionaryShortcut) != nil
        self.defaults = defaults
        defaults.register(defaults: [
            SuperPreferenceKey.brightScreenReminderDelay: ReminderDelay.oneHour.rawValue,
            SuperPreferenceKey.noSleepLidCloseReminderDelay: ReminderDelay.twoHours.rawValue,
            SuperPreferenceKey.maxFanSpeedReminderDelay: ReminderDelay.fifteenMinutes.rawValue,
            SuperPreferenceKey.purePasteStripNewlines: false,
            SuperPreferenceKey.purePasteStripSpaces: true,
            SuperPreferenceKey.purePasteAutomaticallyPurify: false,
            SuperPreferenceKey.purePasteConvertHEICImages: false,
            SuperPreferenceKey.contextMenuAirDrop: false,
            SuperPreferenceKey.contextMenuDimensions: false,
            SuperPreferenceKey.contextMenuTranscribe: false,
            SuperPreferenceKey.clipboardJSScript: Self.defaultClipboardJSScript,
            SuperPreferenceKey.miniBrowserShortcut: Self.encodedShortcut(.defaultMiniBrowser),
            SuperPreferenceKey.brightScreenShortcut: Self.encodedShortcut(.defaultBrightScreen),
            SuperPreferenceKey.noSleepLidCloseShortcut: Self.encodedShortcut(.defaultNoSleepLidClose),
            SuperPreferenceKey.timedNoSleepLidCloseShortcut: Self.encodedShortcut(.defaultTimedNoSleepLidClose),
            SuperPreferenceKey.purePasteShortcut: Self.encodedShortcut(.defaultPurePaste),
            SuperPreferenceKey.maxFanSpeedShortcut: Self.encodedShortcut(.defaultMaxFanSpeed),
            SuperPreferenceKey.lowerFanSpeedShortcut: Self.encodedShortcut(.defaultLowerFanSpeed),
            SuperPreferenceKey.agentQuotaUsageShortcut: Self.encodedShortcut(.defaultAgentQuotaUsage),
            SuperPreferenceKey.addToDictationDictionaryShortcut: Self.encodedShortcut(.defaultAddToDictationDictionary),
            SuperPreferenceKey.appWheelFourFingerHold: false,
        ])

        brightScreenReminderDelay = ReminderDelay(
            rawValue: defaults.integer(forKey: SuperPreferenceKey.brightScreenReminderDelay)
        ) ?? .oneHour
        noSleepLidCloseReminderDelay = ReminderDelay(
            rawValue: defaults.integer(forKey: SuperPreferenceKey.noSleepLidCloseReminderDelay)
        ) ?? .twoHours
        maxFanSpeedReminderDelay = ReminderDelay(
            rawValue: defaults.integer(forKey: SuperPreferenceKey.maxFanSpeedReminderDelay)
        ) ?? .fifteenMinutes
        purePasteStripNewlines = defaults.object(forKey: SuperPreferenceKey.purePasteStripNewlines) as? Bool
            ?? false
        purePasteStripSpaces = defaults.object(forKey: SuperPreferenceKey.purePasteStripSpaces) as? Bool
            ?? true
        purePasteAutomaticallyPurify = defaults.object(
            forKey: SuperPreferenceKey.purePasteAutomaticallyPurify
        ) as? Bool ?? false
        purePasteConvertHEICImages = defaults.object(
            forKey: SuperPreferenceKey.purePasteConvertHEICImages
        ) as? Bool ?? false
        contextMenuAirDropEnabled = defaults.object(
            forKey: SuperPreferenceKey.contextMenuAirDrop
        ) as? Bool ?? ContextMenuPreferences.isAirDropEnabled()
        contextMenuDimensionsEnabled = defaults.object(
            forKey: SuperPreferenceKey.contextMenuDimensions
        ) as? Bool ?? ContextMenuPreferences.isDimensionsEnabled()
        contextMenuTranscribeEnabled = defaults.object(
            forKey: SuperPreferenceKey.contextMenuTranscribe
        ) as? Bool ?? ContextMenuPreferences.isTranscribeEnabled()
        clipboardJSScript = defaults.string(forKey: SuperPreferenceKey.clipboardJSScript)
            ?? Self.defaultClipboardJSScript

        let storedCornerActions = defaults.dictionary(forKey: SuperPreferenceKey.trackpadCornerActions) as? [String: String]
        trackpadCornerActions = Dictionary(uniqueKeysWithValues: TrackpadCorner.allCases.map { corner in
            let action = storedCornerActions?[corner.rawValue].flatMap(TrackpadCornerAction.init(rawValue:))
            return (corner, action ?? corner.defaultAction)
        })
        let storedCornerSize = defaults.object(forKey: SuperPreferenceKey.trackpadCornerSize) as? Int
        trackpadCornerSize = storedCornerSize.flatMap { TrackpadCornerLayout.sizeRange.contains($0) ? $0 : nil }
            ?? TrackpadCornerLayout.defaultSize

        if let data = defaults.data(forKey: SuperPreferenceKey.appWheelShortcut),
           let stored = try? JSONDecoder().decode(StoredAppWheelShortcut.self, from: data) {
            appWheelShortcut = stored.shortcut
        } else {
            appWheelShortcut = .defaultShortcut
        }
        appWheelFourFingerHoldEnabled = defaults.bool(forKey: SuperPreferenceKey.appWheelFourFingerHold)
        appWheelPlacementMemory = defaults.data(forKey: SuperPreferenceKey.appWheelPlacementMemory)
            .flatMap { try? JSONDecoder().decode(AppWheelPlacementMemory.self, from: $0) } ?? AppWheelPlacementMemory()

        // Seed the shared Application Support plist used by the Finder Sync extension.
        ContextMenuPreferences.writeAirDropEnabled(contextMenuAirDropEnabled)
        ContextMenuPreferences.writeDimensionsEnabled(contextMenuDimensionsEnabled)
        ContextMenuPreferences.writeTranscribeEnabled(contextMenuTranscribeEnabled)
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
        timedNoSleepLidCloseShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.timedNoSleepLidCloseShortcut,
            fallback: .defaultTimedNoSleepLidClose
        )
        purePasteShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.purePasteShortcut,
            fallback: .defaultPurePaste
        )
        maxFanSpeedShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.maxFanSpeedShortcut,
            fallback: .defaultMaxFanSpeed
        )
        agentQuotaUsageShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.agentQuotaUsageShortcut,
            fallback: .defaultAgentQuotaUsage
        )
        addToDictationDictionaryShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.addToDictationDictionaryShortcut,
            fallback: .defaultAddToDictationDictionary
        )
        let proposedLowerFanSpeedShortcut = Self.decodedShortcut(
            from: defaults,
            key: SuperPreferenceKey.lowerFanSpeedShortcut,
            fallback: .defaultLowerFanSpeed
        )
        lowerFanSpeedShortcut = proposedLowerFanSpeedShortcut
        let lowerFanDefaultConflicts = proposedLowerFanSpeedShortcut.map { shortcut in
            [
                miniBrowserShortcut,
                brightScreenShortcut,
                noSleepLidCloseShortcut,
                timedNoSleepLidCloseShortcut,
                purePasteShortcut,
                maxFanSpeedShortcut,
                DictateShortcutPreferences.shared.shortcut.sharedShortcut,
                DictateShortcutPreferences.shared.handsFreeShortcut.sharedShortcut,
            ].compactMap { $0 }.contains(shortcut)
                || WindowManagementController.reservedShortcutDescription(for: shortcut) != nil
        } ?? false
        if !lowerFanSpeedShortcutWasStored, lowerFanDefaultConflicts {
            lowerFanSpeedShortcut = nil
            defaults.set(
                Self.encodedShortcut(nil),
                forKey: SuperPreferenceKey.lowerFanSpeedShortcut
            )
        }
        if !dictionaryShortcutWasStored, let proposed = addToDictationDictionaryShortcut {
            let used = [miniBrowserShortcut, brightScreenShortcut, noSleepLidCloseShortcut,
                        timedNoSleepLidCloseShortcut, purePasteShortcut, maxFanSpeedShortcut,
                        lowerFanSpeedShortcut, agentQuotaUsageShortcut,
                        DictateShortcutPreferences.shared.shortcut.sharedShortcut,
                        DictateShortcutPreferences.shared.handsFreeShortcut.sharedShortcut].compactMap { $0 }
            if used.contains(proposed) || WindowManagementController.reservedShortcutDescription(for: proposed) != nil {
                addToDictationDictionaryShortcut = nil
                defaults.set(Self.encodedShortcut(nil), forKey: SuperPreferenceKey.addToDictationDictionaryShortcut)
            }
        }
    }

    func shortcut(for action: SuperShortcutAction) -> SuperShortcut? {
        switch action {
        case .toggleMiniBrowser: return miniBrowserShortcut
        case .toggleBrightScreen: return brightScreenShortcut
        case .toggleNoSleepLidClose: return noSleepLidCloseShortcut
        case .timedNoSleepLidClose: return timedNoSleepLidCloseShortcut
        case .toggleMaxFanSpeed: return maxFanSpeedShortcut
        case .toggleLowerFanSpeed: return lowerFanSpeedShortcut
        case .pastePlainText: return purePasteShortcut
        case .showAgentQuotaUsage: return agentQuotaUsageShortcut
        case .addToDictationDictionary: return addToDictationDictionaryShortcut
        }
    }

    func setShortcut(_ shortcut: SuperShortcut?, for action: SuperShortcutAction) {
        switch action {
        case .toggleMiniBrowser: miniBrowserShortcut = shortcut
        case .toggleBrightScreen: brightScreenShortcut = shortcut
        case .toggleNoSleepLidClose: noSleepLidCloseShortcut = shortcut
        case .timedNoSleepLidClose: timedNoSleepLidCloseShortcut = shortcut
        case .toggleMaxFanSpeed: maxFanSpeedShortcut = shortcut
        case .toggleLowerFanSpeed: lowerFanSpeedShortcut = shortcut
        case .pastePlainText: purePasteShortcut = shortcut
        case .showAgentQuotaUsage: agentQuotaUsageShortcut = shortcut
        case .addToDictationDictionary: addToDictationDictionaryShortcut = shortcut
        }
    }

    func conflictDescription(
        for shortcut: SuperShortcut,
        excluding excludedAction: SuperShortcutAction
    ) -> String? {
        if SuperAppState.shared.appWheelEnabled, appWheelShortcut?.sharedShortcut == shortcut {
            return "App Wheel"
        }
        return conflictWithFeatureShortcuts(for: shortcut, excluding: excludedAction)
    }

    func conflictDescription(forAppWheel shortcut: AppWheelShortcut) -> String? {
        shortcut.sharedShortcut.flatMap { conflictWithFeatureShortcuts(for: $0, excluding: nil) }
    }

    private func conflictWithFeatureShortcuts(
        for shortcut: SuperShortcut,
        excluding excludedAction: SuperShortcutAction?
    ) -> String? {
        if DictateShortcutPreferences.shared.shortcut.sharedShortcut == shortcut {
            return "Dictate"
        }
        if DictateShortcutPreferences.shared.handsFreeShortcut.sharedShortcut == shortcut {
            return "Dictate hands-free"
        }
        if let action = SuperShortcutAction.allCases.first(where: {
            $0 != excludedAction
                && self.shortcut(for: $0) == shortcut
                && self.isShortcutActive(for: $0)
        }) {
            return action.title
        }

        return WindowManagementController.reservedShortcutDescription(for: shortcut)
    }

    /// Whether Super currently registers a global hotkey for this action.
    /// Hidden/inactive shortcuts (e.g. Pure Paste while auto-purify is on) are excluded
    /// from conflict checks so the combo can be reused elsewhere.
    func isShortcutActive(for action: SuperShortcutAction) -> Bool {
        switch action {
        case .pastePlainText:
            return !purePasteAutomaticallyPurify
        case .showAgentQuotaUsage:
            return SuperAppState.shared.agentQuotaUsageEnabled
        case .toggleMiniBrowser, .toggleBrightScreen, .toggleNoSleepLidClose, .timedNoSleepLidClose,
             .toggleMaxFanSpeed, .toggleLowerFanSpeed, .addToDictationDictionary:
            return true
        }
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

private extension AppWheelShortcut {
    /// The same keys without the left/right distinction, for comparing with Super's other shortcuts.
    var sharedShortcut: SuperShortcut? {
        guard !modifierFlags.contains(.function) else { return nil }
        return SuperShortcut(
            keyCode: UInt32(keyCode),
            modifiers: DictateShortcutPolicy.eventModifierFlags(from: modifierFlags),
            keyLabel: keyLabel
        )
    }
}
