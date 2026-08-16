//
//  RecordingStopStatusItem.swift
//  snap
//
//  Temporary menu-bar recording control. Left-click stops; right-click pauses
//  capture while showing delivery and format options.
//

import AppKit

@MainActor
final class RecordingStopStatusItem: NSObject, NSMenuDelegate {
    static let shared = RecordingStopStatusItem()

    enum RecordingScope {
        case selection
        case fullScreen
    }

    private var statusItem: NSStatusItem?
    private var recordingScope: RecordingScope?
    private var contextMenu: NSMenu?
    private var isContextMenuOpen = false
    private var resumeTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    /// The one live stop control for both selection and full-screen recording.
    /// Routing lives here so callers only declare which recording they started.
    func show(for recordingScope: RecordingScope) {
        hide()
        self.recordingScope = recordingScope

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            self.recordingScope = nil
            SnapLog.error(.capture, "recording stop status item has no button")
            return
        }

        let symbol = NSImage(
            systemSymbolName: "stop.circle.fill",
            accessibilityDescription: "Stop recording"
        )
        let configured = symbol?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        )
        configured?.isTemplate = true
        button.image = configured
        button.toolTip = "Stop recording (right-click for options)"
        button.setAccessibilityLabel("Stop recording")
        button.target = self
        button.action = #selector(handleClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseDown])

        statusItem = item
        if let window = button.window {
            CaptureExclusionRegistry.shared.register(window)
        }
        SnapLog.info(.capture, "recording stop status item shown")
    }

    func hide() {
        resumeTask?.cancel()
        resumeTask = nil
        isContextMenuOpen = false
        contextMenu?.cancelTracking()
        contextMenu = nil
        setSelectionPausedAppearance(false)

        guard let statusItem else {
            recordingScope = nil
            return
        }
        NSStatusBar.system.removeStatusItem(statusItem)
        self.statusItem = nil
        recordingScope = nil
        SnapLog.info(.capture, "recording stop status item removed")
    }

    @objc private func handleClick(_ sender: Any?) {
        guard let event = NSApp.currentEvent,
              let button = sender as? NSStatusBarButton else {
            stopRecording()
            return
        }
        if event.type == .rightMouseDown {
            showContextMenu(for: button, event: event)
        } else {
            stopRecording()
        }
    }

    private func showContextMenu(for button: NSStatusBarButton, event: NSEvent) {
        guard statusItem != nil, recordingScope != nil, !isContextMenuOpen else { return }

        resumeTask?.cancel()
        resumeTask = nil
        isContextMenuOpen = true
        RegionRecorder.shared.setPaused(true)
        setSelectionPausedAppearance(true)

        let menu = makeContextMenu()
        menu.delegate = self
        contextMenu = menu
        NSMenu.popUpContextMenu(menu, with: event, for: button)
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(menuItem("Stop Recording", action: #selector(stopFromMenu(_:))))
        menu.addItem(.separator())
        menu.addItem(menuItem("Save Recording", action: #selector(saveFromMenu(_:)), key: "s"))
        menu.addItem(menuItem("Copy Recording", action: #selector(copyFromMenu(_:)), key: "c"))
        menu.addItem(.separator())
        menu.addItem(menuItem("Save as GIF", action: #selector(saveAsGIFFromMenu(_:))))
        menu.addItem(menuItem("Save as MP4", action: #selector(saveAsMP4FromMenu(_:))))
        return menu
    }

    private func menuItem(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.isEnabled = true
        if !key.isEmpty {
            item.keyEquivalentModifierMask = .command
        }
        return item
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === contextMenu, isContextMenuOpen else { return }
        isContextMenuOpen = false
        contextMenu = nil

        // Let the menu window leave the compositor before accepting frames again.
        resumeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.statusItem != nil,
                  self.recordingScope != nil else { return }
            RegionRecorder.shared.setPaused(false)
            self.setSelectionPausedAppearance(false)
            self.resumeTask = nil
        }
    }

    @objc private func stopFromMenu(_ sender: Any?) {
        stopRecording()
    }

    @objc private func saveFromMenu(_ sender: Any?) {
        stopRecording(destination: .save)
    }

    @objc private func copyFromMenu(_ sender: Any?) {
        stopRecording(destination: .copy)
    }

    @objc private func saveAsGIFFromMenu(_ sender: Any?) {
        stopRecording(destination: .save, outputFormat: .gif)
    }

    @objc private func saveAsMP4FromMenu(_ sender: Any?) {
        stopRecording(destination: .save, outputFormat: .mp4)
    }

    private func stopRecording(
        destination: RecordingDeliveryIntent = .automatic,
        outputFormat: RecordingFormat? = nil
    ) {
        // Capture and clear before invoking so a double-click cannot re-enter.
        let recordingScope = recordingScope
        hide()
        guard let recordingScope else { return }
        Task { @MainActor in
            switch recordingScope {
            case .selection:
                await MeasurementSession.shared.stopSelectionRecording(
                    destination: destination,
                    outputFormat: outputFormat
                )
            case .fullScreen:
                await FullScreenRecordingService.shared.stop(
                    destination: destination,
                    outputFormat: outputFormat
                )
            }
        }
    }

    private func setSelectionPausedAppearance(_ paused: Bool) {
        guard recordingScope == .selection || !paused else { return }
        MeasurementSession.shared.setSelectionRecordingPaused(paused)
    }
}
