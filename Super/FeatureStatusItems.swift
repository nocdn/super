import AppKit
import Combine
import SuperPrivilegedShared

/// Temporary menu-bar icons shown while safety-sensitive features are enabled.
/// Mirrors Snap's RecordingStopStatusItem: a separate NSStatusItem appears next
/// to Super's main icon while the feature is on; left-clicking it disables the
/// feature through the exact same code path as the main menu toggle, which also
/// removes the icon.
@MainActor
final class FeatureStatusItems {
    static let shared = FeatureStatusItems()

    /// Lets MenuBarConfirmationPopover skip these buttons when it scans for the
    /// main MenuBarExtra button to anchor to.
    static let buttonIdentifier = NSUserInterfaceItemIdentifier("super.feature-status-item")

    private var extraBrightnessStatusItem: NSStatusItem?
    private var maxFanStatusItem: NSStatusItem?
    private var fanStatusIcon: FanStatusIconView?
    private var noSleepStatusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        let state = SuperAppState.shared
        // App state publishes on the main actor. Update AppKit in the same turn
        // so shortcut feedback does not wait for another dispatch-queue hop.
        state.$brightScreenEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.setExtraBrightnessItemVisible(enabled)
            }
            .store(in: &cancellables)
        state.$fanSpeedProfile
            .removeDuplicates()
            .sink { [weak self] profile in
                self?.setMaxFanItemVisible(profile != nil, lowerSpeed: profile == .lower)
            }
            .store(in: &cancellables)
        state.$noSleepLidCloseEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.setNoSleepItemVisible(enabled)
            }
            .store(in: &cancellables)
        state.$noSleepLidCloseDeadline
            .removeDuplicates()
            .sink { [weak self] deadline in
                self?.updateNoSleepToolTip(deadline: deadline)
            }
            .store(in: &cancellables)

        setExtraBrightnessItemVisible(state.brightScreenEnabled)
        setNoSleepItemVisible(state.noSleepLidCloseEnabled)
    }

    func stop() {
        cancellables.removeAll()
        started = false
        if let extraBrightnessStatusItem {
            NSStatusBar.system.removeStatusItem(extraBrightnessStatusItem)
            self.extraBrightnessStatusItem = nil
        }
        if let maxFanStatusItem {
            fanStatusIcon?.removeFromSuperview()
            fanStatusIcon = nil
            NSStatusBar.system.removeStatusItem(maxFanStatusItem)
            self.maxFanStatusItem = nil
        }
        if let noSleepStatusItem {
            NSStatusBar.system.removeStatusItem(noSleepStatusItem)
            self.noSleepStatusItem = nil
        }
    }

    private func setExtraBrightnessItemVisible(_ visible: Bool) {
        if visible {
            guard extraBrightnessStatusItem == nil else { return }
            extraBrightnessStatusItem = makeStatusItem(
                symbolName: "sun.max",
                pointSize: 14,
                toolTip: "Extra brightness is enabled — click to disable",
                action: #selector(extraBrightnessItemClicked(_:))
            )
            if extraBrightnessStatusItem != nil {
                SuperLog.info("extra brightness status item shown")
            }
        } else if let extraBrightnessStatusItem {
            NSStatusBar.system.removeStatusItem(extraBrightnessStatusItem)
            self.extraBrightnessStatusItem = nil
            SuperLog.info("extra brightness status item removed")
        }
    }

    private func setMaxFanItemVisible(_ visible: Bool, lowerSpeed: Bool = false) {
        let toolTip = lowerSpeed
            ? "Lower fan speed is enabled — click to disable"
            : "Max fan speed is enabled — click to disable"
        if visible {
            if let button = maxFanStatusItem?.button {
                button.toolTip = toolTip
                button.setAccessibilityLabel(toolTip)
                fanStatusIcon?.setLowerSpeed(lowerSpeed)
                return
            }
            maxFanStatusItem = makeStatusItem(
                image: nil,
                toolTip: toolTip,
                action: #selector(maxFanItemClicked(_:))
            )
            if let button = maxFanStatusItem?.button {
                let icon = FanStatusIconView(lowerSpeed: lowerSpeed)
                icon.translatesAutoresizingMaskIntoConstraints = false
                button.addSubview(icon)
                NSLayoutConstraint.activate([
                    icon.widthAnchor.constraint(equalToConstant: FanStatusIconView.iconSize.width),
                    icon.heightAnchor.constraint(equalToConstant: FanStatusIconView.iconSize.height),
                    icon.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                    icon.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                ])
                fanStatusIcon = icon
                SuperLog.info("max fan status item shown")
            }
        } else if let maxFanStatusItem {
            fanStatusIcon?.removeFromSuperview()
            fanStatusIcon = nil
            NSStatusBar.system.removeStatusItem(maxFanStatusItem)
            self.maxFanStatusItem = nil
            SuperLog.info("max fan status item removed")
        }
    }

    private func setNoSleepItemVisible(_ visible: Bool) {
        if visible {
            guard noSleepStatusItem == nil else { return }
            noSleepStatusItem = makeStatusItem(
                image: MoonStatusIcon.image(pointSize: 15),
                toolTip: Self.noSleepToolTip(deadline: SuperAppState.shared.noSleepLidCloseDeadline),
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

    /// Names the timer's end, when there is one, as an absolute time so the
    /// tooltip never goes stale.
    private static func noSleepToolTip(deadline: Date?) -> String {
        guard let deadline else {
            return "No sleep on lid close is enabled — click to disable"
        }
        let time = Calendar.current.isDateInToday(deadline)
            ? deadline.formatted(date: .omitted, time: .shortened)
            : deadline.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        return "No sleep on lid close is enabled until \(time) — click to disable"
    }

    private func updateNoSleepToolTip(deadline: Date?) {
        guard let button = noSleepStatusItem?.button else { return }
        let toolTip = Self.noSleepToolTip(deadline: deadline)
        button.toolTip = toolTip
        button.setAccessibilityLabel(toolTip)
    }

    private func makeStatusItem(
        symbolName: String,
        pointSize: CGFloat = 15,
        toolTip: String,
        action: Selector
    ) -> NSStatusItem? {
        let symbol = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: toolTip
        )
        let configured = symbol?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        )
        return makeStatusItem(image: configured, toolTip: toolTip, action: action)
    }

    private func makeStatusItem(
        image: NSImage?,
        toolTip: String,
        action: Selector
    ) -> NSStatusItem? {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            SuperLog.error("feature status item has no button")
            return nil
        }

        image?.isTemplate = true
        button.image = image
        button.identifier = Self.buttonIdentifier
        button.toolTip = toolTip
        button.setAccessibilityLabel(toolTip)
        button.target = self
        button.action = action
        button.sendAction(on: [.leftMouseUp])
        return item
    }

    @objc private func maxFanItemClicked(_ sender: Any?) {
        SuperLog.info("fan status item clicked; restoring automatic fan control")
        SuperAppState.shared.restoreAutomaticFanControl()
    }

    @objc private func extraBrightnessItemClicked(_ sender: Any?) {
        SuperLog.info("extra brightness status item clicked; disabling extra brightness")
        SuperAppState.shared.setBrightScreenEnabled(false)
    }

    @objc private func noSleepItemClicked(_ sender: Any?) {
        SuperLog.info("no-sleep status item clicked; disabling no sleep on lid close")
        SuperAppState.shared.setNoSleepLidCloseEnabled(false)
    }
}

