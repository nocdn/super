import AppKit
import SwiftUI

@main
struct SuperApp: App {
    @StateObject private var appState: SuperAppState

    init() {
        let appState = SuperAppState.shared

        _appState = StateObject(wrappedValue: appState)
        NSApplication.shared.setActivationPolicy(.accessory)
        SuperLog.info("SuperApp initialized; activationPolicy=accessory")
    }

    var body: some Scene {
        MenuBarExtra("Super", systemImage: "bolt.circle.fill") {
            Toggle(
                "Start at login",
                isOn: Binding(
                    get: { appState.startsAtLogin },
                    set: { appState.setStartsAtLogin($0) }
                )
            )

            Divider()

            Toggle(
                "⌘ + x to cut",
                isOn: Binding(
                    get: { appState.cutShortcutEnabled },
                    set: { appState.setCutShortcutEnabled($0) }
                )
            )

            Toggle(
                "Mini browser",
                isOn: Binding(
                    get: { appState.miniBrowserEnabled },
                    set: { appState.setMiniBrowserEnabled($0) }
                )
            )
            .keyboardShortcut("b", modifiers: [.command, .option])

            Divider()

            Button("Quit Super") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .menuBarExtraStyle(.menu)
    }
}
