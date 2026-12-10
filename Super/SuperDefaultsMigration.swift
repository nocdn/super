import Foundation

/// New installs start with Quick Chat, window management, Pure Paste,
/// the Apple Music blocker, Finder's Transcribe item and the App Wheel's
/// four-finger hold off, and Dictate in offline mode with Cohere Transcribe
/// 2 2B and nothing saved for training. Anyone who ran Super before keeps
/// what they had: the earlier defaults are stored once for each setting
/// they never changed.
nonisolated enum SuperDefaultsMigration {
    static let versionKey = "super.defaults-version"
    private static let currentVersion = 1

    /// The defaults before version 1, by key. The keys are stored, so they
    /// never change.
    static let versionZeroDefaults: [String: Any] = [
        "quickChatEnabled": true,
        "windowManagementEnabled": true,
        "purePasteEnabled": true,
        "preventAppleMusicEnabled": true,
        "super.context-menu.transcribe": true,
        "super.app-wheel.four-finger-hold": true,
        "super.dictate.provider": "assemblyai",
        "super.dictate.parakeet.model": "parakeet-tdt-0.6b-v3",
        "super.dictate.offline-fallback.model": "parakeet-tdt-0.6b-v3",
        "super.dictate.save-dictations-for-training": true,
        "super.dictate.save-dictation-audio": true,
    ]

    /// Runs before any of Super's settings are read or written.
    static func run(
        _ defaults: UserDefaults = .standard,
        domain: String = Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super"
    ) {
        guard defaults.integer(forKey: versionKey) < currentVersion else { return }
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        // Every earlier launch stored at least these (the mini browser's
        // switch is reset on each launch).
        let ranBefore = stored["miniBrowserEnabled"] != nil
            || stored.keys.contains { $0.hasPrefix("super.") }
        if ranBefore {
            for (key, value) in versionZeroDefaults where stored[key] == nil {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(currentVersion, forKey: versionKey)
    }
}
