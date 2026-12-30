import AppKit
import ApplicationServices
import Combine
import IOKit.hidsystem
import ServiceManagement
import SuperPrivilegedShared

final class SuperAppState: ObservableObject {
    static let shared = SuperAppState()

    @Published private var loginItemStatus: SMAppService.Status
    @Published private(set) var miniBrowserEnabled: Bool
    @Published private(set) var quickChatEnabled: Bool
    @Published private(set) var dictateEnabled: Bool
    @Published private(set) var dictateMicrophoneStatusText: String
    @Published private(set) var middleClickEnabled: Bool
    @Published private(set) var trackpadCornersEnabled: Bool
    @Published private(set) var stableMouseEnabled: Bool
    @Published private(set) var appWheelEnabled: Bool
    @Published private(set) var windowManagementEnabled: Bool
    @Published private(set) var brightScreenEnabled: Bool
    /// Reflects the kernel flag, or the requested state while a change is in flight.
    @Published private(set) var noSleepLidCloseEnabled: Bool {
        didSet {
            if !noSleepLidCloseEnabled {
                noSleepLidCloseDeadline = nil
            }
        }
    }
    @Published private(set) var noSleepLidCloseIsBusy: Bool
    /// When set, No Sleep turns itself off at this time (timed sessions from ⌃⌥⌘S).
    @Published private(set) var noSleepLidCloseDeadline: Date? {
        didSet {
            noSleepLidCloseDeadlineDidChange(from: oldValue)
        }
    }
    @Published private(set) var fanSpeedProfile: SMCFanProfile?
    @Published private(set) var maxFanSpeedIsBusy: Bool
    @Published private(set) var clipboardJSEnabled: Bool
    @Published private(set) var purePasteEnabled: Bool
    @Published private(set) var agentQuotaUsageEnabled: Bool
    @Published private(set) var preventAppleMusicEnabled: Bool
    @Published private(set) var monitorCopyFolderEnabled: Bool
    @Published private(set) var monitorCopyFolderPath: String?
    @Published private(set) var featurePermissionsGranted: Bool
    @Published private(set) var featurePermissionStatusText: String
    @Published private(set) var privilegedHelperStatusText: String
    @Published private(set) var privilegedHelperActionTitle: String?

    var maxFanSpeedEnabled: Bool { fanSpeedProfile == .maximum }
    var lowerFanSpeedEnabled: Bool { fanSpeedProfile == .lower }

    private let miniBrowserController: MiniBrowserController
    private let quickChatController: QuickChatController
    private let dictateController: DictateController
    private let globalHotKeyController: SuperGlobalHotKeyController
    private let middleClickController: MiddleClickController
    private let trackpadCornersController: TrackpadCornersController
    private let stableMouseController: StableMouseController
    private let appWheelController: AppWheelController
    private let windowManagementController: WindowManagementController
    private let brightScreenController: BrightScreenController
    private let brightScreenReminderController: BrightScreenReminderController
    private let noSleepLidCloseController: NoSleepLidCloseController
    private let noSleepLidCloseReminderController: NoSleepLidCloseReminderController
    private let maxFanSpeedController: MaxFanSpeedController
    private let maxFanSpeedReminderController: MaxFanSpeedReminderController
    private let clipboardJSController: ClipboardJSController
    private let purePasteController: PurePasteController
    private let folderCopyMonitorController: FolderCopyMonitorController
    private let musicLaunchBlockerController: MusicLaunchBlockerController
    private var permissionState: RequiredPermissionState
    private var permissionRefreshTimer: Timer?
    private var noSleepLidCloseRefreshTimer: Timer?
    private var noSleepLidCloseRefreshInFlight = false
    private var noSleepLidCloseStateRevision = UUID()
    private var noSleepLidCloseDeadlineTimer: Timer?
    /// The timer an unfinished off request replaced, restored if it fails.
    private var noSleepLidCloseDeadlineBeforeOff: Date?
    private var fanSpeedTask: Task<Void, Never>?
    private var settingsCancellables = Set<AnyCancellable>()
    private var noSleepLidCloseEnabledBySuper = false
    private var noSleepLidCloseLaunchCheckPending = true
    private var noSleepLidCloseLaunchCheckInProgress = false
    private var hasRequestedAccessibilityPermission = false
    private var hasRequestedInputMonitoringPermission = false
    private var hasRequestedPrivilegedHelperInstall = false
    private var privilegedHelperApprovalTimer: Timer?
    private var privilegedHelperStatusRefreshInFlight = false
    private var privilegedHelperStatusRefreshQueued = false
    private var isRelaunchingForPermissionTransition = false
    /// A timed No Sleep session's end, kept so it survives a restart.
    private let noSleepLidCloseDeadlineDefaultsKey = "noSleepLidCloseDeadline"
    private let miniBrowserDefaultsKey = "miniBrowserEnabled"
    private let quickChatDefaultsKey = "quickChatEnabled"
    private let dictateDefaultsKey = "dictateEnabled"
    private let middleClickDefaultsKey = "middleClickEnabled"
    private let trackpadCornersDefaultsKey = "trackpadCornersEnabled"
    private let stableMouseDefaultsKey = "stableMouseEnabled"
    private let appWheelDefaultsKey = "appWheelEnabled"
    private let windowManagementDefaultsKey = "windowManagementEnabled"
    private let brightScreenDefaultsKey = "brightScreenEnabled"
    private let clipboardJSDefaultsKey = "clipboardJSEnabled"
    private let purePasteDefaultsKey = "purePasteEnabled"
    private let agentQuotaUsageDefaultsKey = "agentQuotaUsageEnabled"
    private let preventAppleMusicDefaultsKey = "preventAppleMusicEnabled"
    private let monitorCopyFolderDefaultsKey = "monitorCopyFolderEnabled"
    private let monitorCopyFolderPathDefaultsKey = "monitorCopyFolderPath"

    var startsAtLogin: Bool {
        if case .enabled = loginItemStatus {
            return true
        }

        return false
    }

