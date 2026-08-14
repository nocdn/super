import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI

nonisolated enum SuperShortcutAction: String, CaseIterable, Identifiable, Sendable {
    case toggleMiniBrowser
    case toggleBrightScreen
    case toggleNoSleepLidClose
    case toggleMaxFanSpeed
    case pastePlainText

    var id: String { rawValue }

    var title: String {
        switch self {
        case .toggleMiniBrowser:
            return "Mini browser"
        case .toggleBrightScreen:
            return "Bright Screen"
        case .toggleNoSleepLidClose:
            return "No sleep on lid close"
        case .toggleMaxFanSpeed:
            return "Max fan speed"
        case .pastePlainText:
            return "Paste as plain text"
        }
    }

    var subtitle: String {
        switch self {
        case .toggleMiniBrowser:
            return "Keyboard shortcut to show or hide the floating browser."
        case .toggleBrightScreen:
            return "Keyboard shortcut to enable or disable boosted display brightness."
        case .toggleNoSleepLidClose:
            return "Keyboard shortcut to allow or prevent sleep when the lid closes."
        case .toggleMaxFanSpeed:
            return "Keyboard shortcut to run fans at the SMC maximum or restore automatic control."
        case .pastePlainText:
            return "Keyboard shortcut to paste the clipboard as plain text."
        }
    }

    var hotKeyID: UInt32 {
        switch self {
        case .toggleMiniBrowser: return 1
        case .toggleBrightScreen: return 2
        case .toggleNoSleepLidClose: return 3
        case .pastePlainText: return 4
        case .toggleMaxFanSpeed: return 5
        }
    }
}

nonisolated struct SuperShortcut: Codable, Equatable, Sendable {
    let keyCode: UInt32
    let modifierFlagsRawValue: UInt
    let keyLabel: String

    init(keyCode: UInt32, modifiers: NSEvent.ModifierFlags, keyLabel: String) {
        self.keyCode = keyCode
        modifierFlagsRawValue = modifiers
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.control, .option, .shift, .command])
            .rawValue
        self.keyLabel = keyLabel
    }

    var modifiers: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifierFlagsRawValue)
            .intersection([.control, .option, .shift, .command])
    }

    var carbonModifiers: UInt32 {
        var result: UInt32 = 0
        if modifiers.contains(.control) { result |= UInt32(controlKey) }
        if modifiers.contains(.option) { result |= UInt32(optionKey) }
        if modifiers.contains(.shift) { result |= UInt32(shiftKey) }
        if modifiers.contains(.command) { result |= UInt32(cmdKey) }
        return result
    }

    var displayString: String {
        var result = ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        return result + keyLabel
    }

    static func == (lhs: SuperShortcut, rhs: SuperShortcut) -> Bool {
        lhs.keyCode == rhs.keyCode
            && lhs.modifierFlagsRawValue == rhs.modifierFlagsRawValue
    }

    static let defaultMiniBrowser = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_B),
        modifiers: [.command, .option],
        keyLabel: "B"
    )
    static let defaultBrightScreen = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_B),
        modifiers: .option,
        keyLabel: "B"
    )
    static let defaultNoSleepLidClose = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_S),
        modifiers: [.command, .option],
        keyLabel: "S"
    )
    static let defaultPurePaste = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_V),
        modifiers: [.command, .shift],
        keyLabel: "V"
    )
    static let defaultMaxFanSpeed = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_F),
        modifiers: [.command, .option],
        keyLabel: "F"
    )

    /// SwiftUI menu-bar keyboard shortcut key, when it can be represented cleanly.
    var menuKeyEquivalent: KeyEquivalent? {
        switch keyLabel {
        case "Space":
            return KeyEquivalent(" ")
        case "↩":
            return KeyEquivalent.return
        case "⇥":
            return KeyEquivalent.tab
        case "⌫":
            return KeyEquivalent.delete
        case "←":
            return KeyEquivalent.leftArrow
        case "→":
            return KeyEquivalent.rightArrow
        case "↑":
            return KeyEquivalent.upArrow
        case "↓":
            return KeyEquivalent.downArrow
        case "⎋":
            return KeyEquivalent.escape
        default:
            guard keyLabel.count == 1, let character = keyLabel.lowercased().first else {
                return nil
            }
            return KeyEquivalent(character)
        }
    }

    var menuModifiers: SwiftUI.EventModifiers {
        var result: SwiftUI.EventModifiers = []
        if modifiers.contains(.control) { result.insert(.control) }
        if modifiers.contains(.option) { result.insert(.option) }
        if modifiers.contains(.shift) { result.insert(.shift) }
        if modifiers.contains(.command) { result.insert(.command) }
        return result
    }

    static func from(event: NSEvent) -> SuperShortcut? {
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.control, .option, .shift, .command])
        guard !modifiers.isEmpty || allowsUnmodifiedKey(event.keyCode) else {
            return nil
        }
        guard let label = label(for: event) else { return nil }
        return SuperShortcut(
            keyCode: UInt32(event.keyCode),
            modifiers: modifiers,
            keyLabel: label
        )
    }

    private static func allowsUnmodifiedKey(_ keyCode: UInt16) -> Bool {
        [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5,
            kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
            kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
        ].contains(Int(keyCode))
    }

    private static func label(for event: NSEvent) -> String? {
        switch Int(event.keyCode) {
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Space: return "Space"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_DownArrow: return "↓"
        case kVK_UpArrow: return "↑"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
        default:
            guard let characters = event.charactersIgnoringModifiers,
                  let character = characters.first,
                  !character.isWhitespace,
                  !character.isNewline else { return nil }
            return String(character).uppercased()
        }
    }
}

nonisolated struct StoredSuperShortcut: Codable {
    let shortcut: SuperShortcut?
}
