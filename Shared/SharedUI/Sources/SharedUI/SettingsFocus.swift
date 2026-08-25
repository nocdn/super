import AppKit
import SwiftUI

public enum SettingsFocus {
    public static func resign() {
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    public static func resignAfterCommit() {
        DispatchQueue.main.async {
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }
}

public extension View {
    /// Escape and Enter drop focus from SwiftUI text fields in settings.
    func settingsResignsFocusOnCommit() -> some View {
        onSubmit {
            SettingsFocus.resignAfterCommit()
        }
        .onExitCommand {
            SettingsFocus.resign()
        }
    }
}
