import Carbon.HIToolbox
import Foundation

/// A key held together with specific physical modifiers, such as Right Command + Space. Other
/// Super shortcuts don't distinguish left from right, so they can't describe this one.
nonisolated struct AppWheelShortcut: Codable, Equatable, Sendable {
    let keyCode: UInt16
    let modifiers: Set<DictatePhysicalModifier>
    let keyLabel: String

    static let defaultShortcut = AppWheelShortcut(keyCode: UInt16(kVK_Space), modifiers: [.rightCommand])!

    init?(keyCode: UInt16, modifiers: Set<DictatePhysicalModifier>, keyLabel: String? = nil) {
        guard !DictateShortcutPolicy.isPhysicalModifierKey(keyCode) else { return nil }
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = DictateShortcutPolicy.keyLabel(for: keyCode, charactersIgnoringModifiers: keyLabel)
    }

    var modifierFlags: DictateModifierFlags {
        modifiers.reduce(into: []) { $0.insert($1.modifierFlag) }
    }

    var displayString: String {
        let parts = Self.displayOrder.filter(modifiers.contains).map(\.shortLabel)
        return (parts + [keyLabel]).joined(separator: " ")
    }

    /// Why this can't be used, or nil if it can. Holding a plain key would interfere with typing,
    /// so only the function keys work without a modifier.
    var validationError: String? {
        guard modifiers.isEmpty else { return nil }
        let isFunctionKey = DictateShortcut(keyCode: keyCode).map {
            DictateShortcutPolicy.classification(for: $0) == .function
        } ?? false
        return isFunctionKey ? nil : "Include a modifier key, such as Right Command."
    }

    static func == (lhs: AppWheelShortcut, rhs: AppWheelShortcut) -> Bool {
        lhs.keyCode == rhs.keyCode && lhs.modifiers == rhs.modifiers
    }

    private static let displayOrder: [DictatePhysicalModifier] = [
        .function, .leftControl, .rightControl, .leftOption, .rightOption,
        .leftShift, .rightShift, .leftCommand, .rightCommand,
    ]
}

/// Stored form that can tell "cleared" apart from "never set", which falls back to the default.
nonisolated struct StoredAppWheelShortcut: Codable, Sendable {
    let shortcut: AppWheelShortcut?
}

private nonisolated extension DictatePhysicalModifier {
    var shortLabel: String {
        switch self {
        case .leftCommand: "Left ⌘"
        case .rightCommand: "Right ⌘"
        case .leftOption: "Left ⌥"
        case .rightOption: "Right ⌥"
        case .leftShift: "Left ⇧"
        case .rightShift: "Right ⇧"
        case .leftControl: "Left ⌃"
        case .rightControl: "Right ⌃"
        case .function: "fn"
        }
    }
}

/// Follows which physical modifier keys are down.
///
/// This goes by each event's key code, because the flags can't identify a side: a remapper such as
/// Raycast's Hyper Key strips the left and right bits from the event and sets every modifier flag.
nonisolated struct AppWheelModifierTracker {
    private(set) var held: Set<DictatePhysicalModifier> = []

    init(held: Set<DictatePhysicalModifier> = []) {
        self.held = held
    }

    /// For a modifier-changed event.
    mutating func update(keyCode: UInt16, flags: DictateModifierFlags) {
        if let modifier = DictatePhysicalModifier(keyCode: keyCode), flags.contains(modifier.modifierFlag) {
            if held.remove(modifier) == nil { held.insert(modifier) }
        }
        reconcile(with: flags)
    }

    /// A family absent from the flags has no key down, whatever was tracked before.
    mutating func reconcile(with flags: DictateModifierFlags) {
        held = held.filter { flags.contains($0.modifierFlag) }
    }
}

/// Decides when the shortcut is held and released, and which key events must not reach other apps.
nonisolated struct AppWheelChordRecognizer {
    enum Transition: Equatable {
        case pressed
        case released
    }

    struct Outcome: Equatable {
        var swallow = false
        var transition: Transition?
    }

    private struct ActiveChord {
        let keyCode: UInt16
        let modifiers: Set<DictatePhysicalModifier>
    }

    var shortcut: AppWheelShortcut?
    var isSuspended = false
    private var tracker: AppWheelModifierTracker
    private var active: ActiveChord?
    /// Until the key comes back up, its repeats and key-up must not reach the frontmost app, even
    /// if the modifier was the one released first.
    private var swallowedKeyCode: UInt16?

    var isHeld: Bool { active != nil }

    init(shortcut: AppWheelShortcut?, heldModifiers: Set<DictatePhysicalModifier> = []) {
        self.shortcut = shortcut
        tracker = AppWheelModifierTracker(held: heldModifiers)
    }

    mutating func flagsChanged(keyCode: UInt16, flags: DictateModifierFlags) -> Outcome {
        tracker.update(keyCode: keyCode, flags: flags)
        guard let active, !active.modifiers.isSubset(of: tracker.held) else { return Outcome() }
        self.active = nil
        return Outcome(transition: .released)
    }

    mutating func keyDown(keyCode: UInt16, isRepeat: Bool, flags: DictateModifierFlags) -> Outcome {
        if swallowedKeyCode == keyCode { return Outcome(swallow: true) }
        tracker.reconcile(with: flags)
        guard !isSuspended, !isRepeat, let shortcut, shortcut.keyCode == keyCode,
              shortcut.modifiers == tracker.held else { return Outcome() }
        active = ActiveChord(keyCode: keyCode, modifiers: shortcut.modifiers)
        swallowedKeyCode = keyCode
        return Outcome(swallow: true, transition: .pressed)
    }

    mutating func keyUp(keyCode: UInt16) -> Outcome {
        guard swallowedKeyCode == keyCode else { return Outcome() }
        swallowedKeyCode = nil
        guard active != nil else { return Outcome(swallow: true) }
        active = nil
        return Outcome(swallow: true, transition: .released)
    }

    /// Events were missed, so take the keys' physical state as the truth.
    mutating func resynchronize(heldModifiers: Set<DictatePhysicalModifier>, keyIsDown: (UInt16) -> Bool) -> Outcome {
        tracker = AppWheelModifierTracker(held: heldModifiers)
        if let swallowed = swallowedKeyCode, !keyIsDown(swallowed) { swallowedKeyCode = nil }
        guard let active, !active.modifiers.isSubset(of: heldModifiers) || !keyIsDown(active.keyCode) else {
            return Outcome()
        }
        self.active = nil
        return Outcome(transition: .released)
    }

    /// Lets the chord go without waiting for its keys, such as when recording a new shortcut.
    mutating func cancel() -> Outcome {
        guard active != nil else { return Outcome() }
        active = nil
        return Outcome(transition: .released)
    }
}
