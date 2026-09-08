//
//  SettingsWindowController.swift
//  snap
//
//  AppKit-owned settings window with the same titlebar layout as Finder conversion.
//

import AppKit
import SharedUI
import SwiftUI

private enum SnapSettingsWindowLayout {
    static let contentPadding: CGFloat = 20
    static let trafficLightGap: CGFloat = 9
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?
    private var selectedTab = 0
    private var hostingController: NSHostingController<SettingsView>?
    private var tabControl: LiquidGlassTabSwitcher?
    private var titlebarConstraints: [NSLayoutConstraint] = []

    private override init() {
        super.init()
    }

    func present() {
        if let window {
            SnapApplicationActivation.restoreBackgroundSettingsWindow()
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            SettingsFocus.presentWindow(window)
            return
        }

        let tabControl = LiquidGlassTabSwitcher(
            labels: ["Measure", "Pictures", "Record", "Extract", "General"],
            selectedSegment: selectedTab,
            target: self,
            action: #selector(tabDidChange(_:))
        )
        tabControl.setAccessibilityLabel("Settings section")
        self.tabControl = tabControl

        let hostingController = NSHostingController(
            rootView: SettingsView(selectedTab: selectedTab)
        )
        hostingController.safeAreaRegions = []
        hostingController.sizingOptions = .standardBounds
        let initialContentSize = hostingController.view.fittingSize
        self.hostingController = hostingController

        let window = NSWindow(contentViewController: hostingController)
        window.title = "Snap Snap Settings"
        window.styleMask.remove(.resizable)
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        self.window = window

        NSApp.activate(ignoringOtherApps: true)
        window.setContentSize(initialContentSize)
        window.delegate = self
        centerOnCursorScreen(window)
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
        guard let hostingController,
              sender.selectedSegment >= 0 else { return }
        selectedTab = sender.selectedSegment
        hostingController.rootView = SettingsView(selectedTab: selectedTab)
        fitWindowToContent()
    }

    private func fitWindowToContent() {
        guard let window, let hostingController else { return }
        let fittedSize = hostingController.view.fittingSize
        guard fittedSize.width.isFinite,
              fittedSize.height.isFinite,
              fittedSize.width > 0,
              fittedSize.height > 0 else { return }

        let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        window.setContentSize(fittedSize)
        window.setFrameTopLeftPoint(topLeft)
    }

    private func centerOnCursorScreen(_ window: NSWindow) {
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(cursor) }
            ?? NSScreen.main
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

        let trafficLightCenterInset = SnapSettingsWindowLayout.contentPadding
            + closeButton.frame.height / 2
        titlebarConstraints = [
            closeButton.leadingAnchor.constraint(
                equalTo: titlebarView.leadingAnchor,
                constant: SnapSettingsWindowLayout.contentPadding
            ),
            closeButton.centerYAnchor.constraint(
                equalTo: titlebarView.topAnchor,
                constant: trafficLightCenterInset
            ),
            miniaturizeButton.leadingAnchor.constraint(
                equalTo: closeButton.trailingAnchor,
                constant: SnapSettingsWindowLayout.trafficLightGap
            ),
            miniaturizeButton.centerYAnchor.constraint(
                equalTo: closeButton.centerYAnchor
            ),
            zoomButton.leadingAnchor.constraint(
                equalTo: miniaturizeButton.trailingAnchor,
                constant: SnapSettingsWindowLayout.trafficLightGap
            ),
            zoomButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            tabControl.trailingAnchor.constraint(
                equalTo: frameView.trailingAnchor,
                constant: -SnapSettingsWindowLayout.contentPadding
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
