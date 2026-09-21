import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

nonisolated struct DictateModifierFlags: OptionSet, Codable, Equatable, Hashable, Sendable {
    let rawValue: UInt8

    init(rawValue: UInt8) {
        self.rawValue = rawValue & 0b1_1111
    }

    static let command = DictateModifierFlags(rawValue: 1 << 0)
    static let option = DictateModifierFlags(rawValue: 1 << 1)
    static let shift = DictateModifierFlags(rawValue: 1 << 2)
    static let control = DictateModifierFlags(rawValue: 1 << 3)
    static let function = DictateModifierFlags(rawValue: 1 << 4)
    static let allSupported: DictateModifierFlags = [
        .command,
        .option,
        .shift,
        .control,
        .function,
    ]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(UInt8.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

nonisolated enum DictatePhysicalModifier: String, CaseIterable, Codable, Sendable {
    case leftCommand
    case rightCommand
    case leftOption
    case rightOption
    case leftShift
    case rightShift
    case leftControl
    case rightControl
    case function

    var keyCode: UInt16 {
        switch self {
        case .leftCommand: UInt16(kVK_Command)
        case .rightCommand: UInt16(kVK_RightCommand)
        case .leftOption: UInt16(kVK_Option)
        case .rightOption: UInt16(kVK_RightOption)
        case .leftShift: UInt16(kVK_Shift)
        case .rightShift: UInt16(kVK_RightShift)
        case .leftControl: UInt16(kVK_Control)
        case .rightControl: UInt16(kVK_RightControl)
        case .function: UInt16(kVK_Function)
        }
    }

    var modifierFlag: DictateModifierFlags {
        switch self {
        case .leftCommand, .rightCommand: .command
        case .leftOption, .rightOption: .option
        case .leftShift, .rightShift: .shift
        case .leftControl, .rightControl: .control
        case .function: .function
        }
    }

    var displayLabel: String {
        switch self {
        case .leftCommand: "Left Command"
        case .rightCommand: "Right Command"
        case .leftOption: "Left Option"
        case .rightOption: "Right Option"
        case .leftShift: "Left Shift"
        case .rightShift: "Right Shift"
        case .leftControl: "Left Control"
        case .rightControl: "Right Control"
        case .function: "Fn"
        }
    }

    init?(keyCode: UInt16) {
        guard let modifier = Self.allCases.first(where: { $0.keyCode == keyCode }) else {
            return nil
        }
        self = modifier
    }
}

nonisolated struct DictateShortcut: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case modifierOnly
        case regularKey
    }

    let kind: Kind
    let keyCode: UInt16
    let modifierFlags: DictateModifierFlags
    let keyLabel: String

    static let defaultRightOption = DictateShortcut(modifierOnly: .rightOption)
    static let defaultRightCommand = DictateShortcut(modifierOnly: .rightCommand)

    init(modifierOnly modifier: DictatePhysicalModifier) {
        kind = .modifierOnly
        keyCode = modifier.keyCode
        modifierFlags = modifier.modifierFlag
        keyLabel = modifier.displayLabel
    }

    init?(
        keyCode: UInt16,
        modifiers: DictateModifierFlags = [],
        keyLabel: String? = nil
    ) {
        guard DictatePhysicalModifier(keyCode: keyCode) == nil else { return nil }
        kind = .regularKey
        self.keyCode = keyCode
        modifierFlags = modifiers.intersection(.allSupported)
        self.keyLabel = DictateShortcutPolicy.keyLabel(
            for: keyCode,
            charactersIgnoringModifiers: keyLabel
        )
    }

    var modifiers: DictateModifierFlags { modifierFlags }
    var displayLabel: String { keyLabel }
    var isModifierOnly: Bool { kind == .modifierOnly }

    var physicalModifier: DictatePhysicalModifier? {
        guard isModifierOnly else { return nil }
        return DictatePhysicalModifier(keyCode: keyCode)
    }

    var displayString: String {
        guard !isModifierOnly else { return keyLabel }
        return DictateShortcutPolicy.modifierDisplayPrefix(for: modifierFlags) + keyLabel
    }

    static func == (lhs: DictateShortcut, rhs: DictateShortcut) -> Bool {
        lhs.kind == rhs.kind
            && lhs.keyCode == rhs.keyCode
            && lhs.modifierFlags == rhs.modifierFlags
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case keyCode
        case modifierFlags
        case keyLabel
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        let keyCode = try container.decode(UInt16.self, forKey: .keyCode)
        let modifierFlags = try container.decode(
            DictateModifierFlags.self,
            forKey: .modifierFlags
        )

        switch kind {
        case .modifierOnly:
            guard let modifier = DictatePhysicalModifier(keyCode: keyCode),
                  modifier.modifierFlag == modifierFlags else {
                throw DecodingError.dataCorruptedError(
                    forKey: .keyCode,
                    in: container,
                    debugDescription: "Invalid modifier-only Dictate shortcut."
                )
            }
            self.init(modifierOnly: modifier)

        case .regularKey:
            let storedLabel = try container.decodeIfPresent(String.self, forKey: .keyLabel)
            guard let shortcut = DictateShortcut(
                keyCode: keyCode,
                modifiers: modifierFlags,
                keyLabel: storedLabel
            ) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .keyCode,
                    in: container,
                    debugDescription: "A physical modifier cannot be a regular Dictate key."
                )
            }
            self = shortcut
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(keyCode, forKey: .keyCode)
        try container.encode(modifierFlags, forKey: .modifierFlags)
        try container.encode(keyLabel, forKey: .keyLabel)
    }
}

