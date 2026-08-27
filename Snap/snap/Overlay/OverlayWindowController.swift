//
//  OverlayWindowController.swift
//  snap
//
//  Borderless full-screen overlays on every display — measurement UI only.
//

import AppKit
import Foundation
import QuartzCore

@MainActor
final class OverlayWindowController: NSObject {
    private var windows: [OverlayWindow] = []
    private var contextWindow: NSWindow?
    private var selectionInteractionWindow: SelectionInteractionWindow?
    private var displayLink: CADisplayLink?
    private var displayLinkWindowNumber: Int?
    private var displayTick: ((CFTimeInterval) -> Void)?

    override init() {
        super.init()
    }

    func show() {
        hide()

        for screen in NSScreen.screens {
            let window = OverlayWindow(screen: screen)
            window.orderFrontRegardless()
            windows.append(window)

            SnapLog.info(
                .overlay,
                "overlay up screen=\(screen.localizedName) windowNumber=\(window.windowNumber) frame=\(SnapLog.r(screen.frame))"
            )
        }
        // Rebuild the overlays if the display configuration changes.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        rebuildDisplayLink(containing: NSEvent.mouseLocation)
    }

    func hide() {
        invalidateDisplayLink()
        NotificationCenter.default.removeObserver(
            self,
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        contextWindow?.orderOut(nil)
        contextWindow = nil
        selectionInteractionWindow?.orderOut(nil)
        selectionInteractionWindow = nil
        SnapLog.info(.overlay, "overlays hidden")
    }

    func render(state: AppState) {
        let snapshot = OverlayRenderSnapshot(state: state)
        for window in windows {
            window.overlayView.apply(snapshot)
        }
    }

    /// Drive measurement rendering from the display currently containing the
    /// cursor. NSView supplies a display-synchronised CADisplayLink and pauses it
    /// automatically when the source view is not visible.
    func startDisplayLink(_ tick: @escaping (CFTimeInterval) -> Void) {
        displayTick = tick
        rebuildDisplayLink(containing: NSEvent.mouseLocation)
    }

    func updateDisplayLinkScreen(containing point: CGPoint) {
        guard let window = windows.first(where: { $0.screen?.frame.contains(point) == true })
                ?? windows.first else { return }
        guard window.windowNumber != displayLinkWindowNumber else { return }
        if !AppState.shared.isShowingRestoredSelection {
            makeCursorWindowKey(containing: point)
        }
        rebuildDisplayLink(containing: point)
    }

    func makeCursorWindowKey(containing point: CGPoint) {
        guard let window = windows.first(where: { $0.screen?.frame.contains(point) == true })
                ?? windows.first else { return }
        window.makeKey()
    }

    func stopDisplayLink() {
        displayTick = nil
        invalidateDisplayLink()
    }

    private func rebuildDisplayLink(containing point: CGPoint) {
        guard displayTick != nil,
              let window = windows.first(where: { $0.screen?.frame.contains(point) == true })
                ?? windows.first else {
            return
        }
        invalidateDisplayLink()
        let link = window.overlayView.displayLink(
            target: self,
            selector: #selector(displayLinkDidFire(_:))
        )
        DisplayLinkSetup.install(link)
        displayLink = link
        displayLinkWindowNumber = window.windowNumber
    }

    private func invalidateDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkWindowNumber = nil
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        displayTick?(link.timestamp)
    }

    /// When true, measurement overlays ignore mouse so the desktop stays usable
    /// (used while a selection recording is active).
    func setClickThrough(_ enabled: Bool) {
        for window in windows {
            window.ignoresMouseEvents = enabled
        }
    }

    func showSelectionInteraction(for selection: CGRect, focus: Bool) {
        let frame = selection.standardized.insetBy(dx: -2, dy: -2)
        guard frame.width >= 1, frame.height >= 1 else { return }
        let interactionWindow: SelectionInteractionWindow
        if let existing = selectionInteractionWindow {
            interactionWindow = existing
            interactionWindow.setFrame(frame, display: false)
        } else {
            interactionWindow = SelectionInteractionWindow(frame: frame)
            interactionWindow.onRightClick = { [weak self] point in
                self?.showSelectionMenu(at: point)
            }
            selectionInteractionWindow = interactionWindow
        }
        interactionWindow.ignoresMouseEvents = false
        interactionWindow.orderFrontRegardless()
        if focus {
            SnapApplicationActivation.activateForTransientUI()
            interactionWindow.makeKey()
        }
    }

