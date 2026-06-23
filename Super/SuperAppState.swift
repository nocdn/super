import Combine
import ServiceManagement

final class SuperAppState: ObservableObject {
    static let shared = SuperAppState()

    @Published private var loginItemStatus: SMAppService.Status
    @Published private(set) var cutShortcutEnabled: Bool
    @Published private(set) var miniBrowserEnabled: Bool

    private let cutPasteController: FinderCutPasteController
    private let miniBrowserController: MiniBrowserController
    private let miniBrowserShortcutController: MiniBrowserShortcutController
    private let cutShortcutDefaultsKey = "cutShortcutEnabled"
    private let miniBrowserDefaultsKey = "miniBrowserEnabled"

    var startsAtLogin: Bool {
        if case .enabled = loginItemStatus {
            return true
        }

        return false
    }

    init(
        cutPasteController: FinderCutPasteController = FinderCutPasteController(),
        miniBrowserController: MiniBrowserController = MiniBrowserController(),
        miniBrowserShortcutController: MiniBrowserShortcutController = MiniBrowserShortcutController()
    ) {
        self.cutPasteController = cutPasteController
        self.miniBrowserController = miniBrowserController
        self.miniBrowserShortcutController = miniBrowserShortcutController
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

        self.miniBrowserShortcutController.delegate = self

        SuperLog.info(
            """
            app state initialized; bundleIdentifier=\(Bundle.main.bundleIdentifier ?? "unknown"); executablePath=\(Bundle.main.executablePath ?? "unknown"); processIdentifier=\(ProcessInfo.processInfo.processIdentifier); osVersion=\(ProcessInfo.processInfo.operatingSystemVersionString); loginItemStatus=\(loginItemStatus.logDescription); cutShortcutEnabled=\(cutShortcutEnabled); miniBrowserEnabled=\(miniBrowserEnabled)
            """
        )

        let shouldEnableCutShortcut = cutShortcutEnabled
        let shouldShowMiniBrowser = miniBrowserEnabled
        DispatchQueue.main.async { [cutPasteController, miniBrowserController] in
            SuperLog.info("app state applying mini browser launch visibility; enabled=\(shouldShowMiniBrowser)")
            miniBrowserController.setVisible(shouldShowMiniBrowser)

            SuperLog.info("app state activating cut shortcut after launch; enabled=\(shouldEnableCutShortcut)")
            cutPasteController.setEnabled(shouldEnableCutShortcut)
        }

        miniBrowserShortcutController.start()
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
