import AppKit
import SwiftUI

public final class LiquidGlassTabSwitcher: NSSegmentedControl {
    public override var mouseDownCanMoveWindow: Bool { false }

    public override func mouseDown(with event: NSEvent) {
        let wasMovable = window?.isMovable
        window?.isMovable = false
        defer {
            if let wasMovable {
                window?.isMovable = wasMovable
            }
        }
        super.mouseDown(with: event)
    }

    public init(
        labels: [String],
        selectedSegment: Int = 0,
        segmentWidth: CGFloat = 80,
        target: AnyObject? = nil,
        action: Selector? = nil
    ) {
        super.init(frame: .zero)

        segmentCount = labels.count
        trackingMode = .selectOne
        segmentStyle = .capsule
        controlSize = .extraLarge
        for (segment, label) in labels.enumerated() {
            setLabel(label, forSegment: segment)
            setWidth(segmentWidth, forSegment: segment)
        }
        self.selectedSegment = selectedSegment
        self.target = target
        self.action = action
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }
}

public struct LiquidGlassTitlebarTabSwitcher: NSViewRepresentable {
    @Binding private var selection: Int
    private let labels: [String]
    private let segmentWidth: CGFloat
    private let accessibilityLabel: String
    private let trailingPadding: CGFloat

    public init(
        labels: [String],
        selection: Binding<Int>,
        segmentWidth: CGFloat = 80,
        accessibilityLabel: String = "Tab",
        trailingPadding: CGFloat = 20
    ) {
        self.labels = labels
        _selection = selection
        self.segmentWidth = segmentWidth
        self.accessibilityLabel = accessibilityLabel
        self.trailingPadding = trailingPadding
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            labels: labels,
            selection: $selection,
            segmentWidth: segmentWidth,
            accessibilityLabel: accessibilityLabel,
            trailingPadding: trailingPadding
        )
    }

    public func makeNSView(context: Context) -> NSView {
        let attachmentView = LiquidGlassTitlebarAttachmentView(frame: .zero)
        attachmentView.windowDidChange = { [weak coordinator = context.coordinator] window in
            coordinator?.install(in: window)
        }
        return attachmentView
    }

    public func updateNSView(
        _ attachmentView: NSView,
        context: Context
    ) {
        context.coordinator.update(
            labels: labels,
            selection: $selection,
            segmentWidth: segmentWidth,
            accessibilityLabel: accessibilityLabel,
            trailingPadding: trailingPadding
        )
        context.coordinator.install(in: attachmentView.window)
    }

    public static func dismantleNSView(
        _ attachmentView: NSView,
        coordinator: Coordinator
    ) {
        (attachmentView as? LiquidGlassTitlebarAttachmentView)?.windowDidChange = nil
        coordinator.uninstall()
    }

    @MainActor
    public final class Coordinator: NSObject {
        var selection: Binding<Int>
        private let control: LiquidGlassTabSwitcher
        private weak var installedWindow: NSWindow?
        private var constraints: [NSLayoutConstraint] = []
        private var standardButtons: [NSButton] = []
        private var trailingPadding: CGFloat
        private var isInstalling = false

        init(
            labels: [String],
            selection: Binding<Int>,
            segmentWidth: CGFloat,
            accessibilityLabel: String,
            trailingPadding: CGFloat
        ) {
            self.selection = selection
            self.trailingPadding = trailingPadding
            control = LiquidGlassTabSwitcher(
                labels: labels,
                selectedSegment: selection.wrappedValue,
                segmentWidth: segmentWidth
            )
            control.setAccessibilityLabel(accessibilityLabel)
            super.init()
            control.target = self
            control.action = #selector(selectionDidChange(_:))
        }

        func update(
            labels: [String],
            selection: Binding<Int>,
            segmentWidth: CGFloat,
            accessibilityLabel: String,
            trailingPadding: CGFloat
        ) {
            self.selection = selection
            self.trailingPadding = trailingPadding
            if control.segmentCount != labels.count {
                control.segmentCount = labels.count
            }
            for (segment, label) in labels.enumerated() {
                control.setLabel(label, forSegment: segment)
                control.setWidth(segmentWidth, forSegment: segment)
            }
            if control.selectedSegment != selection.wrappedValue {
                control.selectedSegment = selection.wrappedValue
            }
            control.setAccessibilityLabel(accessibilityLabel)

            if let trailingConstraint = constraints.first {
                trailingConstraint.constant = -trailingPadding
            }
        }

        func install(in window: NSWindow?) {
            guard !isInstalling else { return }
            guard installedWindow !== window || control.superview == nil else { return }
            isInstalling = true
            defer { isInstalling = false }
            uninstall()
            guard let window else { return }

            window.toolbar = nil
            window.titlebarSeparatorStyle = .none
            window.titlebarAppearsTransparent = true
            window.layoutIfNeeded()

            guard let frameView = window.contentView?.superview,
                  let closeButton = window.standardWindowButton(.closeButton),
                  let miniaturizeButton = window.standardWindowButton(.miniaturizeButton),
                  let zoomButton = window.standardWindowButton(.zoomButton),
                  let titlebarView = closeButton.superview,
                  miniaturizeButton.superview === titlebarView,
                  zoomButton.superview === titlebarView else {
                return
            }

            // NSToolbar wrapping adds its own hover glass. Install beside it in
            // the frame view, exactly like the Finder conversion window.
            standardButtons = [closeButton, miniaturizeButton, zoomButton]
            for button in standardButtons {
                button.translatesAutoresizingMaskIntoConstraints = false
            }
            control.translatesAutoresizingMaskIntoConstraints = false
            frameView.addSubview(control, positioned: .above, relativeTo: nil)
            let trafficLightCenterInset: CGFloat = 20 + closeButton.frame.height / 2
            constraints = [
                control.trailingAnchor.constraint(
                    equalTo: frameView.trailingAnchor,
                    constant: -trailingPadding
                ),
                control.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
                closeButton.leadingAnchor.constraint(
                    equalTo: titlebarView.leadingAnchor,
                    constant: 20
                ),
                closeButton.centerYAnchor.constraint(
                    equalTo: titlebarView.topAnchor,
                    constant: trafficLightCenterInset
                ),
                miniaturizeButton.leadingAnchor.constraint(
                    equalTo: closeButton.trailingAnchor,
                    constant: 9
                ),
                miniaturizeButton.centerYAnchor.constraint(
                    equalTo: closeButton.centerYAnchor
                ),
                zoomButton.leadingAnchor.constraint(
                    equalTo: miniaturizeButton.trailingAnchor,
                    constant: 9
                ),
                zoomButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            ]
            NSLayoutConstraint.activate(constraints)
            frameView.layoutSubtreeIfNeeded()
            installedWindow = window
        }

        func uninstall() {
            NSLayoutConstraint.deactivate(constraints)
            constraints.removeAll()
            control.removeFromSuperview()
            for button in standardButtons {
                button.translatesAutoresizingMaskIntoConstraints = true
            }
            standardButtons.removeAll()
            installedWindow = nil
        }

        @objc private func selectionDidChange(_ sender: NSSegmentedControl) {
            guard sender.selectedSegment >= 0 else { return }
            selection.wrappedValue = sender.selectedSegment
        }
    }
}

@MainActor
private final class LiquidGlassTitlebarAttachmentView: NSView {
    var windowDidChange: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowDidChange?(window)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            windowDidChange?(window)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
