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
            Toggle(
                "Start at login",
                isOn: Binding(
                    get: { appState.startsAtLogin },
                    set: { appState.setStartsAtLogin($0) }
                )
            )
            .help("Registers Super as a macOS login item so it starts automatically after you sign in.")

            Divider()

            Text(appState.featurePermissionStatusText)
                .disabled(true)
                .help("Super needs Accessibility and Input Monitoring permissions to watch shortcuts and post native input events.")

            Toggle(
                "Mini browser",
                isOn: Binding(
                    get: { appState.miniBrowserEnabled },
                    set: { appState.setMiniBrowserEnabled($0) }
                )
            )
            .keyboardShortcut("b", modifiers: [.command, .option])
            .disabled(!appState.featurePermissionsGranted)
            .help("Shows a floating browser panel. You can also toggle it with Option-Command-B, and Command-W in the panel turns it off.")

            Toggle(
                "Middle click",
                isOn: Binding(
                    get: { appState.middleClickEnabled },
                    set: { appState.setMiddleClickEnabled($0) }
                )
            )
            .disabled(!appState.featurePermissionsGranted)
            .help("Converts a quick three-finger trackpad tap into a middle mouse click using native input events.")

            Toggle(
                "Stable mouse",
                isOn: Binding(
                    get: { appState.stableMouseEnabled },
                    set: { appState.setStableMouseEnabled($0) }
                )
            )
            .disabled(!appState.featurePermissionsGranted)
            .help("While enabled, automatically uses linear pointer tracking, disables wheel acceleration, slightly increases wheel speed, and uses traditional scrolling whenever an external mouse is connected, then restores your previous settings when it disconnects.")

            Toggle(
                "Window management",
                isOn: Binding(
                    get: { appState.windowManagementEnabled },
                    set: { appState.setWindowManagementEnabled($0) }
                )
            )
            .disabled(!appState.featurePermissionsGranted)
            .help("Enables Option-H/L/K/J/U/O/N/Comma, Option-Space, and Option-G window placement shortcuts.")

            Toggle(
                "Bright Screen",
                isOn: Binding(
                    get: { appState.brightScreenEnabled },
                    set: { appState.setBrightScreenEnabled($0) }
                )
            )
            .keyboardShortcut("b", modifiers: [.option])
            .help("Boosts MacBook Pro XDR display brightness for non-HDR content using EDR engagement and gamma table scaling. Reminds you after one hour.")

            Toggle(
                appState.noSleepLidCloseEnabled ? "Not sleeping on close" : "No sleep on lid close",
                isOn: Binding(
                    get: { appState.noSleepLidCloseEnabled },
                    set: { appState.setNoSleepLidCloseEnabled($0) }
                )
            )
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(appState.noSleepLidCloseIsBusy)
            .help("Reflects the live lid-close sleep state. When enabled, keeps the Mac awake when the lid closes and reminds you after two hours. Shortcut: Option-Command-S.")

            Menu("Monitor copy folder") {
                Toggle(
                    "Enable monitoring",
                    isOn: Binding(
                        get: { appState.monitorCopyFolderEnabled },
                        set: { appState.setMonitorCopyFolderEnabled($0) }
                    )
                )
                .disabled(!appState.featurePermissionsGranted || !appState.hasMonitorCopyFolder)
                .help("Starts or stops watching the selected folder. New direct child files are copied to the clipboard after they finish writing, then moved to the Trash.")

                Button("Choose folder to watch") {
                    appState.chooseMonitorCopyFolder()
                }
                .disabled(!appState.featurePermissionsGranted)
                .help("Opens a native folder picker. Choosing a folder saves it and immediately starts monitoring it.")

                Button("Clear selected folder") {
                    appState.clearMonitorCopyFolder()
                }
                .disabled(!appState.featurePermissionsGranted || !appState.hasMonitorCopyFolder)
                .help("Stops folder monitoring and forgets the saved folder without changing any existing files.")
            }
            .disabled(!appState.featurePermissionsGranted)
            .help("Watches one selected folder with macOS file events and copies newly added files to the clipboard.")

            Divider()

            Menu("Logs") {
                Button("Open log file") {
                    appState.openLogFile()
                }
                .help("Opens the current Super log file in the default text editor.")

                Button("Reveal log file") {
                    appState.revealLogFile()
                }
                .help("Shows the current Super log file in Finder.")

                Button("Copy latest log") {
                    appState.copyLatestLog()
                }
                .help("Copies the contents of the newest Super log file to the clipboard.")

                Button("Clear logs") {
                    appState.clearLogs()
                }
                .help("Deletes Super's stored log files.")
            }
            .help("Open, reveal, copy, or clear Super's diagnostic logs.")

            Divider()

            Button("Quit Super") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
            .help("Stops Super's background features and exits the menu bar app.")
        }
        .menuBarExtraStyle(.menu)
    }
}

/// Restores display color state when Super quits so a Bright Screen boost cannot stick.
final class SuperAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        SuperAppState.shared.prepareForTermination()
    }
}
