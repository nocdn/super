import AppKit
import Combine
import ServiceManagement

final class SuperAppState: ObservableObject {
    static let shared = SuperAppState()

    @Published private var loginItemStatus: SMAppService.Status
    @Published private(set) var cutShortcutEnabled: Bool
    @Published private(set) var miniBrowserEnabled: Bool
    @Published private(set) var fourFingerWindowDragEnabled: Bool
    @Published private(set) var monitorCopyFolderEnabled: Bool
    @Published private(set) var monitorCopyFolderPath: String?

    private let cutPasteController: FinderCutPasteController
    private let miniBrowserController: MiniBrowserController
    private let miniBrowserShortcutController: MiniBrowserShortcutController
    private let fourFingerWindowDragController: FourFingerWindowDragController
    private let folderCopyMonitorController: FolderCopyMonitorController
    private let cutShortcutDefaultsKey = "cutShortcutEnabled"
    private let miniBrowserDefaultsKey = "miniBrowserEnabled"
    private let fourFingerWindowDragDefaultsKey = "fourFingerWindowDragEnabled"
    private let monitorCopyFolderDefaultsKey = "monitorCopyFolderEnabled"
    private let monitorCopyFolderPathDefaultsKey = "monitorCopyFolderPath"

    var startsAtLogin: Bool {
        if case .enabled = loginItemStatus {
            return true
        }

        return false
    }

    init(
        cutPasteController: FinderCutPasteController = FinderCutPasteController(),
        miniBrowserController: MiniBrowserController = MiniBrowserController(),
        miniBrowserShortcutController: MiniBrowserShortcutController = MiniBrowserShortcutController(),
        fourFingerWindowDragController: FourFingerWindowDragController = FourFingerWindowDragController(),
        folderCopyMonitorController: FolderCopyMonitorController = FolderCopyMonitorController()
    ) {
        self.cutPasteController = cutPasteController
        self.miniBrowserController = miniBrowserController
        self.miniBrowserShortcutController = miniBrowserShortcutController
        self.fourFingerWindowDragController = fourFingerWindowDragController
        self.folderCopyMonitorController = folderCopyMonitorController
        self.loginItemStatus = SMAppService.mainApp.status

        if UserDefaults.standard.object(forKey: cutShortcutDefaultsKey) == nil {
            self.cutShortcutEnabled = true
        } else {
            self.cutShortcutEnabled = UserDefaults.standard.bool(forKey: cutShortcutDefaultsKey)
        }

        if UserDefaults.standard.object(forKey: miniBrowserDefaultsKey) == nil {
            self.miniBrowserEnabled = true
        } else {
            self.miniBrowserEnabled = UserDefaults.standard.bool(forKey: miniBrowserDefaultsKey)
        }

        if UserDefaults.standard.object(forKey: fourFingerWindowDragDefaultsKey) == nil {
            self.fourFingerWindowDragEnabled = true
        } else {
            self.fourFingerWindowDragEnabled = UserDefaults.standard.bool(forKey: fourFingerWindowDragDefaultsKey)
        }

        self.monitorCopyFolderEnabled = UserDefaults.standard.bool(forKey: monitorCopyFolderDefaultsKey)
        self.monitorCopyFolderPath = UserDefaults.standard.string(forKey: monitorCopyFolderPathDefaultsKey)

        self.miniBrowserShortcutController.delegate = self

        SuperLog.info(
            """
            app state initialized; bundleIdentifier=\(Bundle.main.bundleIdentifier ?? "unknown"); executablePath=\(Bundle.main.executablePath ?? "unknown"); processIdentifier=\(ProcessInfo.processInfo.processIdentifier); osVersion=\(ProcessInfo.processInfo.operatingSystemVersionString); loginItemStatus=\(loginItemStatus.logDescription); cutShortcutEnabled=\(cutShortcutEnabled); miniBrowserEnabled=\(miniBrowserEnabled); fourFingerWindowDragEnabled=\(fourFingerWindowDragEnabled); monitorCopyFolderEnabled=\(monitorCopyFolderEnabled)
            """
        )

        let shouldEnableCutShortcut = cutShortcutEnabled
        let shouldShowMiniBrowser = miniBrowserEnabled
        let shouldEnableFourFingerWindowDrag = fourFingerWindowDragEnabled
        DispatchQueue.main.async { [cutPasteController, miniBrowserController, fourFingerWindowDragController] in
            SuperLog.info("app state applying mini browser launch visibility; enabled=\(shouldShowMiniBrowser)")
            miniBrowserController.setVisible(shouldShowMiniBrowser)

            SuperLog.info("app state activating cut shortcut after launch; enabled=\(shouldEnableCutShortcut)")
            cutPasteController.setEnabled(shouldEnableCutShortcut)

            SuperLog.info("app state activating four finger window drag after launch; enabled=\(shouldEnableFourFingerWindowDrag)")
            fourFingerWindowDragController.setEnabled(shouldEnableFourFingerWindowDrag)
        }

        miniBrowserShortcutController.start()
        restoreFolderCopyMonitorIfNeeded()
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

    func setCutShortcutEnabled(_ isEnabled: Bool) {
        SuperLog.info("cut shortcut toggle requested; isEnabled=\(isEnabled)")
        cutShortcutEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: cutShortcutDefaultsKey)
        cutPasteController.setEnabled(isEnabled)
    }

    func setMiniBrowserEnabled(_ isEnabled: Bool) {
        SuperLog.info("mini browser toggle requested; isEnabled=\(isEnabled)")
        miniBrowserEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: miniBrowserDefaultsKey)
        miniBrowserController.setVisible(isEnabled)
    }

    func setFourFingerWindowDragEnabled(_ isEnabled: Bool) {
        SuperLog.info("four finger window drag toggle requested; isEnabled=\(isEnabled)")
        fourFingerWindowDragEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: fourFingerWindowDragDefaultsKey)
        fourFingerWindowDragController.setEnabled(isEnabled)
    }

    func openLogFile() {
        SuperLog.info("open log file requested; path=\(SuperLog.logFileURL.path)")
        NSWorkspace.shared.open(SuperLog.logFileURL)
    }

    func revealLogFile() {
        SuperLog.info("reveal log file requested; path=\(SuperLog.logFileURL.path)")
        NSWorkspace.shared.activateFileViewerSelecting([SuperLog.logFileURL])
    }

    var hasMonitorCopyFolder: Bool {
        monitorCopyFolderPath != nil
    }

    func setMonitorCopyFolderEnabled(_ isEnabled: Bool) {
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

extension SuperAppState: MiniBrowserShortcutControllerDelegate {
    func toggleMiniBrowserFromShortcut() {
        SuperLog.info("mini browser shortcut requested toggle")
        setMiniBrowserEnabled(!miniBrowserEnabled)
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
