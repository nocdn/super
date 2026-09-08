//
//  SettingsWindowController.swift
//  Ecosystem MCP
//
//  AppKit-owned settings window with the same titlebar layout as Snap.
//

import AppKit
import SharedUI
import SwiftUI

private enum EcosystemSettingsWindowLayout {
    static let contentPadding: CGFloat = 20
    static let trafficLightGap: CGFloat = 9
    static let screenMargin: CGFloat = 20
    static let maximumHeight: CGFloat = 700
}

private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class SettingsContentViewController: NSViewController {
    private let hostingController: NSHostingController<SettingsView>
    private let scrollView = NSScrollView()
    private let documentView = FlippedDocumentView()

    init(selectedTab: Int) {
        hostingController = NSHostingController(
            rootView: SettingsView(selectedTab: selectedTab)
        )
        super.init(nibName: nil, bundle: nil)
        hostingController.safeAreaRegions = []
        hostingController.sizingOptions = .standardBounds
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = documentView
        view = scrollView

        addChild(hostingController)
        documentView.addSubview(hostingController.view)
        hostingController.view.autoresizingMask = [.width, .height]
        _ = resizeDocumentToFit()
    }

    func selectTab(_ selectedTab: Int) -> NSSize {
        loadViewIfNeeded()
        hostingController.rootView = SettingsView(selectedTab: selectedTab)
        let size = resizeDocumentToFit()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        return size
    }

    func fittingContentSize() -> NSSize {
        loadViewIfNeeded()
        return resizeDocumentToFit()
    }

    private func resizeDocumentToFit() -> NSSize {
        hostingController.view.invalidateIntrinsicContentSize()
        let fittedSize = hostingController.view.fittingSize
        guard fittedSize.width.isFinite,
              fittedSize.height.isFinite,
              fittedSize.width > 0,
              fittedSize.height > 0 else { return documentView.frame.size }

        documentView.frame = NSRect(origin: .zero, size: fittedSize)
        hostingController.view.frame = documentView.bounds
        return fittedSize
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?
    private var selectedTab = 0
    private var contentController: SettingsContentViewController?
    private var tabControl: LiquidGlassTabSwitcher?
    private var titlebarConstraints: [NSLayoutConstraint] = []

    private override init() {
        super.init()
    }

    func present() {
        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            SettingsFocus.presentWindow(window)
            return
        }

        let tabControl = LiquidGlassTabSwitcher(
            labels: ["Calendar", "Reminders", "Notes", "General"],
            selectedSegment: selectedTab,
            target: self,
            action: #selector(tabDidChange(_:))
        )
        tabControl.setAccessibilityLabel("Settings section")
        self.tabControl = tabControl

        let screen = screenAtCursor()
        let contentController = SettingsContentViewController(selectedTab: selectedTab)
        self.contentController = contentController

        let window = NSWindow(contentViewController: contentController)
        window.title = "Ecosystem MCP Settings"
        window.styleMask.remove(.resizable)
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window

        NSApp.activate(ignoringOtherApps: true)
        window.setContentSize(fittedWindowSize(
            for: contentController.fittingContentSize(),
            on: screen
        ))
        center(window, on: screen)
        SettingsFocus.presentWindow(window)
        installTitlebarLayout(in: window)
        Task { @MainActor [weak self, weak window] in
            await Task.yield()
            guard let self, let window else { return }
            self.installTitlebarLayout(in: window)
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === self.window else { return }
        installTitlebarLayout(in: window)
    }

    @objc private func tabDidChange(_ sender: NSSegmentedControl) {
        guard let contentController,
              sender.selectedSegment >= 0 else { return }
        selectedTab = sender.selectedSegment
        fitWindowToContent(contentController.selectTab(selectedTab))
    }

    private func fitWindowToContent(_ naturalSize: NSSize) {
        guard let window else { return }
        let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        let screen = window.screen ?? screenAtCursor()
        window.setContentSize(fittedWindowSize(for: naturalSize, on: screen))
        window.setFrameTopLeftPoint(topLeft)
        constrain(window, to: screen)
    }

    private func fittedWindowSize(
        for naturalSize: NSSize,
        on screen: NSScreen?
    ) -> NSSize {
        let availableHeight = screen.map {
            $0.visibleFrame.height
                - (EcosystemSettingsWindowLayout.screenMargin * 2)
        } ?? EcosystemSettingsWindowLayout.maximumHeight
        let maximumHeight = min(
            EcosystemSettingsWindowLayout.maximumHeight,
            availableHeight
        )
        return NSSize(
            width: naturalSize.width,
            height: min(naturalSize.height, maximumHeight)
        )
    }

    private func screenAtCursor() -> NSScreen? {
        let cursor = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(cursor) }
            ?? NSScreen.main
    }

    private func center(_ window: NSWindow, on screen: NSScreen?) {
        guard let visibleFrame = screen?.visibleFrame else {
            window.center()
            return
        }
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2
        ))
    }

    private func constrain(_ window: NSWindow, to screen: NSScreen?) {
        guard let visibleFrame = screen?.visibleFrame else { return }
        var frame = window.frame
        frame.origin.x = min(
            max(frame.minX, visibleFrame.minX),
            visibleFrame.maxX - frame.width
        )
        frame.origin.y = min(
            max(frame.minY, visibleFrame.minY),
            visibleFrame.maxY - frame.height
        )
        window.setFrameOrigin(frame.origin)
    }

    private func installTitlebarLayout(in window: NSWindow) {
        guard titlebarConstraints.isEmpty,
              let closeButton = window.standardWindowButton(.closeButton),
              let miniaturizeButton = window.standardWindowButton(.miniaturizeButton),
              let zoomButton = window.standardWindowButton(.zoomButton),
              let titlebarView = closeButton.superview,
              miniaturizeButton.superview === titlebarView,
              zoomButton.superview === titlebarView,
              let frameView = window.contentView?.superview,
              let tabControl else { return }

        let buttons = [closeButton, miniaturizeButton, zoomButton]
        for button in buttons {
            button.translatesAutoresizingMaskIntoConstraints = false
        }
        tabControl.translatesAutoresizingMaskIntoConstraints = false
        tabControl.setContentHuggingPriority(.required, for: .horizontal)
        frameView.addSubview(tabControl, positioned: .above, relativeTo: nil)

        let trafficLightCenterInset = EcosystemSettingsWindowLayout.contentPadding
            + closeButton.frame.height / 2
        titlebarConstraints = [
            closeButton.leadingAnchor.constraint(
                equalTo: titlebarView.leadingAnchor,
                constant: EcosystemSettingsWindowLayout.contentPadding
            ),
            closeButton.centerYAnchor.constraint(
                equalTo: titlebarView.topAnchor,
                constant: trafficLightCenterInset
            ),
            miniaturizeButton.leadingAnchor.constraint(
                equalTo: closeButton.trailingAnchor,
                constant: EcosystemSettingsWindowLayout.trafficLightGap
            ),
            miniaturizeButton.centerYAnchor.constraint(
                equalTo: closeButton.centerYAnchor
            ),
            zoomButton.leadingAnchor.constraint(
                equalTo: miniaturizeButton.trailingAnchor,
                constant: EcosystemSettingsWindowLayout.trafficLightGap
            ),
            zoomButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            tabControl.trailingAnchor.constraint(
                equalTo: frameView.trailingAnchor,
                constant: -EcosystemSettingsWindowLayout.contentPadding
            ),
            tabControl.widthAnchor.constraint(
                equalToConstant: tabControl.intrinsicContentSize.width
            ),
            tabControl.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
        ]
        NSLayoutConstraint.activate(titlebarConstraints)
        frameView.layoutSubtreeIfNeeded()
    }
}
