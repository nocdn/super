import AppKit
import SharedUI
import Darwin
import SwiftUI

@main
struct SuperApp: App {
    @NSApplicationDelegateAdaptor(SuperAppDelegate.self) private var appDelegate
    @StateObject private var appState: SuperAppState

    init() {
        // Started by Super itself to read the screen's text.
        TextRecognitionHelper.runIfRequested { image, _ in
            try DictateScreenContext.recognizeLines(in: image)
        }
        if DictateClipboardHelperRunner.shouldRun {
            exit(Int32(DictateClipboardHelperRunner.runFromStandardInput()))
        }
        if let exitCode = SuperPrivilegedHelperClient.runFanDiagnosticCommandIfRequested() {
            exit(exitCode)
        }
        if let exitCode = SuperPrivilegedHelperClient.runMaintenanceCommandIfRequested() {
            exit(exitCode)
        }
        if ClipboardJavaScriptRunner.shouldRun {
            exit(ClipboardJavaScriptRunner.runFromStandardInput())
        }

        // Before any setting is read: earlier installs keep their defaults.
        SuperDefaultsMigration.run()
        let appState = SuperAppState.shared

        _appState = StateObject(wrappedValue: appState)
        NSApplication.shared.setActivationPolicy(.accessory)
        SuperLog.info("SuperApp initialized; activationPolicy=accessory")
    }

    var body: some Scene {
        MenuBarExtra {
            SuperMenuBarContent()
        } label: {
            SettingsRequestHandler()
        }
        .menuBarExtraStyle(.menu)

        Window("Super Settings", id: "settings") {
            SuperSettingsView()
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 720, height: 500)
        .windowResizability(.contentSize)
    }
}

