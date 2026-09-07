import Carbon.HIToolbox
import SharedUI

extension DictateShortcut {
    var sharedShortcut: SharedShortcut? {
        DictateShortcutPolicy.sharedShortcut(from: self)
    }
}

extension DictateShortcutPolicy {
    static func sharedShortcut(from shortcut: DictateShortcut) -> SharedShortcut? {
        guard !shortcut.isModifierOnly,
              !shortcut.modifierFlags.contains(.function) else { return nil }
        return SharedShortcut(
            keyCode: UInt32(shortcut.keyCode),
            modifiers: eventModifierFlags(from: shortcut.modifierFlags),
            keyLabel: sharedKeyLabel(for: shortcut)
        )
    }

    static func dictateShortcut(from shortcut: SharedShortcut) -> DictateShortcut? {
        guard let keyCode = UInt16(exactly: shortcut.keyCode) else { return nil }
        return DictateShortcut(
            keyCode: keyCode,
            modifiers: modifierFlags(from: shortcut.modifiers),
            keyLabel: shortcut.keyLabel
        )
    }

    private static func sharedKeyLabel(for shortcut: DictateShortcut) -> String {
        switch Int(shortcut.keyCode) {
        case kVK_Return: "↩"
        case kVK_Tab: "⇥"
        case kVK_Space: "Space"
        case kVK_Delete: "⌫"
        case kVK_ForwardDelete: "⌦"
        case kVK_Home: "↖"
        case kVK_End: "↘"
        case kVK_PageUp: "⇞"
        case kVK_PageDown: "⇟"
        case kVK_LeftArrow: "←"
        case kVK_RightArrow: "→"
        case kVK_DownArrow: "↓"
        case kVK_UpArrow: "↑"
        case kVK_Escape: "⎋"
        default: shortcut.keyLabel
        }
    }
}
