import Combine
import Foundation

nonisolated enum DictateShortcutStorage {
    static let defaultKey = "super.shortcuts.dictate-hold"
    static let handsFreeDefaultKey = "super.shortcuts.dictate-hands-free"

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
    static let handsFreeUserDefaultsKey = DictateShortcutStorage.handsFreeDefaultKey

    @Published private(set) var shortcut: DictateShortcut
    @Published private(set) var handsFreeShortcut: DictateShortcut

    private let defaults: UserDefaults
    private let key: String
    private let handsFreeKey: String

    init(
        defaults: UserDefaults = .standard,
        key: String = DictateShortcutStorage.defaultKey,
        handsFreeKey: String = DictateShortcutStorage.handsFreeDefaultKey
    ) {
        self.defaults = defaults
        self.key = key
        self.handsFreeKey = handsFreeKey
        shortcut = DictateShortcutStorage.load(from: defaults, key: key)
        handsFreeShortcut = DictateShortcutStorage.load(
            from: defaults,
            key: handsFreeKey,
            fallback: .defaultRightCommand
        )

        // Persist the fallback too, replacing malformed or unsupported old data.
        _ = DictateShortcutStorage.save(shortcut, to: defaults, key: key)
        if handsFreeShortcut == shortcut {
            // A stored hands-free switch colliding with the hold shortcut
            // (e.g. the hold shortcut changed to match) falls back to the
            // default switch so one key never serves both roles.
            handsFreeShortcut = .defaultRightCommand
        }
        _ = DictateShortcutStorage.save(
            handsFreeShortcut,
            to: defaults,
            key: handsFreeKey
        )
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
        if handsFreeShortcut == candidate {
            // Same key cannot hold and switch to hands-free; reset the switch.
            _ = setHandsFreeShortcut(.defaultRightCommand)
        }
        return nil
    }

    @discardableResult
    func setHandsFreeShortcut(_ candidate: DictateShortcut) -> String? {
        if let error = DictateShortcutPolicy.validationError(for: candidate) {
            return error
        }
        guard candidate != shortcut else {
            return "The hands-free switch must differ from the Dictate shortcut."
        }
        guard DictateShortcutStorage.save(candidate, to: defaults, key: handsFreeKey) else {
            return "The hands-free switch could not be saved."
        }
        handsFreeShortcut = candidate
        return nil
    }

    func reset() {
        _ = setShortcut(.defaultRightOption)
    }

    func resetHandsFreeShortcut() {
        _ = setHandsFreeShortcut(.defaultRightCommand)
    }
}