    init(
        miniBrowserController: MiniBrowserController = MiniBrowserController(),
        quickChatController: QuickChatController? = nil,
        dictateController: DictateController? = nil,
        globalHotKeyController: SuperGlobalHotKeyController = .shared,
        middleClickController: MiddleClickController = MiddleClickController(),
        trackpadCornersController: TrackpadCornersController = TrackpadCornersController(),
        stableMouseController: StableMouseController = StableMouseController(),
        appWheelController: AppWheelController = AppWheelController(),
        windowManagementController: WindowManagementController = WindowManagementController(),
        brightScreenController: BrightScreenController = BrightScreenController(),
        brightScreenReminderController: BrightScreenReminderController = BrightScreenReminderController(),
        noSleepLidCloseController: NoSleepLidCloseController = NoSleepLidCloseController(),
        noSleepLidCloseReminderController: NoSleepLidCloseReminderController = NoSleepLidCloseReminderController(),
        maxFanSpeedController: MaxFanSpeedController = MaxFanSpeedController(),
        maxFanSpeedReminderController: MaxFanSpeedReminderController = MaxFanSpeedReminderController(),
        clipboardJSController: ClipboardJSController = ClipboardJSController(),
        purePasteController: PurePasteController = PurePasteController(),
        folderCopyMonitorController: FolderCopyMonitorController = FolderCopyMonitorController(),
        musicLaunchBlockerController: MusicLaunchBlockerController? = nil
    ) {
        let initialPermissionState = Self.currentRequiredPermissionState()

        self.miniBrowserController = miniBrowserController
        self.quickChatController = quickChatController ?? QuickChatController()
        let dictateController = dictateController ?? DictateController()
        self.dictateController = dictateController
        self.globalHotKeyController = globalHotKeyController
        self.middleClickController = middleClickController
        self.trackpadCornersController = trackpadCornersController
        self.stableMouseController = stableMouseController
        self.appWheelController = appWheelController
        self.windowManagementController = windowManagementController
        self.brightScreenController = brightScreenController
        self.brightScreenReminderController = brightScreenReminderController
        self.noSleepLidCloseController = noSleepLidCloseController
        self.noSleepLidCloseReminderController = noSleepLidCloseReminderController
        self.maxFanSpeedController = maxFanSpeedController
        self.maxFanSpeedReminderController = maxFanSpeedReminderController
        self.clipboardJSController = clipboardJSController
        self.purePasteController = purePasteController
        self.folderCopyMonitorController = folderCopyMonitorController
        self.musicLaunchBlockerController = musicLaunchBlockerController ?? MusicLaunchBlockerController()
        self.permissionState = initialPermissionState
        self.featurePermissionsGranted = initialPermissionState.allGranted
        self.featurePermissionStatusText = initialPermissionState.menuStatusText
        self.privilegedHelperStatusText = SuperPrivilegedHelperClient.statusText
        self.privilegedHelperActionTitle = SuperPrivilegedHelperClient.actionTitle
        self.loginItemStatus = SMAppService.mainApp.status

        // Mini browser is session-only: always start closed on launch so it never
        // auto-opens after Super restarts or login. Hotkey/menu still toggle it during the session.
        self.miniBrowserEnabled = false
        UserDefaults.standard.set(false, forKey: miniBrowserDefaultsKey)

        // Off until turned on (SuperDefaultsMigration keeps earlier installs as they were).
        self.quickChatEnabled = UserDefaults.standard.bool(forKey: quickChatDefaultsKey)
        self.dictateEnabled = UserDefaults.standard.bool(forKey: dictateDefaultsKey)
        self.dictateMicrophoneStatusText = dictateController.microphoneAuthorizationStatusText

        self.middleClickEnabled = UserDefaults.standard.bool(forKey: middleClickDefaultsKey)
        self.trackpadCornersEnabled = UserDefaults.standard.bool(forKey: trackpadCornersDefaultsKey)
        self.stableMouseEnabled = UserDefaults.standard.bool(forKey: stableMouseDefaultsKey)
        self.appWheelEnabled = UserDefaults.standard.bool(forKey: appWheelDefaultsKey)

        self.windowManagementEnabled = UserDefaults.standard.bool(forKey: windowManagementDefaultsKey)

        self.brightScreenEnabled = UserDefaults.standard.bool(forKey: brightScreenDefaultsKey)

        self.purePasteEnabled = UserDefaults.standard.bool(forKey: purePasteDefaultsKey)

        // Starts off and locked until the launch check reads the kernel flag,
        // which may still be on from before a restart (`adoptLidSleepStateOnLaunch`).
        self.noSleepLidCloseEnabled = false
        self.noSleepLidCloseIsBusy = true
        self.fanSpeedProfile = nil
        self.maxFanSpeedIsBusy = false

        self.clipboardJSEnabled = UserDefaults.standard.bool(forKey: clipboardJSDefaultsKey)
        self.agentQuotaUsageEnabled = UserDefaults.standard.bool(forKey: agentQuotaUsageDefaultsKey)
        self.preventAppleMusicEnabled = UserDefaults.standard.bool(forKey: preventAppleMusicDefaultsKey)

        self.monitorCopyFolderEnabled = UserDefaults.standard.bool(forKey: monitorCopyFolderDefaultsKey)
        self.monitorCopyFolderPath = UserDefaults.standard.string(forKey: monitorCopyFolderPathDefaultsKey)

        SuperPrivilegedHelperClient.shared.setFanProfileInvalidationHandler { [weak self] in
            DispatchQueue.main.async {
                self?.fanProfileWasInvalidated()
            }
        }

        self.globalHotKeyController.delegate = self
        self.globalHotKeyController.onShortcutRecordingChanged = { [weak self] isRecording in
            self?.windowManagementController.setShortcutRecordingActive(isRecording)
            self?.dictateController.setShortcutRecordingActive(isRecording)
            self?.appWheelController.setShortcutRecordingActive(isRecording)
        }
        self.dictateController.onMicrophoneAuthorizationChanged = { [weak self] status in
            self?.dictateMicrophoneStatusText = status
        }
        let dictateShortcutPreferences = DictateShortcutPreferences.shared
        self.dictateController.setShortcut(dictateShortcutPreferences.shortcut)
        dictateShortcutPreferences.$shortcut
            .dropFirst()
            .sink { [weak self] shortcut in
                self?.dictateController.setShortcut(shortcut)
            }
            .store(in: &settingsCancellables)
        self.dictateController.setHandsFreeShortcut(
            dictateShortcutPreferences.handsFreeShortcut
        )
        dictateShortcutPreferences.$handsFreeShortcut
            .dropFirst()
            .sink { [weak self] shortcut in
                self?.dictateController.setHandsFreeShortcut(shortcut)
            }
            .store(in: &settingsCancellables)
        self.miniBrowserController.onCloseShortcut = { [weak self] in
            self?.disableMiniBrowserFromWindow()
        }
        self.brightScreenReminderController.onDisableRequested = { [weak self] in
            self?.setBrightScreenEnabled(false)
        }
        self.brightScreenReminderController.onSnoozeRequested = { [weak self] in
            self?.snoozeBrightScreenReminder()
        }
        self.trackpadCornersController.onDoubleTap = { [weak self] corner in
            let action = SuperSettings.shared.trackpadCornerActions[corner] ?? .disabled
            SuperLog.info("trackpad corner double-tapped; corner=\(corner.rawValue); action=\(action.rawValue)")
            self?.perform(action)
        }
        self.noSleepLidCloseReminderController.onDisableRequested = { [weak self] in
            self?.setNoSleepLidCloseEnabled(false)
        }
        self.noSleepLidCloseReminderController.onSnoozeRequested = { [weak self] in
            self?.snoozeNoSleepLidCloseReminder()
        }
        self.maxFanSpeedReminderController.onDisableRequested = { [weak self] in
            self?.restoreAutomaticFanControl()
        }
        self.maxFanSpeedReminderController.onSnoozeRequested = { [weak self] in
            self?.snoozeMaxFanSpeedReminder()
        }

        let settings = SuperSettings.shared
        self.brightScreenReminderController.setInitialReminderDelay(
            settings.brightScreenReminderDelay.timeInterval
        )
        self.noSleepLidCloseReminderController.setInitialReminderDelay(
            settings.noSleepLidCloseReminderDelay.timeInterval
        )
        self.noSleepLidCloseReminderController.setNoSleepEnabled(false)
        self.maxFanSpeedReminderController.setInitialReminderDelay(
            settings.maxFanSpeedReminderDelay.timeInterval
        )
        self.maxFanSpeedReminderController.setMaxFanSpeedEnabled(false)
        self.clipboardJSController.setScript(settings.clipboardJSScript)
        self.purePasteController.setStripLeadingTrailingNewlines(settings.purePasteStripNewlines)
        self.purePasteController.setStripLeadingTrailingSpaces(settings.purePasteStripSpaces)
        self.purePasteController.setAutomaticallyPurify(settings.purePasteAutomaticallyPurify)
        self.purePasteController.setConvertHEICImages(settings.purePasteConvertHEICImages)
        settings.$trackpadCornerActions
            .combineLatest(settings.$trackpadCornerSize)
            .sink { [weak self] actions, size in
                self?.trackpadCornersController.layout = SuperSettings.trackpadCornerLayout(actions: actions, size: size)
            }
            .store(in: &settingsCancellables)
        settings.$brightScreenReminderDelay
            .dropFirst()
            .sink { [weak self] delay in
                self?.brightScreenReminderController.setInitialReminderDelay(delay.timeInterval)
            }
            .store(in: &settingsCancellables)
        settings.$noSleepLidCloseReminderDelay
            .dropFirst()
            .sink { [weak self] delay in
                self?.noSleepLidCloseReminderController.setInitialReminderDelay(delay.timeInterval)
            }
            .store(in: &settingsCancellables)
        settings.$maxFanSpeedReminderDelay
            .dropFirst()
            .sink { [weak self] delay in
                self?.maxFanSpeedReminderController.setInitialReminderDelay(delay.timeInterval)
            }
            .store(in: &settingsCancellables)
        settings.$clipboardJSScript
            .dropFirst()
            .sink { [weak self] script in
                self?.clipboardJSController.setScript(script)
            }
            .store(in: &settingsCancellables)
        settings.$purePasteStripNewlines
            .dropFirst()
            .sink { [weak self] strip in
                self?.purePasteController.setStripLeadingTrailingNewlines(strip)
            }
            .store(in: &settingsCancellables)
        settings.$purePasteStripSpaces
            .dropFirst()
            .sink { [weak self] strip in
                self?.purePasteController.setStripLeadingTrailingSpaces(strip)
            }
            .store(in: &settingsCancellables)
        settings.$purePasteAutomaticallyPurify
            .dropFirst()
            .sink { [weak self] automaticallyPurify in
                self?.purePasteController.setAutomaticallyPurify(automaticallyPurify)
                // Register/unregister the paste-action hotkey with auto-purify mode.
                self?.globalHotKeyController.shortcutsDidChange()
            }
            .store(in: &settingsCancellables)
        settings.$purePasteConvertHEICImages
            .dropFirst()
            .sink { [weak self] convert in
                self?.purePasteController.setConvertHEICImages(convert)
            }
            .store(in: &settingsCancellables)

        SuperLog.info(
            """
            app state initialized; bundleIdentifier=\(Bundle.main.bundleIdentifier ?? "unknown"); executablePath=\(Bundle.main.executablePath ?? "unknown"); processIdentifier=\(ProcessInfo.processInfo.processIdentifier); osVersion=\(ProcessInfo.processInfo.operatingSystemVersionString); loginItemStatus=\(loginItemStatus.logDescription); privilegedHelper=\(privilegedHelperStatusText); permissions=\(initialPermissionState.logDescription); miniBrowserEnabled=\(miniBrowserEnabled); quickChatEnabled=\(quickChatEnabled); dictateEnabled=\(dictateEnabled); middleClickEnabled=\(middleClickEnabled); trackpadCornersEnabled=\(trackpadCornersEnabled); stableMouseEnabled=\(stableMouseEnabled); windowManagementEnabled=\(windowManagementEnabled); brightScreenEnabled=\(brightScreenEnabled); noSleepLidCloseEnabled=\(noSleepLidCloseEnabled); maxFanSpeedEnabled=\(maxFanSpeedEnabled); clipboardJSEnabled=\(clipboardJSEnabled); purePasteEnabled=\(purePasteEnabled); agentQuotaUsageEnabled=\(agentQuotaUsageEnabled); monitorCopyFolderEnabled=\(monitorCopyFolderEnabled)
            """
        )

        // Register global hotkeys and activate features after the app run loop is up.
        // Carbon hotkeys registered during SuperAppState.init (before NSApplication is ready)
        // can appear registered but never fire.
        DispatchQueue.main.async { [weak self] in
            self?.adoptLidSleepStateOnLaunch()
            self?.requestRequiredPermissionsIfNeeded()
            self?.applyFeatureActivation(reason: "launch")
            self?.globalHotKeyController.start()
            self?.schedulePermissionRefresh()
            self?.scheduleNoSleepLidCloseRefresh()
            self?.refreshPrivilegedHelperStatus()
            self?.requestPrivilegedHelperInstallIfReady()
            FinderSyncExtensionSupport.enableIfNeeded()
            ContextMenuAirDropService.shared.start()
            ContextMenuTranscribeService.shared.start()
            FeatureStatusItems.shared.start()
            if let self {
                AgentQuotaUsageController.shared.setEnabled(self.agentQuotaUsageEnabled)
            }
        }
    }

