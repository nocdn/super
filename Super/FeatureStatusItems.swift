import AppKit
import Combine

/// Temporary menu-bar icons shown while max fan speed / no-sleep are enabled.
/// Mirrors Snap's RecordingStopStatusItem: a separate NSStatusItem appears next
/// to Super's main icon while the feature is on; left-clicking it disables the
/// feature through the exact same code path as the main menu toggle (including
/// the confirmation popover), which also removes the icon.
@MainActor
final class FeatureStatusItems {
    static let shared = FeatureStatusItems()

    /// Lets MenuBarConfirmationPopover skip these buttons when it scans for the
    /// main MenuBarExtra button to anchor to.
    static let buttonIdentifier = NSUserInterfaceItemIdentifier("super.feature-status-item")

    private var maxFanStatusItem: NSStatusItem?
    private var noSleepStatusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        let state = SuperAppState.shared
        state.$maxFanSpeedEnabled
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                self?.setMaxFanItemVisible(enabled)
            }
            .store(in: &cancellables)
        state.$noSleepLidCloseEnabled
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                self?.setNoSleepItemVisible(enabled)
            }
            .store(in: &cancellables)
    }

    func stop() {
        cancellables.removeAll()
        started = false
        if let maxFanStatusItem {
            NSStatusBar.system.removeStatusItem(maxFanStatusItem)
            self.maxFanStatusItem = nil
        }
        if let noSleepStatusItem {
            NSStatusBar.system.removeStatusItem(noSleepStatusItem)
            self.noSleepStatusItem = nil
        }
    }

    private func setMaxFanItemVisible(_ visible: Bool) {
        if visible {
            guard maxFanStatusItem == nil else { return }
            maxFanStatusItem = makeStatusItem(
                symbolName: "fan",
                toolTip: "Max fan speed is enabled — click to disable",
                action: #selector(maxFanItemClicked(_:))
            )
            if maxFanStatusItem != nil {
                SuperLog.info("max fan status item shown")
            }
        } else if let maxFanStatusItem {
            NSStatusBar.system.removeStatusItem(maxFanStatusItem)
            self.maxFanStatusItem = nil
            SuperLog.info("max fan status item removed")
        }
    }

    private func setNoSleepItemVisible(_ visible: Bool) {
        if visible {
            guard noSleepStatusItem == nil else { return }
            noSleepStatusItem = makeStatusItem(
                symbolName: "sleep.circle.fill",
                toolTip: "No sleep on lid close is enabled — click to disable",
                action: #selector(noSleepItemClicked(_:))
            )
            if noSleepStatusItem != nil {
                SuperLog.info("no-sleep status item shown")
            }
        } else if let noSleepStatusItem {
            NSStatusBar.system.removeStatusItem(noSleepStatusItem)
            self.noSleepStatusItem = nil
            SuperLog.info("no-sleep status item removed")
        }
    }

    private func makeStatusItem(
        symbolName: String,
        toolTip: String,
        action: Selector
    ) -> NSStatusItem? {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            SuperLog.error("feature status item has no button (\(symbolName))")
            return nil
        }

        let symbol = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: toolTip
        )
        let configured = symbol?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        )
        configured?.isTemplate = true
        button.image = configured
        button.identifier = Self.buttonIdentifier
        button.toolTip = toolTip
        button.setAccessibilityLabel(toolTip)
        button.target = self
        button.action = action
        button.sendAction(on: [.leftMouseUp])
        return item
    }

    @objc private func maxFanItemClicked(_ sender: Any?) {
        SuperLog.info("max fan status item clicked; disabling max fan speed")
        SuperAppState.shared.setMaxFanSpeedEnabled(false)
    }

    @objc private func noSleepItemClicked(_ sender: Any?) {
        SuperLog.info("no-sleep status item clicked; disabling no sleep on lid close")
        SuperAppState.shared.setNoSleepLidCloseEnabled(false)
    }
}
