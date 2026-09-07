import Combine
import Foundation

nonisolated enum DictateShortcutStorage {
    static let defaultKey = "super.shortcuts.dictate-hold"

    static func encode(_ shortcut: DictateShortcut) throws -> Data {
        try JSONEncoder().encode(shortcut)
    }

    static func decode(_ data: Data) throws -> DictateShortcut {
        try JSONDecoder().decode(DictateShortcut.self, from: data)
    }

    static func load(
        from defaults: UserDefaults,
        key: String = defaultKey,
        fallback: DictateShortcut = .defaultRightOption
    ) -> DictateShortcut {
        guard let data = defaults.data(forKey: key),
              let shortcut = try? decode(data),
              DictateShortcutPolicy.validationError(for: shortcut) == nil else {
            return fallback
        }
        return shortcut
    }

    @discardableResult
    static func save(
        _ shortcut: DictateShortcut,
        to defaults: UserDefaults,
        key: String = defaultKey
    ) -> Bool {
        guard DictateShortcutPolicy.validationError(for: shortcut) == nil,
              let data = try? encode(shortcut) else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}

@MainActor
final class DictateShortcutPreferences: ObservableObject {
    static let shared = DictateShortcutPreferences()
    static let userDefaultsKey = DictateShortcutStorage.defaultKey

    @Published private(set) var shortcut: DictateShortcut

    private let defaults: UserDefaults
    private let key: String

    init(
        defaults: UserDefaults = .standard,
        key: String = DictateShortcutStorage.defaultKey
    ) {
        self.defaults = defaults
        self.key = key
        shortcut = DictateShortcutStorage.load(from: defaults, key: key)

        // Persist the fallback too, replacing malformed or unsupported old data.
        _ = DictateShortcutStorage.save(shortcut, to: defaults, key: key)
    }

    @discardableResult
    func setShortcut(_ candidate: DictateShortcut) -> String? {
        if let error = DictateShortcutPolicy.validationError(for: candidate) {
            return error
        }
        guard DictateShortcutStorage.save(candidate, to: defaults, key: key) else {
            return "The Dictate shortcut could not be saved."
        }
        shortcut = candidate
        return nil
    }

    func reset() {
        _ = setShortcut(.defaultRightOption)
    }
}
