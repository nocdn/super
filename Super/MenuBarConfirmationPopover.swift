import AppKit
import SwiftUI

/// Brief confirmation under Super’s menu-bar extra. It looks like a system
/// popover but is drawn in a fixed transparent panel: a real popover resizes
/// its window, which macOS only does in whole points, so its edges visibly
/// step when the text changes width.
@MainActor
final class MenuBarConfirmationPopover {
    static let shared = MenuBarConfirmationPopover()

    static let visibleDuration: TimeInterval = 1
    static let horizontalPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 8

    private let bubble = MenuBarConfirmationBubble()
    private var panel: MenuBarConfirmationPanel?
    private var pendingShow: DispatchWorkItem?
    private var dismissItem: DispatchWorkItem?
    private var clickMonitors: [Any] = []
    private var menuObserver: (any NSObjectProtocol)?

    private init() {}

    /// `status` replaces the word "enabled" or "disabled".
    func show(feature: String, isEnabled: Bool, detail: String? = nil, status: MenuBarConfirmationText.Status? = nil) {
        guard let button = Self.menuBarButton() else {
            SuperLog.warning("menu bar confirmation skipped; status item button not found")
            return
        }
        NoSleepTimerPopover.shared.dismiss()

        let text = MenuBarConfirmationText(feature: feature, isEnabled: isEnabled, detail: detail, status: status)
        let present = DispatchWorkItem { [weak self, weak button] in
            guard let self, let button else { return }
            self.pendingShow = nil
            self.present(text, from: button)
        }
        pendingShow?.cancel()
        pendingShow = present
        if button.isHighlighted {
            // The menu extra is open; click it closed so the bubble is visible.
            button.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: present)
        } else {
            DispatchQueue.main.async(execute: present)
        }
    }

    func dismiss() {
        pendingShow?.cancel()
        pendingShow = nil
        dismissItem?.cancel()
        dismissItem = nil
        stopWatchingForClicks()
        guard bubble.isOpen else {
            panel?.orderOut(nil)
            return
        }
        bubble.close { [weak self] in
            self?.panel?.orderOut(nil)
        }
    }

    private func present(_ text: MenuBarConfirmationText, from button: NSStatusBarButton) {
        guard let buttonWindow = button.window, let screen = buttonWindow.screen ?? NSScreen.main else { return }
        let panel = panel ?? MenuBarConfirmationPanel(bubble: bubble)
        self.panel = panel
        panel.onCancel = { [weak self] in self?.dismiss() }

        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let size = MenuBarConfirmationBubble.panelSize
        let frame = NSRect(
            x: (anchor.midX - size.width / 2).rounded(),
            y: anchor.minY.rounded(.down) - size.height,
            width: size.width,
            height: size.height
        )
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
        bubble.place(
            arrowX: anchor.midX - frame.minX,
            within: (screen.frame.minX - frame.minX)...(screen.frame.maxX - frame.minX),
            scale: screen.backingScaleFactor
        )

        // Pressing a shortcut again while the last confirmation is still up
        // changes its words in place.
        bubble.setText(text, animatedIn: panel.isVisible ? panel : nil)
        panel.orderFrontRegardless()
        // Glass only has its active look in the key window. The panel is
        // nonactivating, so Super stays in the background.
        panel.makeKey()
        // The first glass in a new window takes a moment to set up. Render it
        // before growing the bubble, or most of that animation is lost.
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        DispatchQueue.main.async { [bubble] in
            guard panel.isVisible, self.dismissItem != nil else { return }
            bubble.open()
        }
        watchForClicks()
        scheduleDismiss()
    }

    private func scheduleDismiss() {
        let work = DispatchWorkItem { [weak self] in
            self?.dismiss()
        }
        dismissItem?.cancel()
        dismissItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.visibleDuration, execute: work)
    }

    /// Like a transient popover, a click anywhere or an opening menu ends it.
    private func watchForClicks() {
        guard clickMonitors.isEmpty else { return }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        clickMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            },
            NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
                MainActor.assumeIsolated { self?.dismiss() }
                return event
            },
        ].compactMap { $0 }
        menuObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
    }

    private func stopWatchingForClicks() {
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors = []
        if let menuObserver {
            NotificationCenter.default.removeObserver(menuObserver)
            self.menuObserver = nil
        }
    }

    /// "Feature enabled detail" in the menu-bar font, padded for a popover.
    /// The No Sleep timer popover ends on the same line.
    static func makeContent(feature: String, isEnabled: Bool, detail: String?) -> NSView {
        let text = NSMutableAttributedString(
            string: "\(feature) ",
            attributes: [
                .font: NSFont.menuBarFont(ofSize: 0),
                .foregroundColor: NSColor.labelColor,
            ]
        )
        text.append(
            NSAttributedString(
                string: isEnabled ? "enabled" : "disabled",
                attributes: [
                    .font: NSFont.menuBarFont(ofSize: 0),
                    .foregroundColor: isEnabled ? NSColor.systemGreen : NSColor.systemRed,
                ]
            )
        )
        if let detail {
            text.append(
                NSAttributedString(
                    string: " \(detail)",
                    attributes: [
                        .font: NSFont.menuBarFont(ofSize: 0),
                        .foregroundColor: NSColor.labelColor,
                    ]
                )
            )
        }

        let label = NSTextField(labelWithAttributedString: text)
        let textSize = label.fittingSize
        label.frame = NSRect(
            x: horizontalPadding,
            y: verticalPadding,
            width: textSize.width,
            height: textSize.height
        )

        let view = NSView(
            frame: NSRect(
                x: 0,
                y: 0,
                width: textSize.width + (horizontalPadding * 2),
                height: textSize.height + (verticalPadding * 2)
            )
        )
        view.addSubview(label)
        return view
    }

    /// Super's main MenuBarExtra button, used as the anchor for its popovers.
    static func menuBarButton() -> NSStatusBarButton? {
        for window in NSApp.windows {
            if let button = firstStatusBarButton(in: window.contentView) {
                return button
            }
        }
        return nil
    }

    private static func firstStatusBarButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else {
            return nil
        }
        // Skip the temporary feature toggles so the popover keeps
        // anchoring to Super's main MenuBarExtra button.
        if let button = view as? NSStatusBarButton,
           button.identifier != FeatureStatusItems.buttonIdentifier {
            return button
        }
        for subview in view.subviews {
            if let button = firstStatusBarButton(in: subview) {
                return button
            }
        }
        return nil
    }
}
