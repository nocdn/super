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

            Text(appState.featurePermissionStatusText)
                .disabled(true)

            Toggle(
                "⌘ + x to cut",
                isOn: Binding(
                    get: { appState.cutShortcutEnabled },
                    set: { appState.setCutShortcutEnabled($0) }
                )
            )
            .disabled(!appState.featurePermissionsGranted)

            Toggle(
                "Mini browser",
                isOn: Binding(
                    get: { appState.miniBrowserEnabled },
                    set: { appState.setMiniBrowserEnabled($0) }
                )
            )
            .keyboardShortcut("b", modifiers: [.command, .option])
            .disabled(!appState.featurePermissionsGranted)

            Toggle(
                "Middle click",
                isOn: Binding(
                    get: { appState.middleClickEnabled },
                    set: { appState.setMiddleClickEnabled($0) }
                )
            )
            .disabled(!appState.featurePermissionsGranted)

            Menu("Monitor copy folder") {
                Toggle(
                    "Enable monitoring",
                    isOn: Binding(
                        get: { appState.monitorCopyFolderEnabled },
                        set: { appState.setMonitorCopyFolderEnabled($0) }
                    )
                )
                .disabled(!appState.featurePermissionsGranted || !appState.hasMonitorCopyFolder)

                Button("Choose folder to watch") {
                    appState.chooseMonitorCopyFolder()
                }
                .disabled(!appState.featurePermissionsGranted)

                Button("Clear selected folder") {
                    appState.clearMonitorCopyFolder()
                }
                .disabled(!appState.featurePermissionsGranted || !appState.hasMonitorCopyFolder)
            }
            .disabled(!appState.featurePermissionsGranted)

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
            .keyboardShortcut("q")
        }
        .menuBarExtraStyle(.menu)
    }
}
