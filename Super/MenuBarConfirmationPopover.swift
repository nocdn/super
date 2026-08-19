import AppKit

/// Brief native confirmation attached to Super’s menu-bar extra.
@MainActor
final class MenuBarConfirmationPopover: NSObject, NSPopoverDelegate {
    static let shared = MenuBarConfirmationPopover()

    private var popover: NSPopover?
    private var dismissItem: DispatchWorkItem?
    private static let visibleDuration: TimeInterval = 1

    private override init() {
        super.init()
    }

    func show(feature: String, isEnabled: Bool) {
        guard let button = Self.statusBarButton() else {
            SuperLog.warning("menu bar confirmation skipped; status item button not found")
            return
        }

        dismissItem?.cancel()
        popover?.close()

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = Self.makeContent(
            feature: feature,
            isEnabled: isEnabled
        )
        self.popover = popover

        let present = { [weak self, weak button, weak popover] in
            guard let self, let button, let popover, self.popover === popover else {
                return
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            self.scheduleDismiss()
        }

        if button.isHighlighted {
            // The menu extra is open; click it closed so the popover is visible.
            button.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: present)
        } else {
            DispatchQueue.main.async(execute: present)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if popover === notification.object as? NSPopover {
            dismissItem?.cancel()
            dismissItem = nil
            popover = nil
        }
    }

    private func scheduleDismiss() {
        let work = DispatchWorkItem { [weak self] in
            self?.popover?.performClose(nil)
        }
        dismissItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.visibleDuration, execute: work)
    }

    private static func makeContent(feature: String, isEnabled: Bool) -> NSViewController {
        let status = isEnabled ? "enabled" : "disabled"
        let text = NSMutableAttributedString(
            string: "\(feature) ",
            attributes: [
                .font: NSFont.menuBarFont(ofSize: 0),
                .foregroundColor: NSColor.labelColor,
            ]
        )
        text.append(
            NSAttributedString(
                string: status,
                attributes: [
                    .font: NSFont.menuBarFont(ofSize: 0),
                    .foregroundColor: isEnabled ? NSColor.systemGreen : NSColor.systemRed,
                ]
            )
        )

        let label = NSTextField(labelWithAttributedString: text)
        let textSize = label.intrinsicContentSize
        let horizontalPadding: CGFloat = 12
        let verticalPadding: CGFloat = 8
        label.frame = NSRect(
            x: horizontalPadding,
            y: verticalPadding,
            width: textSize.width,
            height: textSize.height
        )

        let controller = NSViewController()
        controller.view = NSView(
            frame: NSRect(
                x: 0,
                y: 0,
                width: textSize.width + (horizontalPadding * 2),
                height: textSize.height + (verticalPadding * 2)
            )
        )
        controller.view.addSubview(label)
        return controller
    }

    private static func statusBarButton() -> NSStatusBarButton? {
        for window in NSApp.windows {
            if let button = firstStatusBarButton(in: window.contentView) {
                return button
            }
        }
        return nil
    }

    private static func firstStatusBarButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        // Skip the temporary feature toggles (fan / zzz) so the popover keeps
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
