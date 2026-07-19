import AppKit
import SwiftUI

@main
struct SuperApp: App {
    @NSApplicationDelegateAdaptor(SuperAppDelegate.self) private var appDelegate
    @StateObject private var appState: SuperAppState

    init() {
        let appState = SuperAppState.shared

        _appState = StateObject(wrappedValue: appState)
        NSApplication.shared.setActivationPolicy(.accessory)
        SuperLog.info("SuperApp initialized; activationPolicy=accessory")
    }

    var body: some Scene {
        MenuBarExtra("Super", systemImage: "app.shadow") {
            SuperMenuBarContent()
        }
        .menuBarExtraStyle(.menu)

        Window("Super Settings", id: "settings") {
            SuperSettingsView()
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 740, height: 420)
        .windowResizability(.contentMinSize)
    }
}

private struct SuperMenuBarContent: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        Button("Settings…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
            SettingsWindowPresenter.bringToFront()
        }
        .keyboardShortcut(",", modifiers: .command)

        Divider()

        Menu("Logs") {
            Button("Open log file") {
                appState.openLogFile()
            }

            Button("Reveal log file") {
                appState.revealLogFile()
            }

            Button("Copy latest log") {
                appState.copyLatestLog()
            }

            Button("Clear logs") {
                appState.clearLogs()
            }
        }

        Divider()

        Button("Quit Super") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: .command)
    }
}

@MainActor
private enum SettingsWindowPresenter {
    private static let windowTitle = "Super Settings"
    private static let maximumAttempts = 10

    static func bringToFront(attempt: Int = 0) {
        NSApp.activate(ignoringOtherApps: true)

        if let window = NSApp.windows.first(where: { $0.title == windowTitle }) {
            window.makeKeyAndOrderFront(nil)
            return
        }

        guard attempt < maximumAttempts else {
            SuperLog.warning("settings window was not created in time")
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            bringToFront(attempt: attempt + 1)
        }
    }
}

/// Restores display color state when Super quits so a Bright Screen boost cannot stick.
final class SuperAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        SuperAppState.shared.prepareForTermination()
    }
}
