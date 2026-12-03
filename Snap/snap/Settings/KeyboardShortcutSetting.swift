//
//  KeyboardShortcutSetting.swift
//  snap
//

import AppKit
import SharedUI
import Carbon.HIToolbox
import SwiftUI

struct SnapKeyboardShortcutSettingRow: View {
    @ObservedObject private var settings = AppSettings.shared
    let action: AppShortcutAction

    var body: some View {
        KeyboardShortcutSettingRow(
            title: action.title,
            subtitle: action.subtitle,
            shortcut: settings.shortcut(for: action),
            onRecord: { shortcut in
                if action == .renamePreview, let shortcut, shortcut.modifiers.isEmpty,
                   [kVK_Space, kVK_UpArrow, kVK_DownArrow].contains(Int(shortcut.keyCode)) {
                    return "Reserved for preview or measurement controls."
                }
                if action == .alternateRecordingFormat || action == .renamePreview,
                   let shortcut,
                   (shortcut.modifiers == .command
                        && [kVK_ANSI_C, kVK_ANSI_R, kVK_ANSI_S].contains(Int(shortcut.keyCode))
                    || shortcut.modifiers == [.command, .shift]
                        && shortcut.keyCode == UInt32(kVK_ANSI_S)) {
                    return action == .renamePreview
                        ? "Reserved for measurement controls."
                        : "Reserved while recording."
                }
                if let shortcut, HotkeyManager.isReservedPasteShortcut(shortcut) {
                    return "Reserved for paste."
                }
                if let shortcut,
                   HotkeyManager.isReservedMeasurementHistoryShortcut(shortcut) {
                    return "Reserved for measurement undo and redo."
                }
                if action == .screenshotSelection,
                   let shortcut,
                   shortcut.areaRecaptureVariant == nil {
                    return "Option is reserved for repeating the last captured area."
                }
                if let shortcut,
                   action != .screenshotSelection,
                   shortcut == settings.screenshotSelectionShortcut?.areaRecaptureVariant {
                    return "Reserved for repeating the last captured area."
                }
                if let shortcut,
                   action != .recognizeText,
                   shortcut == settings.recognizeTextShortcut?.lineBreakToggleVariant {
                    return "Reserved for recognizing text with the other line breaks."
                }
                if action == .recognizeText,
                   let toggled = shortcut?.lineBreakToggleVariant,
                   let conflict = settings.actionUsingShortcut(toggled, excluding: .recognizeText) {
                    return "Its Option variant is already used by \(conflict.title)."
                }
                if action == .recognizeText,
                   let toggled = shortcut?.lineBreakToggleVariant,
                   toggled == settings.screenshotSelectionShortcut?.areaRecaptureVariant {
                    return "Its Option variant repeats the last captured area."
                }
                if action == .screenshotSelection,
                   let repeated = shortcut?.areaRecaptureVariant,
                   let conflict = settings.actionUsingShortcut(
                       repeated,
                       excluding: .screenshotSelection
                   ) {
                    return "Its Option variant is already used by \(conflict.title)."
                }
                if let shortcut,
                   let conflict = settings.actionUsingShortcut(shortcut, excluding: action) {
                    return "Already used by \(conflict.title)."
                }
                settings.setShortcut(shortcut, for: action)
                return nil
            },
            onRecordingActiveChange: { isRecording in
                HotkeyManager.shared.setShortcutRecordingActive(isRecording)
            },
            allowsUnmodifiedKeys: action == .renamePreview
        )
    }
}