nonisolated enum DictateShortcutKeyClassification: String, Sendable {
    case modifierOnly
    case textInput
    case control
    case navigation
    case function
    case other
}

nonisolated enum DictateShortcutPolicy {
    static func modifierFlags(from eventFlags: NSEvent.ModifierFlags) -> DictateModifierFlags {
        let flags = eventFlags.intersection(.deviceIndependentFlagsMask)
        var result: DictateModifierFlags = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.function) { result.insert(.function) }
        return result
    }

    static func eventModifierFlags(from modifiers: DictateModifierFlags) -> NSEvent.ModifierFlags {
        var result: NSEvent.ModifierFlags = []
        if modifiers.contains(.command) { result.insert(.command) }
        if modifiers.contains(.option) { result.insert(.option) }
        if modifiers.contains(.shift) { result.insert(.shift) }
        if modifiers.contains(.control) { result.insert(.control) }
        if modifiers.contains(.function) { result.insert(.function) }
        return result
    }

    static func modifierFlags(from eventFlags: CGEventFlags) -> DictateModifierFlags {
        var result: DictateModifierFlags = []
        if eventFlags.contains(.maskCommand) { result.insert(.command) }
        if eventFlags.contains(.maskAlternate) { result.insert(.option) }
        if eventFlags.contains(.maskShift) { result.insert(.shift) }
        if eventFlags.contains(.maskControl) { result.insert(.control) }
        if eventFlags.contains(.maskSecondaryFn) { result.insert(.function) }
        return result
    }

    static func cgEventFlags(from modifiers: DictateModifierFlags) -> CGEventFlags {
        var result: CGEventFlags = []
        if modifiers.contains(.command) { result.insert(.maskCommand) }
        if modifiers.contains(.option) { result.insert(.maskAlternate) }
        if modifiers.contains(.shift) { result.insert(.maskShift) }
        if modifiers.contains(.control) { result.insert(.maskControl) }
        if modifiers.contains(.function) { result.insert(.maskSecondaryFn) }
        return result
    }

    static func physicalModifier(forKeyCode keyCode: UInt16) -> DictatePhysicalModifier? {
        DictatePhysicalModifier(keyCode: keyCode)
    }

    static func modifierFlag(forKeyCode keyCode: UInt16) -> DictateModifierFlags? {
        physicalModifier(forKeyCode: keyCode)?.modifierFlag
    }

    static func isPhysicalModifierKey(_ keyCode: UInt16) -> Bool {
        physicalModifier(forKeyCode: keyCode) != nil
    }

    static func isModifierDown(
        _ modifier: DictatePhysicalModifier,
        in eventFlags: NSEvent.ModifierFlags
    ) -> Bool {
        modifierFlags(from: eventFlags).contains(modifier.modifierFlag)
    }

    static func modifiersMatchExactly(
        _ expected: DictateModifierFlags,
        eventFlags: NSEvent.ModifierFlags
    ) -> Bool {
        modifierFlags(from: eventFlags) == expected
    }

    static func modifiersMatchExactly(
        _ shortcut: DictateShortcut,
        eventFlags: NSEvent.ModifierFlags
    ) -> Bool {
        modifiersMatchExactly(shortcut.modifierFlags, eventFlags: eventFlags)
    }

    static func modifiersMatchExactly(
        _ shortcut: DictateShortcut,
        eventFlags: CGEventFlags
    ) -> Bool {
        modifierFlags(from: eventFlags) == shortcut.modifierFlags
    }

    static func matchesRegularKeyDown(_ event: NSEvent, shortcut: DictateShortcut) -> Bool {
        !shortcut.isModifierOnly
            && event.type == .keyDown
            && event.keyCode == shortcut.keyCode
            && modifiersMatchExactly(shortcut, eventFlags: event.modifierFlags)
    }

    static func matchesRegularKeyUp(_ event: NSEvent, shortcut: DictateShortcut) -> Bool {
        !shortcut.isModifierOnly
            && event.type == .keyUp
            && event.keyCode == shortcut.keyCode
    }

    static func shortcut(fromKeyDown event: NSEvent) -> DictateShortcut? {
        guard event.type == .keyDown else { return nil }
        return DictateShortcut(
            keyCode: event.keyCode,
            modifiers: modifierFlags(from: event.modifierFlags),
            keyLabel: event.charactersIgnoringModifiers
        )
    }

    static func modifierDisplayPrefix(for modifiers: DictateModifierFlags) -> String {
        var result = modifiers.contains(.function) ? "fn " : ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        return result
    }

    static func keyLabel(
        for keyCode: UInt16,
        charactersIgnoringModifiers: String? = nil
    ) -> String {
        if let label = specialKeyLabel(for: keyCode) {
            return label
        }
        if let label = normalizedKeyLabel(charactersIgnoringModifiers) {
            return label
        }
        if let label = ansiKeyLabel(for: keyCode) {
            return label
        }
        return "Key \(keyCode)"
    }

    static func classification(
        for shortcut: DictateShortcut
    ) -> DictateShortcutKeyClassification {
        if shortcut.isModifierOnly { return .modifierOnly }
        if ansiKeyLabel(for: shortcut.keyCode) != nil { return .textInput }

        switch Int(shortcut.keyCode) {
        case kVK_Return, kVK_Tab, kVK_Space, kVK_Delete, kVK_Escape,
             kVK_ForwardDelete, kVK_Help:
            return .control
        case kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
             kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow:
            return .navigation
        case kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5,
             kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
             kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
             kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20:
            return .function
        default:
            return .other
        }
    }

    static func isPotentiallyDisruptive(_ shortcut: DictateShortcut) -> Bool {
        classification(for: shortcut) != .modifierOnly
    }

    static func disruptionWarning(for shortcut: DictateShortcut) -> String? {
        guard isPotentiallyDisruptive(shortcut) else { return nil }

        let consequence: String
        switch classification(for: shortcut) {
        case .textInput where shortcut.modifierFlags.isEmpty:
            consequence = "may type into a field or interrupt normal work"
        case .control where shortcut.modifierFlags.isEmpty,
             .navigation where shortcut.modifierFlags.isEmpty:
            consequence = "may activate a control, move the cursor, or interrupt normal work"
        case .function where shortcut.modifierFlags.isEmpty:
            consequence = "may run its normal system or app action and interrupt normal work"
        case .modifierOnly:
            return nil
        case .textInput, .control, .navigation, .function, .other:
            consequence = "may trigger another command or interrupt normal work"
        }

        return "\(shortcut.displayString) is also sent to the active app while Dictate listens and \(consequence)."
    }

    static func validationError(for shortcut: DictateShortcut) -> String? {
        if shortcut.isModifierOnly {
            guard let physicalModifier = shortcut.physicalModifier,
                  physicalModifier.modifierFlag == shortcut.modifierFlags else {
                return "Choose a single Command, Option, Shift, Control, or Fn key."
            }
            return nil
        }

        guard !isPhysicalModifierKey(shortcut.keyCode) else {
            return "Release a modifier by itself, or press it with a regular key."
        }
        guard !shortcut.keyLabel.isEmpty else {
            return "That key could not be identified."
        }
        return nil
    }

    private static func normalizedKeyLabel(_ value: String?) -> String? {
        guard let value,
              let character = value.first,
              !character.isWhitespace,
              !character.isNewline else { return nil }
        return String(character).uppercased()
    }

    private static func specialKeyLabel(for keyCode: UInt16) -> String? {
        switch Int(keyCode) {
        case kVK_Return: "Return"
        case kVK_Tab: "Tab"
        case kVK_Space: "Space"
        case kVK_Delete: "Delete"
        case kVK_Escape: "Escape"
        case kVK_ForwardDelete: "Forward Delete"
        case kVK_Help: "Help"
        case kVK_Home: "Home"
        case kVK_End: "End"
        case kVK_PageUp: "Page Up"
        case kVK_PageDown: "Page Down"
        case kVK_LeftArrow: "←"
        case kVK_RightArrow: "→"
        case kVK_DownArrow: "↓"
        case kVK_UpArrow: "↑"
        case kVK_F1: "F1"
        case kVK_F2: "F2"
        case kVK_F3: "F3"
        case kVK_F4: "F4"
        case kVK_F5: "F5"
        case kVK_F6: "F6"
        case kVK_F7: "F7"
        case kVK_F8: "F8"
        case kVK_F9: "F9"
        case kVK_F10: "F10"
        case kVK_F11: "F11"
        case kVK_F12: "F12"
        case kVK_F13: "F13"
        case kVK_F14: "F14"
        case kVK_F15: "F15"
        case kVK_F16: "F16"
        case kVK_F17: "F17"
        case kVK_F18: "F18"
        case kVK_F19: "F19"
        case kVK_F20: "F20"
        case kVK_ANSI_KeypadDecimal: "Keypad ."
        case kVK_ANSI_KeypadMultiply: "Keypad *"
        case kVK_ANSI_KeypadPlus: "Keypad +"
        case kVK_ANSI_KeypadClear: "Keypad Clear"
        case kVK_ANSI_KeypadDivide: "Keypad /"
        case kVK_ANSI_KeypadEnter: "Keypad Enter"
        case kVK_ANSI_KeypadMinus: "Keypad -"
        case kVK_ANSI_KeypadEquals: "Keypad ="
        case kVK_ANSI_Keypad0: "Keypad 0"
        case kVK_ANSI_Keypad1: "Keypad 1"
        case kVK_ANSI_Keypad2: "Keypad 2"
        case kVK_ANSI_Keypad3: "Keypad 3"
        case kVK_ANSI_Keypad4: "Keypad 4"
        case kVK_ANSI_Keypad5: "Keypad 5"
        case kVK_ANSI_Keypad6: "Keypad 6"
        case kVK_ANSI_Keypad7: "Keypad 7"
        case kVK_ANSI_Keypad8: "Keypad 8"
        case kVK_ANSI_Keypad9: "Keypad 9"
        default: nil
        }
    }

    private static func ansiKeyLabel(for keyCode: UInt16) -> String? {
        switch Int(keyCode) {
        case kVK_ANSI_A: "A"
        case kVK_ANSI_B: "B"
        case kVK_ANSI_C: "C"
        case kVK_ANSI_D: "D"
        case kVK_ANSI_E: "E"
        case kVK_ANSI_F: "F"
        case kVK_ANSI_G: "G"
        case kVK_ANSI_H: "H"
        case kVK_ANSI_I: "I"
        case kVK_ANSI_J: "J"
        case kVK_ANSI_K: "K"
        case kVK_ANSI_L: "L"
        case kVK_ANSI_M: "M"
        case kVK_ANSI_N: "N"
        case kVK_ANSI_O: "O"
        case kVK_ANSI_P: "P"
        case kVK_ANSI_Q: "Q"
        case kVK_ANSI_R: "R"
        case kVK_ANSI_S: "S"
        case kVK_ANSI_T: "T"
        case kVK_ANSI_U: "U"
        case kVK_ANSI_V: "V"
        case kVK_ANSI_W: "W"
        case kVK_ANSI_X: "X"
        case kVK_ANSI_Y: "Y"
        case kVK_ANSI_Z: "Z"
        case kVK_ANSI_0: "0"
        case kVK_ANSI_1: "1"
        case kVK_ANSI_2: "2"
        case kVK_ANSI_3: "3"
        case kVK_ANSI_4: "4"
        case kVK_ANSI_5: "5"
        case kVK_ANSI_6: "6"
        case kVK_ANSI_7: "7"
        case kVK_ANSI_8: "8"
        case kVK_ANSI_9: "9"
        case kVK_ANSI_Equal: "="
        case kVK_ANSI_Minus: "-"
        case kVK_ANSI_RightBracket: "]"
        case kVK_ANSI_LeftBracket: "["
        case kVK_ANSI_Quote: "'"
        case kVK_ANSI_Semicolon: ";"
        case kVK_ANSI_Backslash: "\\"
        case kVK_ANSI_Comma: ","
        case kVK_ANSI_Slash: "/"
        case kVK_ANSI_Period: "."
        case kVK_ANSI_Grave: "`"
        default: nil
        }
    }
}