private struct SuperMenuBarContent: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared
    @ObservedObject private var dictateShortcutPreferences = DictateShortcutPreferences.shared

    var body: some View {
        Button("Settings…") {
            SettingsNavigation.shared.open()
        }
        .keyboardShortcut(",", modifiers: .command)

        Divider()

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

        Button("Quick Chat") {
            appState.openQuickChat()
        }
        .disabled(!appState.featurePermissionsGranted)
        .help("Shows the imported LLM chat when left Command and right Command are pressed together.")

        Toggle(
            "Dictate",
            isOn: Binding(
                get: { appState.dictateEnabled },
                set: { appState.setDictateEnabled($0) }
            )
        )
        .disabled(!appState.featurePermissionsGranted && !appState.dictateEnabled)
        .help("Hold \(dictateShortcutPreferences.shortcut.displayString) to record. Release and press it again immediately to keep recording, then press once more to transcribe and insert.")

        Toggle(
            "App wheel",
            isOn: Binding(
                get: { appState.appWheelEnabled },
                set: { appState.setAppWheelEnabled($0) }
            )
        )
        .disabled(!appState.featurePermissionsGranted)
        .help("Opens a wheel of your running apps around the cursor, so you can switch between them.")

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
            "Trackpad corners",
            isOn: Binding(
                get: { appState.trackpadCornersEnabled },
                set: { appState.setTrackpadCornersEnabled($0) }
            )
        )
        .disabled(!appState.featurePermissionsGranted)
        .help("Double-tap a corner of the trackpad to perform the action you picked for it in Settings.")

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
            "Extra brightness",
            isOn: Binding(
                get: { appState.brightScreenEnabled },
                set: { appState.setBrightScreenEnabled($0) }
            )
        )
        .keyboardShortcut("b", modifiers: [.option])
        .help("Boosts MacBook Pro XDR display brightness for non-HDR content using EDR engagement and gamma table scaling. Reminds you after one hour.")

        Toggle(
            noSleepMenuTitle,
            isOn: Binding(
                get: { appState.noSleepLidCloseEnabled },
                set: { appState.setNoSleepLidCloseEnabled($0) }
            )
        )
        .keyboardShortcut("s", modifiers: [.command, .option])
        .disabled(appState.noSleepLidCloseIsBusy)
        .help("Reflects the live lid-close sleep state. When enabled, keeps the Mac awake when the lid closes and reminds you after two hours. Shortcut: Option-Command-S.")

        timedNoSleepMenuButton

        maxFanSpeedMenuToggle

        Toggle(
            "Clipboard JS",
            isOn: Binding(
                get: { appState.clipboardJSEnabled },
                set: { appState.setClipboardJSEnabled($0) }
            )
        )
        .help("Transforms newly copied plain text with the JavaScript configured in Settings.")

        purePasteMenuToggle

        agentQuotaUsageMenuToggle

        Toggle(
            "Prevent Apple Music",
            isOn: Binding(
                get: { appState.preventAppleMusicEnabled },
                set: { appState.setPreventAppleMusicEnabled($0) }
            )
        )
        .help("Stops AirPods and media keys from opening Apple Music. Turn off to open Music yourself.")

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

        CheckForUpdatesMenuButton()

        Button("Quit Super") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: .command)
    }

    private var noSleepMenuTitle: String {
        guard appState.noSleepLidCloseEnabled else {
            return "No sleep on lid close"
        }
        guard let deadline = appState.noSleepLidCloseDeadline else {
            return "Not sleeping on close"
        }
        let time = Calendar.current.isDateInToday(deadline)
            ? deadline.formatted(date: .omitted, time: .shortened)
            : deadline.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        return "Not sleeping on close until \(time)"
    }

    @ViewBuilder
    private var timedNoSleepMenuButton: some View {
        let button = Button("No sleep for…") {
            NoSleepTimerPopover.shared.toggle()
        }
        .disabled(appState.noSleepLidCloseIsBusy)
        .help("Pick how long to keep the Mac awake when the lid closes; it turns itself off afterwards.")

        if let shortcut = settings.timedNoSleepLidCloseShortcut, let key = shortcut.menuKeyEquivalent {
            button.keyboardShortcut(key, modifiers: shortcut.menuModifiers)
        } else {
            button
        }
    }

    @ViewBuilder
    private var maxFanSpeedMenuToggle: some View {
        let toggle = Toggle(
            "Max fan speed",
            isOn: Binding(
                get: { appState.maxFanSpeedEnabled },
                set: { appState.setMaxFanSpeedEnabled($0) }
            )
        )
        .help({
            if let shortcut = settings.maxFanSpeedShortcut {
                return "Runs all fans at the SMC firmware maximum. Restores automatic control when off. Shortcut: \(shortcut.displayString)."
            }
            return "Runs all fans at the SMC firmware maximum. Restores automatic control when off. Assign a shortcut in Settings."
        }())

        if let shortcut = settings.maxFanSpeedShortcut, let key = shortcut.menuKeyEquivalent {
            toggle.keyboardShortcut(key, modifiers: shortcut.menuModifiers)
        } else {
            toggle
        }
    }

    private var agentQuotaUsageMenuToggle: some View {
        Toggle(
            "Agent Quota Usage",
            isOn: Binding(
                get: { appState.agentQuotaUsageEnabled },
                set: { appState.setAgentQuotaUsageEnabled($0) }
            )
        )
        .help({
            if let shortcut = settings.agentQuotaUsageShortcut {
                return "Shows a gauge in the menu bar with how much Codex, Claude Code, and Antigravity quota is left. \(shortcut.displayString) opens it with fresh numbers."
            }
            return "Shows a gauge in the menu bar with how much Codex, Claude Code, and Antigravity quota is left. Assign a shortcut in Settings."
        }())
    }

    @ViewBuilder
    private var purePasteMenuToggle: some View {
        let title = settings.purePasteAutomaticallyPurify
            ? "Pure Paste"
            : "Paste as plain text"
        let toggle = Toggle(
            title,
            isOn: Binding(
                get: { appState.purePasteEnabled },
                set: { appState.setPurePasteEnabled($0) }
            )
        )
        .disabled(!appState.featurePermissionsGranted)
        .help({
            if settings.purePasteAutomaticallyPurify {
                return "When enabled, newly copied text is cleaned automatically so a normal paste is already plain."
            }
            if let shortcut = settings.purePasteShortcut {
                return "When enabled, \(shortcut.displayString) pastes the clipboard as plain text with no formatting."
            }
            return "When enabled, pastes the clipboard as plain text with no formatting. Assign a shortcut in Settings."
        }())

        // Only surface the paste shortcut on the menu when shortcut mode is active.
        if !settings.purePasteAutomaticallyPurify,
           let shortcut = settings.purePasteShortcut,
           let key = shortcut.menuKeyEquivalent {
            toggle.keyboardShortcut(key, modifiers: shortcut.menuModifiers)
        } else {
            toggle
        }
    }
}