    func hideSelectionInteraction() {
        selectionInteractionWindow?.orderOut(nil)
    }

    /// One native menu shared by the committed selection overlay and its size pill.
    func showSelectionMenu(at globalPoint: CGPoint) {
        let menu = NSMenu(title: "Selection")
        menu.autoenablesItems = false

        let screenshot = menu.addItem(
            withTitle: "Screenshot",
            action: #selector(selectionScreenshot),
            keyEquivalent: ""
        )
        screenshot.target = self

        let record = NSMenuItem(title: "Screen Record", action: nil, keyEquivalent: "")
        let formatMenu = NSMenu(title: "Screen Record")
        formatMenu.autoenablesItems = false
        for format in RecordingFormat.allCases {
            let formatItem = formatMenu.addItem(
                withTitle: format.displayName,
                action: #selector(selectionScreenRecord(_:)),
                keyEquivalent: ""
            )
            formatItem.target = self
            formatItem.representedObject = format.rawValue
        }
        record.submenu = formatMenu
        menu.addItem(record)

        guard let window = windows.first(where: {
            $0.screen?.frame.contains(globalPoint) == true
        }) ?? windows.first else { return }

        let local = window.convertPoint(fromScreen: globalPoint)
        menu.popUp(positioning: nil, at: local, in: window.contentView)
    }

    /// Briefly hide overlays so a capture path that cannot exclude windows can
    /// still produce a clean image.
    func withOverlaysInvisible<T>(
        _ body: () async throws -> T
    ) async rethrows -> T {
        let hiddenWindows: [NSWindow] = windows
            + [contextWindow, selectionInteractionWindow].compactMap { $0 }
        guard !hiddenWindows.isEmpty else {
            return try await body()
        }
        let priorStates = hiddenWindows.map { (window: $0, alpha: $0.alphaValue) }
        for window in hiddenWindows {
            window.alphaValue = 0
        }

        // Allow the compositor one frame before capturing.
        await Task.yield()
        try? await Task.sleep(nanoseconds: 16_000_000)

        defer {
            for state in priorStates {
                state.window.alphaValue = state.alpha
            }
        }

        return try await body()
    }

    func showContextMenu(at globalPoint: CGPoint) {
        let menu = NSMenu(title: "Snap Snap")
        menu.autoenablesItems = false

        let addH = menu.addItem(
            withTitle: "Add Horizontal Guide",
            action: #selector(addHorizontalGuide),
            keyEquivalent: "h"
        )
        addH.target = self

        let addV = menu.addItem(
            withTitle: "Add Vertical Guide",
            action: #selector(addVerticalGuide),
            keyEquivalent: "v"
        )
        addV.target = self

        menu.addItem(.separator())

        let holdH = menu.addItem(
            withTitle: "Hold Horizontal Distance",
            action: #selector(holdH),
            keyEquivalent: "H"
        )
        holdH.target = self

        let holdV = menu.addItem(
            withTitle: "Hold Vertical Distance",
            action: #selector(holdV),
            keyEquivalent: "V"
        )
        holdV.target = self

        let holdBox = menu.addItem(
            withTitle: "Hold Box Measurement",
            action: #selector(holdBox),
            keyEquivalent: "b"
        )
        holdBox.target = self

        menu.addItem(.separator())

        let shot = menu.addItem(
            withTitle: "Capture Asset",
            action: #selector(captureClean),
            keyEquivalent: "s"
        )
        shot.target = self
        shot.keyEquivalentModifierMask = .command

        let shotAnnot = menu.addItem(
            withTitle: "Capture with Measurements",
            action: #selector(captureAnnot),
            keyEquivalent: "s"
        )
        shotAnnot.target = self
        shotAnnot.keyEquivalentModifierMask = [.command, .shift]

        menu.addItem(.separator())

        let clearG = menu.addItem(
            withTitle: "Clear Guides",
            action: #selector(clearGuides),
            keyEquivalent: ""
        )
        clearG.target = self

        let clearH = menu.addItem(
            withTitle: "Clear Held Measurements",
            action: #selector(clearHeld),
            keyEquivalent: ""
        )
        clearH.target = self

        menu.addItem(.separator())

        let exit = menu.addItem(
            withTitle: "Exit Measure Mode",
            action: #selector(exitMeasure),
            keyEquivalent: "\u{1b}"
        )
        exit.target = self

        // Pop the menu from the overlay window under the cursor.
        guard let window = windows.first(where: {
            $0.screen?.frame.contains(globalPoint) == true
        }) ?? windows.first else {
            return
        }

        let local = window.convertPoint(fromScreen: globalPoint)
        menu.popUp(positioning: nil, at: local, in: window.contentView)
    }

