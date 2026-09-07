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
                if action == .alternateRecordingFormat,
                   let shortcut,
                   (shortcut.modifiers == .command
                        && [kVK_ANSI_C, kVK_ANSI_R, kVK_ANSI_S].contains(Int(shortcut.keyCode))
                    || shortcut.modifiers == [.command, .shift]
                        && shortcut.keyCode == UInt32(kVK_ANSI_S)) {
                    return "Reserved while recording."
                }
                if let shortcut, HotkeyManager.isReservedPasteShortcut(shortcut) {
                    return "Reserved for paste."
                }
                if let shortcut,
                   HotkeyManager.isReservedMeasurementHistoryShortcut(shortcut) {
                    return "Reserved for measurement undo and redo."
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
            }
        )
    }
}
