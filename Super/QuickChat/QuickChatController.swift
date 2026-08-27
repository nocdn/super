import AppKit

/// Owns the imported chat panel and its left-Command + right-Command detector.
/// Super controls only lifecycle; the panel remains the testing-chat surface.
@MainActor
final class QuickChatController {
    private let monitor: DualCommandHotkeyMonitor
    private let panel: OverlayPanelController
    private var isEnabled = false

    init() {
        let monitor = DualCommandHotkeyMonitor()
        let panel = OverlayPanelController()
        self.monitor = monitor
        self.panel = panel

        panel.onRequestDismiss = { [weak monitor] in
            monitor?.setOverlayVisible(false)
        }
        monitor.onOverlayVisibilityChange = { [weak panel] isVisible in
            panel?.setVisible(isVisible)
        }
    }

    func setEnabled(_ enabled: Bool) {
        if !enabled {
            QuickChatPreferences.shared.stopOpenCode()
        }
        guard isEnabled != enabled else { return }
        isEnabled = enabled

        if enabled {
            HotkeyLogger.log("Quick Chat enabled from Super")
            panel.prewarm()
            if QuickChatPreferences.shared.provider == .openCode {
                QuickChatPreferences.shared.refreshOpenCodeModels()
            }
            monitor.start()
        } else {
            HotkeyLogger.log("Quick Chat disabled from Super")
            monitor.setOverlayVisible(false)
            monitor.stop()
            panel.hide()
        }
    }

    func show() {
        guard isEnabled else {
            HotkeyLogger.log("Quick Chat show requested while disabled")
            return
        }

        monitor.setOverlayVisible(true)
    }

    func applicationDidResignActive() {
        guard isEnabled,
              panel.isVisible || monitor.isOverlayVisible,
              panel.shouldDismissAfterApplicationResign() else { return }
        HotkeyLogger.log("applicationDidResignActive — hiding Quick Chat")
        monitor.setOverlayVisible(false)
    }

    func prepareForTermination() {
        isEnabled = false
        monitor.setOverlayVisible(false)
        monitor.stop()
        panel.hide()
        QuickChatPreferences.shared.stopOpenCode()
        OpenCodeServerManager.shared.stop(force: true)
        ChatHistoryStore.flushPendingWrites()
    }
}