    @objc private func screensChanged() {
        guard AppState.shared.hasActiveMeasurementUI else { return }
        show()
        if AppState.shared.isShowingRestoredSelection {
            setClickThrough(true)
            if let selection = MeasurementSession.shared.committedSelectionRect {
                showSelectionInteraction(for: selection, focus: false)
            }
        } else {
            makeCursorWindowKey(containing: NSEvent.mouseLocation)
        }
    }

    @objc private func addHorizontalGuide() {
        let point = AppState.shared.overlayFrame?.cursorGlobal ?? NSEvent.mouseLocation
        let screen = ScreenGeometry.screen(containing: point)

        AppState.shared.addGuide(
            orientation: .horizontal,
            at: point,
            displayID: screen?.displayID ?? CGMainDisplayID()
        )
    }

    @objc private func addVerticalGuide() {
        let point = AppState.shared.overlayFrame?.cursorGlobal ?? NSEvent.mouseLocation
        let screen = ScreenGeometry.screen(containing: point)

        AppState.shared.addGuide(
            orientation: .vertical,
            at: point,
            displayID: screen?.displayID ?? CGMainDisplayID()
        )
    }

    @objc private func holdH() {
        AppState.shared.holdHorizontalDistance()
    }

    @objc private func holdV() {
        AppState.shared.holdVerticalDistance()
    }

    @objc private func holdBox() {
        AppState.shared.holdCurrentBox()
    }

    @objc private func captureClean() {
        Task {
            await MeasurementSession.shared.captureCurrent(style: .cleanAsset)
        }
    }

    @objc private func captureAnnot() {
        Task {
            await MeasurementSession.shared.captureCurrent(style: .withMeasurements)
        }
    }

    @objc private func clearGuides() {
        AppState.shared.clearGuides()
    }

    @objc private func clearHeld() {
        AppState.shared.clearHeldMeasurements()
    }

    @objc private func exitMeasure() {
        AppState.shared.stopMeasuring()
    }

    @objc private func selectionScreenshot() {
        Task {
            await MeasurementSession.shared.captureSelectionToClipboard()
        }
    }

    @objc private func selectionScreenRecord(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let format = RecordingFormat(rawValue: rawValue) else { return }
        Task {
            await MeasurementSession.shared.startSelectionRecording(format: format)
        }
    }
}

// MARK: - Window

final class OverlayWindow: NSWindow {
    let overlayView: OverlayView

    init(screen: NSScreen) {
        overlayView = OverlayView(frame: screen.frame)

        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        setFrame(screen.frame, display: true)
        contentView = overlayView
        var policy = OverlayWindowPolicy.interactive
        policy.sharingType = .readOnly
        WindowConfiguration.apply(policy, to: self)
    }

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }
}

private final class SelectionInteractionWindow: NSPanel {
    var onRightClick: ((CGPoint) -> Void)? {
        didSet { interactionView.onRightClick = onRightClick }
    }
    private let interactionView = SelectionInteractionView()

    init(frame: CGRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        contentView = interactionView
        var policy = OverlayWindowPolicy.interactive
        policy.sharingType = .readOnly
        policy.ignoresCycle = true
        WindowConfiguration.apply(policy, to: self)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class SelectionInteractionView: NSView {
    var onRightClick: ((CGPoint) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func rightMouseDown(with event: NSEvent) {
        guard let window else { return }
        onRightClick?(window.convertPoint(toScreen: event.locationInWindow))
    }
}