private struct SettingsRequestHandler: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var navigation = SettingsNavigation.shared

    var body: some View {
        Label("Super", systemImage: "app.shadow")
            .onChange(of: navigation.openRequestID) { _, _ in
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "settings")
                SettingsWindowPresenter.bringToFront()
            }
    }
}

@MainActor
private enum SettingsWindowPresenter {
    private static let windowTitle = "Super Settings"
    private static let maximumAttempts = 10

    static func bringToFront(attempt: Int = 0) {
        NSApp.activate(ignoringOtherApps: true)

        if let window = NSApp.windows.first(where: { $0.title == windowTitle }) {
            SettingsFocus.presentWindow(window)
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

/// Restores display color state when Super quits so the Extra brightness boost cannot stick.
@MainActor
final class SuperAppDelegate: NSObject, NSApplicationDelegate {
    private var terminationTask: Task<Void, Never>?
    private var terminationWatchdog: Task<Void, Never>?
    private var terminationWasPrepared = false
    /// In the dictation pill near the bottom of the screen, as Snap's
    /// colour and copy feedback is.
    private let dictionaryFeedback = BottomPillMessagePresenter()
    private lazy var dictionaryService = DictateDictionaryService(
        add: {
            let addition = try DictatePreferences.shared.addDictionarySelection($0)
            SuperLog.info("Dictate dictionary selection saved; added=\(addition.wasAdded); characters=\(addition.phrase.count)")
            return addition
        },
        feedback: { [weak self] title in self?.showDictionaryFeedback(title) }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = dictionaryService
        NSUpdateDynamicServices()
        // Published builds check their appcast for updates (Docs/releases.md).
        AppUpdater.shared.start()
    }

    private func showDictionaryFeedback(_ title: String) {
        dictionaryFeedback.show(title, holdFor: .milliseconds(1_200))
    }

    func applicationDidResignActive(_ notification: Notification) {
        SuperAppState.shared.applicationDidResignActive()
    }

    /// `.terminateLater` must always be answered: an unanswered reply leaves
    /// AppKit spinning in its terminate loop and the app can never quit. If
    /// cleanup is still running after this long, quit anyway.
    private static let terminationDeadline: Duration = .seconds(10)

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationWasPrepared {
            return .terminateNow
        }
        guard terminationTask == nil else {
            return .terminateLater
        }

        let started = ContinuousClock.now
        terminationTask = Task { @MainActor [weak self] in
            let shouldTerminate = await SuperAppState.shared.prepareForTermination()
            guard let self else {
                sender.reply(toApplicationShouldTerminate: shouldTerminate)
                return
            }
            guard !Task.isCancelled else { return }
            SuperLog.info("app termination prepared; terminate=\(shouldTerminate); elapsed=\(started.duration(to: .now))")
            finishTermination(sender, shouldTerminate: shouldTerminate)
        }
        terminationWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.terminationDeadline)
            guard !Task.isCancelled, let self, terminationTask != nil else { return }
            SuperLog.error("app termination preparation did not finish within \(Self.terminationDeadline); quitting anyway")
            terminationTask?.cancel()
            finishTermination(sender, shouldTerminate: true)
        }
        return .terminateLater
    }

    private func finishTermination(_ sender: NSApplication, shouldTerminate: Bool) {
        guard terminationTask != nil else { return }
        terminationTask = nil
        terminationWatchdog?.cancel()
        terminationWatchdog = nil
        terminationWasPrepared = shouldTerminate
        sender.reply(toApplicationShouldTerminate: shouldTerminate)
    }
}