    func setStartsAtLogin(_ shouldStartAtLogin: Bool) {
        SuperLog.info("start-at-login toggle requested; shouldStartAtLogin=\(shouldStartAtLogin); currentStatus=\(SMAppService.mainApp.status.logDescription)")

        do {
            if shouldStartAtLogin {
                try registerLoginItemIfNeeded()
            } else {
                try unregisterLoginItemIfNeeded()
            }
        } catch {
            SuperLog.error("could not update the login item", error: error)
        }

        refreshLoginItemStatus()
        SuperLog.info("start-at-login status refreshed; status=\(loginItemStatus.logDescription)")
    }

    func setMiniBrowserEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "mini browser") else {
            return
        }

        SuperLog.info("mini browser toggle requested; isEnabled=\(isEnabled)")
        miniBrowserEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: miniBrowserDefaultsKey)
        miniBrowserController.setVisible(isEnabled)
    }

    func setQuickChatEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "Quick Chat") else {
            return
        }

        SuperLog.info("Quick Chat toggle requested; isEnabled=\(isEnabled)")
        quickChatEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: quickChatDefaultsKey)
        quickChatController.setEnabled(isEnabled)
    }

    func setDictateEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "Dictate") else { return }
        SuperLog.info("Dictate toggle requested; isEnabled=\(isEnabled)")
        dictateEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: dictateDefaultsKey)
        dictateController.setEnabled(isEnabled && featurePermissionsGranted)
        if isEnabled {
            dictateController.requestMicrophoneAccess()
        }
    }

    func openQuickChat() {
        guard quickChatEnabled else {
            SuperLog.info("Quick Chat open requested while disabled")
            return
        }

        SuperLog.info("Quick Chat open requested from menu")
        quickChatController.show()
    }

    func setMiddleClickEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "middle click") else {
            return
        }

        SuperLog.info("middle click toggle requested; isEnabled=\(isEnabled)")
        middleClickEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: middleClickDefaultsKey)
        middleClickController.setEnabled(isEnabled)
    }

    func setTrackpadCornersEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "trackpad corners") else {
            return
        }

        SuperLog.info("trackpad corners toggle requested; isEnabled=\(isEnabled)")
        trackpadCornersEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: trackpadCornersDefaultsKey)
        trackpadCornersController.setEnabled(isEnabled)
    }

    func setStableMouseEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "stable mouse") else {
            return
        }

        SuperLog.info("stable mouse toggle requested; isEnabled=\(isEnabled)")
        stableMouseEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: stableMouseDefaultsKey)
        stableMouseController.setEnabled(isEnabled)
    }

    func setAppWheelEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "App Wheel") else {
            return
        }

        SuperLog.info("App Wheel toggle requested; isEnabled=\(isEnabled)")
        appWheelEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: appWheelDefaultsKey)
        appWheelController.setEnabled(isEnabled)
    }

    func setWindowManagementEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "window management") else {
            return
        }

        SuperLog.info("window management toggle requested; isEnabled=\(isEnabled)")
        windowManagementEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: windowManagementDefaultsKey)
        windowManagementController.setEnabled(isEnabled)
    }

    /// Extra brightness only needs CoreGraphics/Metal display access; it is not gated on
    /// Accessibility / Input Monitoring like the other Super features.
    func setBrightScreenEnabled(_ isEnabled: Bool) {
        SuperLog.info("extra brightness toggle requested; isEnabled=\(isEnabled)")
        brightScreenEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: brightScreenDefaultsKey)
        brightScreenController.setEnabled(isEnabled)
        brightScreenReminderController.setBrightScreenEnabled(isEnabled)
        MenuBarConfirmationPopover.shared.show(
            feature: "Extra brightness",
            isEnabled: isEnabled
        )
    }

    func setClipboardJSEnabled(_ isEnabled: Bool) {
        SuperLog.info("Clipboard JS toggle requested; isEnabled=\(isEnabled)")
        clipboardJSEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: clipboardJSDefaultsKey)
        clipboardJSController.setEnabled(isEnabled)
    }

    /// Needs no Accessibility / Input Monitoring: it only reads the Codex and
    /// Claude Code logins and calls their usage endpoints.
    func setAgentQuotaUsageEnabled(_ isEnabled: Bool) {
        SuperLog.info("agent quota usage toggle requested; isEnabled=\(isEnabled)")
        agentQuotaUsageEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: agentQuotaUsageDefaultsKey)
        AgentQuotaUsageController.shared.setEnabled(isEnabled)
        // Register/unregister ⌥A with the feature toggle.
        globalHotKeyController.shortcutsDidChange()
    }

    func setPreventAppleMusicEnabled(_ isEnabled: Bool) {
        preventAppleMusicEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: preventAppleMusicDefaultsKey)
        musicLaunchBlockerController.setEnabled(isEnabled)
    }

    func runClipboardJSTest(
        script: String,
        input: String,
        completion: @escaping (Result<String, ClipboardJavaScriptError>) -> Void
    ) {
        clipboardJSController.runTest(
            script: script,
            input: input,
            completion: completion
        )
    }

    func setPurePasteEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "pure paste") else {
            return
        }

        SuperLog.info("pure paste toggle requested; isEnabled=\(isEnabled)")
        purePasteEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: purePasteDefaultsKey)
        purePasteController.setEnabled(isEnabled)
        // Register/unregister the paste-action hotkey with the feature toggle.
        globalHotKeyController.shortcutsDidChange()
    }

    func setMaxFanSpeedEnabled(_ isEnabled: Bool) {
        if isEnabled {
            setFanSpeedProfile(.maximum)
        } else if maxFanSpeedEnabled {
            setFanSpeedProfile(nil)
        }
    }

    func setLowerFanSpeedEnabled(_ isEnabled: Bool) {
        if isEnabled {
            setFanSpeedProfile(.lower)
        } else if lowerFanSpeedEnabled {
            setFanSpeedProfile(nil)
        }
    }

    func restoreAutomaticFanControl() {
        guard maxFanSpeedEnabled || lowerFanSpeedEnabled else { return }
        setFanSpeedProfile(nil)
    }

    private func setFanSpeedProfile(_ profile: SMCFanProfile?) {
        let currentProfile = fanSpeedProfile
        guard currentProfile != profile else {
            return
        }

        SuperLog.info("fan speed profile requested; profile=\(profile.map { String($0.rawValue) } ?? "automatic")")
        // Publish the requested state before waiting for helper approval or RPM
        // verification, so the menu checkmark and temporary icon react together.
        fanSpeedProfile = profile

        // Show feedback immediately; the privileged round trip (and the fan
        // ramp that follows it) takes seconds the user should not wait on.
        let displayedProfile = profile ?? currentProfile
        let featureName = displayedProfile == .lower ? "Lower fan speed" : "Max fan speed"
        MenuBarConfirmationPopover.shared.show(
            feature: featureName,
            isEnabled: profile != nil
        )

        // Shortcuts can replace the desired mode while hardware is still
        // ramping. Keep one worker and let it apply the latest selection next.
        guard !maxFanSpeedIsBusy else {
            SuperLog.info("fan speed change queued behind the current hardware operation")
            return
        }
        maxFanSpeedIsBusy = true
        let controller = maxFanSpeedController
        fanSpeedTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while true {
                let applyingProfile = self.fanSpeedProfile
                let failure: Error? = await Task.detached(priority: .userInitiated) {
                    do {
                        switch applyingProfile {
                        case .lower:
                            try controller.applySafeLowerSpeed()
                        case .maximum:
                            try controller.applySafeMaximum()
                        case nil:
                            try controller.restoreAutomatic()
                        }
                        SuperLog.info("fan speed privileged change succeeded; profile=\(applyingProfile.map { String($0.rawValue) } ?? "automatic")")
                        return nil
                    } catch {
                        SuperLog.error("fan speed privileged change failed", error: error)
                        return error
                    }
                }.value

                // A completion belongs to the command that started it, not to
                // a newer shortcut selection (or a safety invalidation).
                if self.fanSpeedProfile != applyingProfile {
                    continue
                }
                // Off ends the requested hold even if recovery needs more retries.
                if failure != nil, applyingProfile != nil {
                    // Failed manual-mode changes roll back to automatic in the helper.
                    self.fanSpeedProfile = nil
                }
                self.maxFanSpeedReminderController.setMaxFanSpeedEnabled(self.fanSpeedProfile != nil)
                self.maxFanSpeedIsBusy = false
                self.fanSpeedTask = nil
                self.refreshPrivilegedHelperStatus()
                if let failure {
                    // The popover already claimed success; don't leave it up beside the error alert.
                    MenuBarConfirmationPopover.shared.dismiss()
                    // runModal alerts from a background menu-bar app stay
                    // hidden behind other windows unless activated first.
                    NSApp.activate(ignoringOtherApps: true)
                    self.presentMaxFanSpeedError(failure)
                }
                return
            }
        }
    }

    private func presentMaxFanSpeedError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Self.isPrivilegedHelperApprovalError(error)
            ? "Allow Super’s privileged helper"
            : "Could not change fan speed"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func fanProfileWasInvalidated() {
        guard maxFanSpeedEnabled || lowerFanSpeedEnabled || maxFanSpeedIsBusy else { return }
        SuperLog.warning("manual fan profile was invalidated; reflecting automatic control")
        fanSpeedProfile = nil
        maxFanSpeedReminderController.setMaxFanSpeedEnabled(false)
        MenuBarConfirmationPopover.shared.dismiss()
        if fanSpeedTask == nil {
            maxFanSpeedIsBusy = false
        }
    }

    private func presentNoSleepLidCloseError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Self.isPrivilegedHelperApprovalError(error)
            ? "Allow Super’s privileged helper"
            : "Could not change lid-close sleep"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func presentPrivilegedHelperError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not install privileged helper"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Reading the status re-verifies Super's code signature, which takes most
    /// of a second. Keep that off the main thread: it runs after every fan and
    /// No Sleep change, and shortcuts pressed meanwhile would have to wait.
    func refreshPrivilegedHelperStatus() {
        guard !privilegedHelperStatusRefreshInFlight else {
            privilegedHelperStatusRefreshQueued = true
            return
        }
        privilegedHelperStatusRefreshInFlight = true
        Task.detached(priority: .utility) { [weak self] in
            let status = SuperPrivilegedHelperClient.registrationStatus
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.privilegedHelperStatusRefreshInFlight = false
                self.applyPrivilegedHelperStatus(status)
                if self.privilegedHelperStatusRefreshQueued {
                    self.privilegedHelperStatusRefreshQueued = false
                    self.refreshPrivilegedHelperStatus()
                }
            }
        }
    }

    private func applyPrivilegedHelperStatus(_ status: SMAppService.Status) {
        let statusText = SuperPrivilegedHelperClient.statusText(for: status)
        if privilegedHelperStatusText != statusText {
            privilegedHelperStatusText = statusText
        }
        let actionTitle = SuperPrivilegedHelperClient.actionTitle(for: status)
        if privilegedHelperActionTitle != actionTitle {
            privilegedHelperActionTitle = actionTitle
        }

        if status == .requiresApproval {
            startPrivilegedHelperApprovalPolling()
        } else if status == .enabled, privilegedHelperApprovalTimer != nil {
            SuperLog.info("privileged helper approval detected while polling")
            stopPrivilegedHelperApprovalPolling()
        }
    }

    private func startPrivilegedHelperApprovalPolling() {
        guard privilegedHelperApprovalTimer == nil else {
            return
        }
        SuperLog.info("started privileged helper approval polling")
        privilegedHelperApprovalTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshPrivilegedHelperStatus()
        }
    }

    private func stopPrivilegedHelperApprovalPolling() {
        privilegedHelperApprovalTimer?.invalidate()
        privilegedHelperApprovalTimer = nil
    }

    private static func isPrivilegedHelperApprovalError(_ error: Error) -> Bool {
        if let helperError = error as? SuperPrivilegedHelperError {
            if case .requiresApproval = helperError {
                return true
            }
        }
        return SuperPrivilegedHelperClient.registrationStatus == .requiresApproval
    }

    /// Turns No Sleep on for a picked duration, or indefinitely for `∞`.
    /// Picking again while it is on replaces the current timer. The timer
    /// popover shows its own confirmation, so it passes `showsConfirmation:
    /// false`. False until the launch state is known.
    @discardableResult
    func startNoSleepLidCloseTimer(_ duration: NoSleepTimerDuration, showsConfirmation: Bool = true) -> Bool {
        guard !noSleepLidCloseLaunchCheckPending else {
            SuperLog.info("no sleep lid close timer ignored until the launch state is known")
            NSSound.beep()
            return false
        }

        SuperLog.info("no sleep lid close timer requested; duration=\(duration.shortLabel)")
        let detail: String?
        if let interval = duration.timeInterval {
            noSleepLidCloseDeadline = Date().addingTimeInterval(interval)
            detail = "for \(duration.shortLabel)"
        } else {
            noSleepLidCloseDeadline = nil
            detail = nil
        }
        setNoSleepLidCloseEnabled(
            true,
            confirmationDetail: detail,
            confirmWhenUnchanged: true,
            showsConfirmation: showsConfirmation
        )
        return true
    }

    /// Shows the requested state immediately and applies it in the background.
    /// Pressing again before that finishes replaces the request.
    func setNoSleepLidCloseEnabled(
        _ isEnabled: Bool,
        confirmationDetail: String? = nil,
        confirmWhenUnchanged: Bool = false,
        showsConfirmation: Bool = true
    ) {
        guard !noSleepLidCloseLaunchCheckPending else {
            SuperLog.info("no sleep lid close toggle ignored until the launch state is known")
            return
        }

        let previousEnabled = noSleepLidCloseEnabled
        if isEnabled {
            noSleepLidCloseDeadlineBeforeOff = nil
        } else if previousEnabled {
            noSleepLidCloseDeadlineBeforeOff = noSleepLidCloseDeadline
        }
        noSleepLidCloseStateRevision = UUID()
        noSleepLidCloseEnabled = isEnabled
        if showsConfirmation, previousEnabled != isEnabled || confirmWhenUnchanged {
            MenuBarConfirmationPopover.shared.show(
                feature: "No sleep on lid close",
                isEnabled: isEnabled,
                detail: isEnabled ? confirmationDetail : nil
            )
        }

        // One worker at a time; it applies the latest request before it ends.
        guard !noSleepLidCloseIsBusy else {
            SuperLog.info("no sleep lid close change queued behind the current one; isEnabled=\(isEnabled)")
            return
        }
        noSleepLidCloseIsBusy = true
        Task { @MainActor [weak self] in
            await self?.applyRequestedNoSleepLidCloseState(previousState: previousEnabled)
        }
    }

    private func applyRequestedNoSleepLidCloseState(previousState: Bool) async {
        let controller = noSleepLidCloseController
        var lastKnownState = previousState
        while true {
            let requested = noSleepLidCloseEnabled
            let fallbackState = lastKnownState
            // pmset reads take ~100ms and helper calls longer; keep them off
            // the main thread so the toggle reacts instantly.
            let change = await Task.detached(priority: .userInitiated) {
                controller.applySleepDisabled(requested, fallbackState: fallbackState)
            }.value
            lastKnownState = change.state

            if let readFailure = change.readFailure {
                SuperLog.error("could not read no sleep lid close state before toggle", error: readFailure)
            }
            if change.wasAlreadyApplied {
                SuperLog.info("no sleep lid close already at requested state; isEnabled=\(requested)")
            } else {
                SuperLog.info("no sleep lid close toggle requested; isEnabled=\(requested); currentlyEnabled=\(change.stateBefore.map { String($0) } ?? "unknown")")
                if let failure = change.failure {
                    SuperLog.error("no sleep lid close privileged change failed", error: failure)
                } else {
                    SuperLog.info("no sleep lid close privileged change succeeded; requested=\(requested)")
                }
                if !change.state {
                    noSleepLidCloseEnabledBySuper = false
                } else if change.failure == nil || (requested && change.stateBefore != true) {
                    noSleepLidCloseEnabledBySuper = true
                }
            }

            // The result belongs to the request that started it, not to a
            // newer press.
            if noSleepLidCloseEnabled != requested {
                continue
            }

            if noSleepLidCloseEnabled != change.state {
                noSleepLidCloseEnabled = change.state
            }
            if change.failure != nil, !requested, change.state,
               let deadline = noSleepLidCloseDeadlineBeforeOff, deadline > Date() {
                // An unsuccessful off request must not discard a live timer.
                noSleepLidCloseDeadline = deadline
            }
            noSleepLidCloseDeadlineBeforeOff = nil
            noSleepLidCloseReminderController.setNoSleepEnabled(change.state)
            noSleepLidCloseIsBusy = false
            if !change.wasAlreadyApplied {
                refreshPrivilegedHelperStatus()
            }
            if let failure = change.failure {
                MenuBarConfirmationPopover.shared.dismiss()
                // runModal alerts from a background menu-bar app stay
                // hidden behind other windows unless activated first.
                NSApp.activate(ignoringOtherApps: true)
                presentNoSleepLidCloseError(failure)
            }
            return
        }
    }

    func installPrivilegedHelper(presentError: Bool = true) {
        SuperLog.info("privileged helper install requested; status=\(SuperPrivilegedHelperClient.registrationStatus.privilegedHelperLogDescription)")
        startPrivilegedHelperApprovalPolling()
        NSApp.activate(ignoringOtherApps: true)
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try SuperPrivilegedHelperClient.shared.installOrOpenSettings()
                SuperLog.info("privileged helper install finished; status=\(SuperPrivilegedHelperClient.registrationStatus.privilegedHelperLogDescription)")
            } catch {
                SuperLog.error("privileged helper install failed", error: error)
                let stillWaiting = Self.isPrivilegedHelperApprovalError(error)
                if presentError, !stillWaiting {
                    await MainActor.run {
                        self?.presentPrivilegedHelperError(error)
                    }
                } else if stillWaiting {
                    SuperLog.info("still waiting for privileged helper approval; will keep polling")
                }
            }
            await MainActor.run {
                self?.refreshPrivilegedHelperStatus()
            }
        }
    }

    /// After Input Monitoring and Accessibility are both granted, ask once to install
    /// the privileged helper. Never stacks on top of those permission prompts.
    private func requestPrivilegedHelperInstallIfReady() {
        guard featurePermissionsGranted else {
            return
        }
        guard !isRelaunchingForPermissionTransition else {
            return
        }
        guard !hasRequestedPrivilegedHelperInstall else {
            return
        }

        refreshPrivilegedHelperStatus()
        guard SuperPrivilegedHelperClient.needsUserAction else {
            SuperLog.info("privileged helper already installed; skipping launch prompt")
            return
        }

        if SuperPrivilegedHelperClient.registrationStatus == .requiresApproval {
            SuperLog.info("privileged helper already waiting for Login Items approval; polling")
            hasRequestedPrivilegedHelperInstall = true
            startPrivilegedHelperApprovalPolling()
            return
        }

        hasRequestedPrivilegedHelperInstall = true
        SuperLog.info("scheduling privileged helper install prompt after required permissions")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            self?.presentPrivilegedHelperInstallPromptIfNeeded()
        }
    }

    private func presentPrivilegedHelperInstallPromptIfNeeded() {
        guard featurePermissionsGranted else {
            hasRequestedPrivilegedHelperInstall = false
            SuperLog.info("privileged helper install prompt deferred because required permissions were revoked")
            return
        }
        guard !isRelaunchingForPermissionTransition else {
            hasRequestedPrivilegedHelperInstall = false
            return
        }

        refreshPrivilegedHelperStatus()
        guard SuperPrivilegedHelperClient.needsUserAction else {
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Install Super’s privileged helper?"
        alert.informativeText = SuperPrivilegedHelperClient.installPromptDescription
        alert.addButton(withTitle: "Install…")
        alert.addButton(withTitle: "Later")
        SuperLog.info("presenting privileged helper install prompt")
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else {
            SuperLog.info("privileged helper install prompt deferred by user")
            return
        }

        installPrivilegedHelper(presentError: true)
    }

    func prepareForTermination() async -> Bool {
        SuperLog.info("app preparing for termination")
        FeatureStatusItems.shared.stop()
        quickChatController.prepareForTermination()
        clipboardJSController.setEnabled(false)
        purePasteController.setEnabled(false)
        dictateController.beginPreparingForTermination()
        stableMouseController.prepareForTermination()
        brightScreenController.prepareForTermination()
        if let fanSpeedTask {
            await fanSpeedTask.value
            self.fanSpeedTask = nil
        }
        // Restore via the already-installed helper. Do not register here — a
        // Touch ID sheet would hang app termination. The daemon also restores
        // fans if Super is killed before this runs.
        if maxFanSpeedEnabled || lowerFanSpeedEnabled {
            SuperLog.info("restoring automatic fan control on termination")
            let restored = maxFanSpeedController.tryRestoreWithoutPrompt()
            if restored {
                fanSpeedProfile = nil
                maxFanSpeedReminderController.setMaxFanSpeedEnabled(false)
            } else {
                SuperLog.warning("fans may still be at maximum after Super quit; the privileged helper will restore them if it is running")
            }
        }

        if noSleepLidCloseEnabledBySuper && noSleepLidCloseController.isSleepDisabled() {
            SuperLog.info("restoring lid sleep on termination (non-interactive)")
            let restored = noSleepLidCloseController.tryRestoreSleepWithoutPrompt()
            if restored {
                noSleepLidCloseEnabled = false
                noSleepLidCloseEnabledBySuper = false
                noSleepLidCloseReminderController.setNoSleepEnabled(false)
            }
            if !restored {
                SuperLog.warning("SleepDisabled still on after Super quit; toggle No Sleep off from Super or reinstall the privileged helper")
            }
        }

        let purePasteIsSafe = await purePasteController.prepareForTermination()
        let dictateIsSafe = await dictateController.prepareForTermination()
        guard purePasteIsSafe, dictateIsSafe else {
            SuperLog.warning(
                "app termination cancelled because a preserved clipboard could not yet be restored"
            )
            FeatureStatusItems.shared.start()
            applyFeatureActivation(reason: "termination cancelled for clipboard recovery")
            return false
        }
        musicLaunchBlockerController.setEnabled(false)
        return true
    }

    func openLogFile() {
        SuperLog.info("open log file requested; path=\(SuperLog.logFileURL.path)")
        NSWorkspace.shared.open(SuperLog.logFileURL)
    }

    func revealLogFile() {
        SuperLog.info("reveal log file requested; path=\(SuperLog.logFileURL.path)")
        NSWorkspace.shared.activateFileViewerSelecting([SuperLog.logFileURL])
    }

    func openMicrophonePrivacySettings() {
        openPrivacySettings(anchor: "Privacy_Microphone")
    }

    private func openPrivacySettings(anchor: String) {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)",
            "x-apple.systempreferences:com.apple.preference.security?\(anchor)",
        ]
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) {
                SuperLog.info("opened privacy settings; anchor=\(anchor); url=\(candidate)")
                return
            }
        }

        let settingsURL = URL(fileURLWithPath: "/System/Applications/System Settings.app")
        if !NSWorkspace.shared.open(settingsURL) {
            SuperLog.error("could not open System Settings")
        }
    }

    func copyLatestLog() {
        let logFileURL = SuperLog.latestLogFileURL()

        do {
            let contents = try String(contentsOf: logFileURL, encoding: .utf8)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(contents, forType: .string)
            SuperLog.info("copy latest log requested; path=\(logFileURL.path); characterCount=\(contents.count)")
        } catch {
            SuperLog.error("could not copy latest log; path=\(logFileURL.path)", error: error)
        }
    }

    func clearLogs() {
        do {
            try SuperLog.clearAllLogs()
        } catch {
            SuperLog.error("could not clear logs", error: error)
        }
    }

    var hasMonitorCopyFolder: Bool {
        monitorCopyFolderPath != nil
    }

    func setMonitorCopyFolderEnabled(_ isEnabled: Bool) {
        guard canSetFeatureEnabled(isEnabled, featureName: "monitor copy folder") else {
            return
        }

        SuperLog.info("monitor copy folder toggle requested; isEnabled=\(isEnabled)")

        if isEnabled {
            guard let path = monitorCopyFolderPath else {
                // No folder chosen yet; nothing to monitor.
                SuperLog.error("cannot enable monitor copy folder because no folder has been chosen")
                monitorCopyFolderEnabled = false
                objectWillChange.send()
                return
            }

            folderCopyMonitorController.startWatching(URL(fileURLWithPath: path))
            monitorCopyFolderEnabled = true
            UserDefaults.standard.set(true, forKey: monitorCopyFolderDefaultsKey)
        } else {
            folderCopyMonitorController.stopWatching()
            monitorCopyFolderEnabled = false
            UserDefaults.standard.set(false, forKey: monitorCopyFolderDefaultsKey)
        }
    }

    func chooseMonitorCopyFolder() {
        guard canSetFeatureEnabled(true, featureName: "monitor copy folder") else {
            return
        }

        SuperLog.info("monitor copy folder choose folder requested")

        guard let folder = folderCopyMonitorController.promptForFolder() else {
            return
        }

        monitorCopyFolderPath = folder.path
        UserDefaults.standard.set(folder.path, forKey: monitorCopyFolderPathDefaultsKey)

        // Choosing a folder automatically enables monitoring (and switches the
        // watcher to the newly chosen folder).
        folderCopyMonitorController.startWatching(folder)
        monitorCopyFolderEnabled = true
        UserDefaults.standard.set(true, forKey: monitorCopyFolderDefaultsKey)
    }

    func clearMonitorCopyFolder() {
        SuperLog.info("monitor copy folder clear selected folder requested")

        folderCopyMonitorController.stopWatching()
        monitorCopyFolderEnabled = false
        monitorCopyFolderPath = nil
        UserDefaults.standard.set(false, forKey: monitorCopyFolderDefaultsKey)
        UserDefaults.standard.removeObject(forKey: monitorCopyFolderPathDefaultsKey)
    }

    private func restoreFolderCopyMonitorIfNeeded() {
        guard let path = monitorCopyFolderPath else {
            if monitorCopyFolderEnabled {
                SuperLog.error("monitor copy folder was enabled but no saved folder path was found; disabling")
                monitorCopyFolderEnabled = false
                UserDefaults.standard.set(false, forKey: monitorCopyFolderDefaultsKey)
            }
            return
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            SuperLog.error("monitor copy folder saved path no longer exists; clearing; path=\(path)")
            monitorCopyFolderEnabled = false
            monitorCopyFolderPath = nil
            UserDefaults.standard.set(false, forKey: monitorCopyFolderDefaultsKey)
            UserDefaults.standard.removeObject(forKey: monitorCopyFolderPathDefaultsKey)
            return
        }

        guard monitorCopyFolderEnabled else {
            return
        }

        SuperLog.info("restoring monitor copy folder after launch; path=\(path)")
        folderCopyMonitorController.startWatching(URL(fileURLWithPath: path))
    }

    private func canSetFeatureEnabled(_ isEnabled: Bool, featureName: String) -> Bool {
        guard isEnabled, !featurePermissionsGranted else {
            return true
        }

        SuperLog.info("blocked feature enable until required permissions are granted; feature=\(featureName); permissions=\(permissionState.logDescription)")
        requestRequiredPermissionsIfNeeded()
        return false
    }

    private func applyFeatureActivation(reason: String) {
        SuperLog.info("app state applying feature activation; reason=\(reason); permissionsGranted=\(featurePermissionsGranted); dictateEnabled=\(dictateEnabled); stableMouseEnabled=\(stableMouseEnabled); brightScreenEnabled=\(brightScreenEnabled); clipboardJSEnabled=\(clipboardJSEnabled)")

        // These features do not require Accessibility / Input Monitoring.
        brightScreenController.setEnabled(brightScreenEnabled)
        brightScreenReminderController.setBrightScreenEnabled(brightScreenEnabled)
        clipboardJSController.setEnabled(clipboardJSEnabled)
        musicLaunchBlockerController.setEnabled(preventAppleMusicEnabled)

        guard featurePermissionsGranted else {
            // Revoking permissions must also remove any live mouse profile immediately.
            stableMouseController.setEnabled(false)
            miniBrowserController.setVisible(false)
            quickChatController.setEnabled(false)
            dictateController.setEnabled(false)
            middleClickController.setEnabled(false)
            trackpadCornersController.setEnabled(false)
            appWheelController.setEnabled(false)
            windowManagementController.setEnabled(false)
            purePasteController.setEnabled(false)
            folderCopyMonitorController.stopWatching()
            globalHotKeyController.shortcutsDidChange()
            return
        }

        stableMouseController.setEnabled(stableMouseEnabled)
        miniBrowserController.setVisible(miniBrowserEnabled)
        quickChatController.setEnabled(quickChatEnabled)
        dictateController.setEnabled(dictateEnabled)
        if dictateEnabled {
            dictateController.requestMicrophoneAccess()
        }
        middleClickController.setEnabled(middleClickEnabled)
        trackpadCornersController.setEnabled(trackpadCornersEnabled)
        appWheelController.setEnabled(appWheelEnabled)
        windowManagementController.setEnabled(windowManagementEnabled)
        purePasteController.setEnabled(purePasteEnabled)
        globalHotKeyController.shortcutsDidChange()
        restoreFolderCopyMonitorIfNeeded()
    }

    func applicationDidResignActive() {
        quickChatController.applicationDidResignActive()
    }

    private func disableMiniBrowserFromWindow() {
        guard miniBrowserEnabled else {
            return
        }

        SuperLog.info("mini browser window requested disable")
        setMiniBrowserEnabled(false)
    }

    private func schedulePermissionRefresh() {
        permissionRefreshTimer?.invalidate()
        permissionRefreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshRequiredPermissions()
        }
    }

    private func scheduleNoSleepLidCloseRefresh() {
        noSleepLidCloseRefreshTimer?.invalidate()
        // Keep the menu checkmark aligned with the real kernel flag (e.g. if something
        // else changes `pmset`, or a timed external tool clears SleepDisabled).
        // pmset reads take ~100ms: run them off the main thread so the periodic
        // refresh never hitches UI; state is applied back on the main thread.
        noSleepLidCloseRefreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.disableNoSleepLidCloseIfTimerExpired()
            self?.refreshNoSleepLidCloseFromSystemInBackground(reason: "periodic refresh")
        }
    }

    private func noSleepLidCloseDeadlineDidChange(from oldValue: Date?) {
        guard noSleepLidCloseDeadline != oldValue else { return }
        noSleepLidCloseDeadlineTimer?.invalidate()
        noSleepLidCloseDeadlineTimer = nil
        // A picked end time replaces the "still enabled" reminder.
        noSleepLidCloseReminderController.setTimerActive(noSleepLidCloseDeadline != nil)

        if let noSleepLidCloseDeadline {
            UserDefaults.standard.set(noSleepLidCloseDeadline, forKey: noSleepLidCloseDeadlineDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: noSleepLidCloseDeadlineDefaultsKey)
        }
        guard let deadline = noSleepLidCloseDeadline else {
            if oldValue != nil {
                SuperLog.info("no sleep lid close timer cleared")
            }
            return
        }
        SuperLog.info("no sleep lid close timer set; deadline=\(deadline)")
        // The periodic refresh also checks the deadline, which covers run-loop
        // timers drifting while the Mac is asleep.
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.disableNoSleepLidCloseIfTimerExpired()
            }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        noSleepLidCloseDeadlineTimer = timer
    }

    private func disableNoSleepLidCloseIfTimerExpired() {
        guard let deadline = noSleepLidCloseDeadline, Date() >= deadline else { return }
        // Retry from the periodic refresh once the in-flight change settles.
        guard !noSleepLidCloseIsBusy else { return }

        SuperLog.info("no sleep lid close timer expired; currentlyEnabled=\(noSleepLidCloseEnabled)")
        if noSleepLidCloseEnabled {
            setNoSleepLidCloseEnabled(false)
        }
        // Clear after starting the change so a failed disable alerts once
        // instead of retrying every refresh.
        noSleepLidCloseDeadline = nil
    }

    /// Background variant of `refreshNoSleepLidCloseFromSystem` for the periodic
    /// timer. The blocking `pmset` read runs on a utility task; the synchronous
    /// variant stays for rare user-initiated paths (snooze) that need
    /// the fresh value before deciding.
    private func refreshNoSleepLidCloseFromSystemInBackground(reason: String) {
        if noSleepLidCloseLaunchCheckPending {
            adoptLidSleepStateOnLaunch()
            return
        }
        guard !noSleepLidCloseIsBusy, !noSleepLidCloseRefreshInFlight else {
            return
        }

        noSleepLidCloseRefreshInFlight = true
        let revision = noSleepLidCloseStateRevision
        let controller = noSleepLidCloseController
        Task.detached(priority: .utility) { [weak self] in
            let actual: Bool?
            let refreshError: Error?
            do {
                actual = try controller.sleepDisabledState()
                refreshError = nil
            } catch {
                actual = nil
                refreshError = error
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.noSleepLidCloseRefreshInFlight = false
                // A read started before a shortcut must never undo its immediate
                // feedback, even if the helper finishes before this callback.
                guard !self.noSleepLidCloseIsBusy,
                      self.noSleepLidCloseStateRevision == revision else { return }
                if let refreshError {
                    SuperLog.error("could not refresh no sleep lid close state; reason=\(reason)", error: refreshError)
                    return
                }
                guard let actual else { return }
                if actual != self.noSleepLidCloseEnabled {
                    SuperLog.info("no sleep lid close state refreshed; reason=\(reason); previous=\(self.noSleepLidCloseEnabled); actual=\(actual)")
                    self.noSleepLidCloseEnabled = actual
                    if !actual {
                        self.noSleepLidCloseEnabledBySuper = false
                    }
                }
                self.noSleepLidCloseReminderController.setNoSleepEnabled(actual)
            }
        }
    }

    /// Picks up No Sleep where the last Super left it. The kernel flag
    /// outlives Super (a crash, `pkill` during development, a restart), so
    /// on launch Super reads it and, when lid-close sleep is still off, shows
    /// the moon again and resumes the reminder and any timed session that
    /// has not run out. A timed session that ended while Super was gone
    /// turns No Sleep off now. Retries from the periodic refresh until a
    /// `pmset` read succeeds; the control stays locked until then.
    private func adoptLidSleepStateOnLaunch() {
        guard noSleepLidCloseLaunchCheckPending,
              !noSleepLidCloseLaunchCheckInProgress else {
            return
        }

        noSleepLidCloseLaunchCheckInProgress = true
        noSleepLidCloseIsBusy = true

        let controller = noSleepLidCloseController
        Task.detached(priority: .utility) { [weak self] in
            let actual: Bool?
            let readError: Error?
            do {
                actual = try controller.sleepDisabledState()
                readError = nil
            } catch {
                actual = nil
                readError = error
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.noSleepLidCloseLaunchCheckInProgress = false
                guard let actual else {
                    if let readError {
                        SuperLog.error("could not read lid-close sleep on launch; will retry", error: readError)
                    }
                    return
                }
                self.noSleepLidCloseLaunchCheckPending = false
                self.noSleepLidCloseIsBusy = false
                let storedDeadline = UserDefaults.standard.object(forKey: self.noSleepLidCloseDeadlineDefaultsKey) as? Date
                guard actual else {
                    UserDefaults.standard.removeObject(forKey: self.noSleepLidCloseDeadlineDefaultsKey)
                    self.noSleepLidCloseReminderController.setNoSleepEnabled(false)
                    SuperLog.info("lid-close sleep is on at launch")
                    return
                }
                // Super's own session, so quitting Super restores sleep as
                // it would have before the restart.
                self.noSleepLidCloseEnabledBySuper = true
                self.noSleepLidCloseEnabled = true
                self.noSleepLidCloseReminderController.setNoSleepEnabled(true)
                if let storedDeadline {
                    self.noSleepLidCloseDeadline = storedDeadline
                }
                SuperLog.info("no sleep lid close still on at launch; showing it again; deadline=\(storedDeadline.map { "\($0)" } ?? "none")")
                self.disableNoSleepLidCloseIfTimerExpired()
                self.refreshPrivilegedHelperStatus()
            }
        }
    }

    private func refreshNoSleepLidCloseFromSystem(reason: String) {
        if noSleepLidCloseLaunchCheckPending {
            adoptLidSleepStateOnLaunch()
            return
        }
        guard !noSleepLidCloseIsBusy else {
            return
        }

        let actual: Bool
        do {
            actual = try noSleepLidCloseController.sleepDisabledState()
        } catch {
            SuperLog.error("could not refresh no sleep lid close state; reason=\(reason)", error: error)
            return
        }
        if actual != noSleepLidCloseEnabled {
            SuperLog.info("no sleep lid close state refreshed; reason=\(reason); previous=\(noSleepLidCloseEnabled); actual=\(actual)")
            noSleepLidCloseEnabled = actual
            if !actual {
                noSleepLidCloseEnabledBySuper = false
            }
        }
        noSleepLidCloseReminderController.setNoSleepEnabled(actual)
    }

    private func snoozeNoSleepLidCloseReminder() {
        refreshNoSleepLidCloseFromSystem(reason: "before reminder snooze")
        guard noSleepLidCloseEnabled else {
            return
        }

        noSleepLidCloseReminderController.snooze()
    }

    private func snoozeMaxFanSpeedReminder() {
        guard maxFanSpeedEnabled || lowerFanSpeedEnabled else {
            maxFanSpeedReminderController.setMaxFanSpeedEnabled(false)
            return
        }

        maxFanSpeedReminderController.snooze()
    }

    private func snoozeBrightScreenReminder() {
        guard brightScreenEnabled else {
            brightScreenReminderController.setBrightScreenEnabled(false)
            return
        }

        brightScreenReminderController.snooze()
    }

    private func refreshRequiredPermissions() {
        let microphoneStatus = dictateController.microphoneAuthorizationStatusText
        if dictateMicrophoneStatusText != microphoneStatus {
            dictateMicrophoneStatusText = microphoneStatus
            dictateController.microphoneAuthorizationDidChange()
        }
        let inputMonitoringTrusted = Self.isInputMonitoringTrusted()
        if inputMonitoringTrusted != permissionState.inputMonitoringTrusted {
            handleInputMonitoringStateChange(
                inputMonitoringTrusted,
                reason: inputMonitoringTrusted ? "permission granted" : "permission revoked"
            )
            return
        }

        let currentState = RequiredPermissionState(
            accessibilityTrusted: inputMonitoringTrusted ? AXIsProcessTrusted() : nil,
            inputMonitoringTrusted: inputMonitoringTrusted
        )
        guard currentState != permissionState else {
            return
        }

        SuperLog.info("required permission state changed; previous=\(permissionState.logDescription); current=\(currentState.logDescription)")
        permissionState = currentState
        featurePermissionsGranted = currentState.allGranted
        featurePermissionStatusText = currentState.menuStatusText
        requestRequiredPermissionsIfNeeded()
        applyFeatureActivation(reason: "permission state changed")
        requestPrivilegedHelperInstallIfReady()
    }

    private func requestRequiredPermissionsIfNeeded() {
        guard !featurePermissionsGranted else {
            return
        }

        if !permissionState.inputMonitoringTrusted {
            guard !hasRequestedInputMonitoringPermission else {
                return
            }

            hasRequestedInputMonitoringPermission = true
            SuperLog.info("requesting Input Monitoring permission before checking Accessibility")
            if IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) {
                handleInputMonitoringStateChange(true, reason: "request returned granted")
            } else {
                SuperLog.info("Input Monitoring request did not present a grant; opening settings")
                openPrivacySettings(anchor: "Privacy_ListenEvent")
            }
            return
        }

        guard permissionState.accessibilityTrusted != true,
              !hasRequestedAccessibilityPermission else {
            return
        }

        hasRequestedAccessibilityPermission = true
        SuperLog.info("requesting Accessibility permission after Input Monitoring")
        let promptOption = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptOption: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private static func currentRequiredPermissionState() -> RequiredPermissionState {
        let inputMonitoringTrusted = isInputMonitoringTrusted()
        return RequiredPermissionState(
            accessibilityTrusted: inputMonitoringTrusted ? AXIsProcessTrusted() : nil,
            inputMonitoringTrusted: inputMonitoringTrusted
        )
    }

    private static func isInputMonitoringTrusted() -> Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    private func handleInputMonitoringStateChange(_ isTrusted: Bool, reason: String) {
        guard isTrusted != permissionState.inputMonitoringTrusted else {
            return
        }

        let previousState = permissionState
        let currentState = RequiredPermissionState(
            accessibilityTrusted: nil,
            inputMonitoringTrusted: isTrusted
        )
        SuperLog.info("Input Monitoring permission state changed; reason=\(reason); previous=\(previousState.logDescription); current=\(currentState.logDescription)")
        permissionState = currentState
        featurePermissionsGranted = false
        featurePermissionStatusText = currentState.menuStatusText
        applyFeatureActivation(reason: "Input Monitoring permission state changed")
        relaunchForPermissionTransition(reason: reason)
    }

    private func relaunchForPermissionTransition(reason: String) {
        guard !isRelaunchingForPermissionTransition else {
            return
        }

        isRelaunchingForPermissionTransition = true
        permissionRefreshTimer?.invalidate()
        permissionRefreshTimer = nil

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        SuperLog.info("relaunching after Input Monitoring permission transition; reason=\(reason)")

        NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL,
            configuration: configuration
        ) { [weak self] runningApplication, error in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                if let error {
                    SuperLog.error("could not relaunch after Input Monitoring permission transition", error: error)
                    self.isRelaunchingForPermissionTransition = false
                    self.schedulePermissionRefresh()
                    self.requestRequiredPermissionsIfNeeded()
                    return
                }

                SuperLog.info("replacement app instance launched; processIdentifier=\(runningApplication?.processIdentifier ?? 0); terminating current instance")
                NSApp.terminate(nil)
            }
        }
    }

    private func registerLoginItemIfNeeded() throws {
        switch SMAppService.mainApp.status {
        case .enabled:
            return
        default:
            try SMAppService.mainApp.register()
        }
    }

    private func unregisterLoginItemIfNeeded() throws {
        switch SMAppService.mainApp.status {
        case .enabled, .requiresApproval:
            try SMAppService.mainApp.unregister()
        default:
            return
        }
    }

    private func refreshLoginItemStatus() {
        loginItemStatus = SMAppService.mainApp.status
    }
}