/// The Tabler "moon" crescent drawn as a template image so the menu bar
/// tints it like SF Symbols. Coordinates mirror the source SVG's 24-unit
/// viewBox, 1.5-unit round stroke.
private enum MoonStatusIcon {
    static func image(pointSize: CGFloat) -> NSImage {
        let scale = pointSize / 24
        let image = NSImage(size: NSSize(width: pointSize, height: pointSize), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else {
                return false
            }
            // Draw in solid black; isTemplate lets the system supply the tint.
            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(1.5 * scale)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.addPath(moonPath(scale: scale))
            context.strokePath()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func moonPath(scale: CGFloat) -> CGPath {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: x * scale, y: y * scale)
        }

        let path = CGMutablePath()
        path.move(to: p(21.5, 14.0784))
        path.addCurve(
            to: p(17.4751, 15.0821),
            control1: p(20.3003, 14.7189),
            control2: p(18.9301, 15.0821)
        )
        path.addCurve(
            to: p(8.91792, 6.52485),
            control1: p(12.7491, 15.0821),
            control2: p(8.91792, 11.2509)
        )
        path.addCurve(
            to: p(9.92163, 2.5),
            control1: p(8.91792, 5.06986),
            control2: p(9.28105, 3.69968)
        )
        path.addCurve(
            to: p(2.5, 11.8731),
            control1: p(5.66765, 3.49698),
            control2: p(2.5, 7.31513)
        )
        path.addCurve(
            to: p(12.1269, 21.5),
            control1: p(2.5, 17.1899),
            control2: p(6.8101, 21.5)
        )
        path.addCurve(
            to: p(21.5, 14.0784),
            control1: p(16.6849, 21.5),
            control2: p(20.503, 18.3324)
        )
        path.closeSubpath()
        return path
    }
}
