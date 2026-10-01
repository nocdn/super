import AppKit

/// Brief native confirmation popover attached to Super’s menu-bar extra.
@MainActor
final class MenuBarConfirmationPopover: NSObject, NSPopoverDelegate {
    static let shared = MenuBarConfirmationPopover()

    private var popover: NSPopover?
    private var dismissItem: DispatchWorkItem?
    private static let visibleDuration: TimeInterval = 1
    private static let horizontalPadding: CGFloat = 12
    private static let verticalPadding: CGFloat = 8

    private override init() {
        super.init()
    }

    func show(feature: String, isEnabled: Bool, detail: String? = nil) {
        present(
            Self.makeContent(feature: feature, isEnabled: isEnabled, detail: detail),
            autoDismiss: true
        )
    }

    func dismiss() {
        dismissItem?.cancel()
        dismissItem = nil
        popover?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        if popover === notification.object as? NSPopover {
            dismissItem?.cancel()
            dismissItem = nil
            popover = nil
        }
    }

    private func present(_ content: NSView, autoDismiss: Bool) {
        guard let button = Self.menuBarButton() else {
            SuperLog.warning("menu bar confirmation skipped; status item button not found")
            return
        }

        dismissItem?.cancel()
        popover?.close()

        // Chrome intentionally left native: the popover material is
        // translucent and shows the desktop behind it, so forcing an
        // appearance only made it render inconsistently dark.
        let container = NSView()
        container.addSubview(content)
        container.frame = content.frame

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let contentController = NSViewController()
        contentController.view = container
        popover.contentViewController = contentController
        self.popover = popover

        let present = { [weak self, weak button, weak popover] in
            guard let self, let button, let popover, self.popover === popover else {
                return
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if autoDismiss {
                self.scheduleDismiss()
            }
        }

        if button.isHighlighted {
            // The menu extra is open; click it closed so the popover is visible.
            button.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: present)
        } else {
            DispatchQueue.main.async(execute: present)
        }
    }

    private func scheduleDismiss() {
        let work = DispatchWorkItem { [weak self] in
            self?.popover?.performClose(nil)
        }
        dismissItem?.cancel()
        dismissItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.visibleDuration, execute: work)
    }

    private static func makeContent(feature: String, isEnabled: Bool, detail: String?) -> NSView {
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