extension SuperAppState: SuperGlobalHotKeyControllerDelegate {
    func addToDictationDictionaryFromShortcut() {
        (NSApp.servicesProvider as? DictateDictionaryService)?.addFromCurrentSelection()
    }

    func toggleMiniBrowserFromShortcut() {
        guard featurePermissionsGranted else {
            SuperLog.info("mini browser shortcut ignored until required permissions are granted; permissions=\(permissionState.logDescription)")
            requestRequiredPermissionsIfNeeded()
            return
        }

        SuperLog.info("mini browser shortcut requested toggle")
        setMiniBrowserEnabled(!miniBrowserEnabled)
    }

    func toggleBrightScreenFromShortcut() {
        SuperLog.info("extra brightness shortcut requested toggle; currentlyEnabled=\(brightScreenEnabled)")
        setBrightScreenEnabled(!brightScreenEnabled)
    }

    func toggleNoSleepLidCloseFromShortcut() {
        SuperLog.info("no sleep lid close shortcut requested toggle; currentlyEnabled=\(noSleepLidCloseEnabled)")
        setNoSleepLidCloseEnabled(!noSleepLidCloseEnabled)
    }

    func showNoSleepLidCloseTimerFromShortcut() {
        SuperLog.info("timed no sleep shortcut requested picker; currentlyEnabled=\(noSleepLidCloseEnabled)")
        NoSleepTimerPopover.shared.toggle()
    }

