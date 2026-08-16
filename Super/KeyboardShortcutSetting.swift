import SharedUI
import SwiftUI

struct SuperKeyboardShortcutSettingRow: View {
    @ObservedObject private var settings = SuperSettings.shared
    let action: SuperShortcutAction

    var body: some View {
        KeyboardShortcutSettingRow(
            title: action.title,
            subtitle: action.subtitle,
            shortcut: settings.shortcut(for: action),
            onRecord: { shortcut in
                if let shortcut,
                   let conflict = settings.conflictDescription(for: shortcut, excluding: action) {
                    return "Already used by \(conflict)."
                }
                settings.setShortcut(shortcut, for: action)
                return nil
            },
            onRecordingActiveChange: { isRecording in
                SuperGlobalHotKeyController.shared.setShortcutRecordingActive(isRecording)
            }
        )
    }
}
