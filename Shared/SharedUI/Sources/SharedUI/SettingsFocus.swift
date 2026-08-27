import AppKit
import SwiftUI

@MainActor
public enum SettingsFocus {
    public static func resign() {
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    public static func resignAfterCommit(in window: NSWindow? = nil) {
        DispatchQueue.main.async { [weak window] in
            (window ?? NSApp.keyWindow)?.makeFirstResponder(nil)
        }
    }

    public static func presentWindow(_ window: NSWindow) {
        window.initialFirstResponder = nil
        window.makeKeyAndOrderFront(nil)
        resignAfterCommit(in: window)
    }
}

public extension View {
    /// Prevents the first text field from taking focus when settings appears.
    func settingsAvoidsInitialTextFieldFocus() -> some View {
        onAppear {
            SettingsFocus.resignAfterCommit()
        }
    }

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