    func toggleMaxFanSpeedFromShortcut() {
        SuperLog.info("max fan speed shortcut requested toggle; currentlyEnabled=\(maxFanSpeedEnabled)")
        setMaxFanSpeedEnabled(!maxFanSpeedEnabled)
    }

    func toggleLowerFanSpeedFromShortcut() {
        SuperLog.info("lower fan speed shortcut requested toggle; currentlyEnabled=\(lowerFanSpeedEnabled)")
        setLowerFanSpeedEnabled(!lowerFanSpeedEnabled)
    }

    func pastePlainTextFromShortcut() {
        guard featurePermissionsGranted else {
            SuperLog.info(
                "pure paste shortcut ignored until required permissions are granted; permissions=\(permissionState.logDescription)"
            )
            requestRequiredPermissionsIfNeeded()
            return
        }

        guard purePasteEnabled else {
            SuperLog.info("pure paste shortcut ignored because feature is disabled")
            return
        }

        guard !SuperSettings.shared.purePasteAutomaticallyPurify else {
            SuperLog.info("pure paste shortcut ignored because automatic purify is enabled")
            return
        }

        SuperLog.info("pure paste shortcut requested")
        purePasteController.performPlainTextPaste()
    }

    func showAgentQuotaUsageFromShortcut() {
        guard agentQuotaUsageEnabled else {
            SuperLog.info("agent quota usage shortcut ignored because feature is disabled")
            return
        }

        SuperLog.info("agent quota usage shortcut requested popover")
        AgentQuotaUsageController.shared.togglePopover()
    }

}

private struct RequiredPermissionState: Equatable {
    let accessibilityTrusted: Bool?
    let inputMonitoringTrusted: Bool

    var allGranted: Bool {
        accessibilityTrusted == true && inputMonitoringTrusted
    }

    var menuStatusText: String {
        guard inputMonitoringTrusted else {
            return "Permissions needed: Input Monitoring"
        }

        guard accessibilityTrusted == true else {
            return "Permissions needed: Accessibility"
        }

        return "Permissions granted"
    }

    var logDescription: String {
        let accessibilityDescription = accessibilityTrusted.map { String($0) } ?? "unchecked"
        return "accessibilityTrusted=\(accessibilityDescription); inputMonitoringTrusted=\(inputMonitoringTrusted)"
    }
}

private extension SMAppService.Status {
    var logDescription: String {
        switch self {
        case .notRegistered:
            return "notRegistered"
        case .enabled:
            return "enabled"
        case .requiresApproval:
            return "requiresApproval"
        case .notFound:
            return "notFound"
        @unknown default:
            return "unknown(\(rawValue))"
        }
    }
}
