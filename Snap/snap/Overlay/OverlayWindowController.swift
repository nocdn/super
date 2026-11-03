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
    private struct HeldMeasurementInteractionKey: Hashable {
        let measurementID: UUID
        let displayID: CGDirectDisplayID
    }

    private struct OverlayWindowVisibilityState {
        let window: NSWindow
        let alphaValue: CGFloat
        let ignoresMouseEvents: Bool
    }

    private var windows: [OverlayWindow] = []
    private var contextWindow: NSWindow?
    private var selectionInteractionWindow: SelectionInteractionWindow?
    private var heldMeasurementInteractionWindows: [
        HeldMeasurementInteractionKey: HeldMeasurementInteractionWindow
    ] = [:]
    private var heldMeasurementInteractionOrder: [HeldMeasurementInteractionKey] = []
    private var heldMeasurementMissMonitor: Any?
    private var activeMenu: NSMenu?
    var isMenuOpen: Bool { activeMenu != nil }
    private var overlaysAreClickThrough = false
    private var overlayInvisibilityDepth = 0
    private var overlayWindowVisibilityStates: [
        ObjectIdentifier: OverlayWindowVisibilityState
    ] = [:]
    private var displayLink: CADisplayLink?
    private var displayLinkWindowNumber: Int?
    private var displayTick: ((CFTimeInterval) -> Void)?

    override init() {
        super.init()
    }

    func show() {
        let shouldRestoreClickThrough = overlaysAreClickThrough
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
        if shouldRestoreClickThrough {
            setClickThrough(true)
        }
        render(state: AppState.shared)
    }

    func hide() {
        cancelActiveMenu()
        invalidateDisplayLink()
        NotificationCenter.default.removeObserver(
            self,
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        heldMeasurementInteractionWindows.values.forEach {
            $0.parent?.removeChildWindow($0)
            $0.orderOut(nil)
        }
        heldMeasurementInteractionWindows.removeAll()
        heldMeasurementInteractionOrder.removeAll()
        stopHeldMeasurementMissMonitor()
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        contextWindow?.orderOut(nil)
        contextWindow = nil
        selectionInteractionWindow?.orderOut(nil)
        selectionInteractionWindow = nil
        SelectionActionBarController.shared.hide()
        overlaysAreClickThrough = false
        SnapLog.info(.overlay, "overlays hidden")
    }

    func render(state: AppState) {
        let snapshot = OverlayRenderSnapshot(state: state)
        for window in windows {
            window.overlayView.apply(snapshot)
        }
        updateHeldMeasurementInteractions(state: state)
        applyOverlayInvisibilityIfNeeded()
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
        overlaysAreClickThrough = enabled
        for window in windows {
            window.ignoresMouseEvents = enabled
        }
        updateHeldMeasurementInteractions(state: AppState.shared)
    }

    func heldMeasurementInteractionID(for window: NSWindow?) -> UUID? {
        guard let window else { return nil }
        return heldMeasurementInteractionWindows.values.first {
            $0 === window
        }?.measurementID
    }

    func isFullOverlayWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return windows.contains { $0 === window }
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
        orderHeldMeasurementInteractionsFront()
        applyOverlayInvisibilityIfNeeded()
        // What can be done with the area, below it or above when space is tight.
        SelectionActionBarController.shared.show(for: selection.standardized)
        if focus {
            SnapApplicationActivation.activateForTransientUI()
            interactionWindow.makeKey()
        }
    }

    /// `keepingActionBar`: the area is starting to record, and its bar
    /// stays to show that and stop it.
    func hideSelectionInteraction(keepingActionBar: Bool = false) {
        selectionInteractionWindow?.orderOut(nil)
        if keepingActionBar {
            SelectionActionBarController.shared.recordingDidStart()
        } else {
            SelectionActionBarController.shared.hide()
        }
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

        popUp(menu, at: globalPoint)
    }

    /// Briefly hide overlays so a capture path that cannot exclude windows can
    /// still produce a clean image.
    func withOverlaysInvisible<T>(
        _ body: () async throws -> T
    ) async rethrows -> T {
        let shouldWaitForCompositor = !managedOverlayWindows.isEmpty
        overlayInvisibilityDepth += 1
        applyOverlayInvisibilityIfNeeded()
        defer { endOverlayInvisibility() }

        // Allow the compositor one frame before capturing.
        if shouldWaitForCompositor {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 16_000_000)
        }

        return try await body()
    }

    private var managedOverlayWindows: [NSWindow] {
        windows
            + [contextWindow, selectionInteractionWindow].compactMap { $0 }
            + Array(heldMeasurementInteractionWindows.values)
    }

    private func applyOverlayInvisibilityIfNeeded() {
        guard overlayInvisibilityDepth > 0 else { return }
        for window in managedOverlayWindows {
            let identifier = ObjectIdentifier(window)
            if overlayWindowVisibilityStates[identifier] == nil {
                overlayWindowVisibilityStates[identifier] = OverlayWindowVisibilityState(
                    window: window,
                    alphaValue: window.alphaValue,
                    ignoresMouseEvents: window.ignoresMouseEvents
                )
            }
            window.alphaValue = 0
            window.ignoresMouseEvents = true
        }
    }

    private func endOverlayInvisibility() {
        overlayInvisibilityDepth = max(0, overlayInvisibilityDepth - 1)
        guard overlayInvisibilityDepth == 0 else { return }
        for state in overlayWindowVisibilityStates.values {
            state.window.alphaValue = state.alphaValue
            state.window.ignoresMouseEvents = state.ignoresMouseEvents
        }
        overlayWindowVisibilityStates.removeAll()
    }

    func showContextMenu(at globalPoint: CGPoint) {
        AppState.shared.contextMenuLocation = globalPoint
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
            keyEquivalent: ""
        )
        exit.target = self

        popUp(menu, at: globalPoint)
    }

    private func popUp(_ menu: NSMenu, at globalPoint: CGPoint) {
        guard let window = windows.first(where: {
            $0.screen?.frame.contains(globalPoint) == true
        }) ?? windows.first else {
            return
        }

        cancelActiveMenu()
        activeMenu = menu
        guard HotkeyManager.shared.setNativeMenuActive(true) else {
            activeMenu = nil
            HotkeyManager.shared.setNativeMenuActive(false)
            SnapLog.error(.hotkey, "could not suspend Escape while opening menu")
            return
        }
        defer {
            if activeMenu === menu {
                activeMenu = nil
            }
            HotkeyManager.shared.resetMeasurementRayKeys()
            if !HotkeyManager.shared.setNativeMenuActive(false) {
                Task { @MainActor in
                    HotkeyManager.shared.setNativeMenuActive(false)
                }
            }
        }
        let local = window.convertPoint(fromScreen: globalPoint)
        menu.popUp(positioning: nil, at: local, in: window.contentView)
    }

    private func cancelActiveMenu() {
        activeMenu?.cancelTracking()
    }

    private func updateHeldMeasurementInteractions(state: AppState) {
        guard !windows.isEmpty,
              state.hasActiveMeasurementUI,
              !MeasurementSession.shared.isSelectionRecordingActive,
              state.persistentChromeOpacity > 0.001 else {
            heldMeasurementInteractionWindows.values.forEach {
                $0.parent?.removeChildWindow($0)
                $0.orderOut(nil)
            }
            heldMeasurementInteractionWindows.removeAll()
            heldMeasurementInteractionOrder.removeAll()
            stopHeldMeasurementMissMonitor()
            return
        }

        var desiredKeys: Set<HeldMeasurementInteractionKey> = []
        var desiredOrder: [HeldMeasurementInteractionKey] = []
        for screen in NSScreen.screens {
            guard let parentWindow = windows.first(where: {
                $0.screen?.displayID == screen.displayID
            }) else {
                continue
            }
            for measurement in state.heldMeasurements where
                MeasurementChromeRenderer.heldMeasurementIsVisible(
                    measurement,
                    on: screen.frame,
                    allowAcrossDisplays: AppSettings.shared.allowMeasurementsAcrossDisplays
                ) {
                let pillFrame = MeasurementChromeRenderer.heldMeasurementPillFrame(
                    measurement,
                    clampTo: screen.frame,
                    freezeProgress: measurement.isFrozen ? 1 : 0
                )

                let key = HeldMeasurementInteractionKey(
                    measurementID: measurement.id,
                    displayID: screen.displayID
                )
                desiredKeys.insert(key)
                desiredOrder.append(key)
                let hitFrame = pillFrame.insetBy(dx: -3, dy: -3)
                let interactionWindow: HeldMeasurementInteractionWindow
                if let existing = heldMeasurementInteractionWindows[key] {
                    interactionWindow = existing
                    if interactionWindow.frame != hitFrame {
                        interactionWindow.setFrame(hitFrame, display: false)
                    }
                } else {
                    interactionWindow = HeldMeasurementInteractionWindow(
                        frame: hitFrame,
                        measurementID: measurement.id
                    )
                    interactionWindow.onClick = { modifiers in
                        // ⌥-click freezes it (or lets it follow the screen
                        // again); a plain click removes it.
                        if modifiers.contains(.option) {
                            MeasurementSession.shared.toggleHeldMeasurementFrozen(id: measurement.id)
                            return
                        }
                        // The user explicitly interacted with Snap chrome; make
                        // local Command-Z / Command-Y available for that edit.
                        SnapLog.notice(
                            .measure,
                            "held pill click removing id=\(measurement.id)"
                        )
                        MeasurementSession.shared.fadeOutHeldMeasurement(id: measurement.id)
                    }
                    interactionWindow.onRightClick = { [weak self] point in
                        self?.showContextMenu(at: point)
                    }
                    heldMeasurementInteractionWindows[key] = interactionWindow
                    parentWindow.addChildWindow(interactionWindow, ordered: .above)
                    SnapLog.notice(
                        .overlay,
                        "held pill target created id=\(measurement.id) "
                            + "windowNumber=\(interactionWindow.windowNumber) "
                            + "level=\(interactionWindow.level.rawValue) "
                            + "floating=\(interactionWindow.isFloatingPanel) "
                            + "frame=\(SnapLog.r(hitFrame))"
                    )
                }
                if interactionWindow.parent !== parentWindow {
                    interactionWindow.parent?.removeChildWindow(interactionWindow)
                    parentWindow.addChildWindow(interactionWindow, ordered: .above)
                }
                interactionWindow.ignoresMouseEvents = false
                if !interactionWindow.isVisible {
                    interactionWindow.orderFrontRegardless()
                }
            }
        }

        let obsoleteKeys = heldMeasurementInteractionWindows.keys.filter {
            !desiredKeys.contains($0)
        }
        for key in obsoleteKeys {
            if let window = heldMeasurementInteractionWindows[key] {
                SnapLog.notice(
                    .overlay,
                    "held pill target removed id=\(window.measurementID)"
                )
            }
            if let window = heldMeasurementInteractionWindows[key] {
                window.parent?.removeChildWindow(window)
                window.orderOut(nil)
            }
            heldMeasurementInteractionWindows.removeValue(forKey: key)
        }
        if heldMeasurementInteractionOrder != desiredOrder {
            heldMeasurementInteractionOrder = desiredOrder
            orderHeldMeasurementInteractionsFront()
        }
        if heldMeasurementInteractionWindows.isEmpty {
            stopHeldMeasurementMissMonitor()
        } else {
            startHeldMeasurementMissMonitor()
        }
    }

    private func orderHeldMeasurementInteractionsFront() {
        heldMeasurementInteractionOrder
            .compactMap { heldMeasurementInteractionWindows[$0] }
            .forEach { $0.orderFrontRegardless() }
    }

    private func startHeldMeasurementMissMonitor() {
        guard heldMeasurementMissMonitor == nil else { return }
        heldMeasurementMissMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: .leftMouseDown
        ) { [weak self] _ in
            let point = NSEvent.mouseLocation
            Task { @MainActor in
                guard let window = self?.heldMeasurementInteractionWindow(at: point) else {
                    return
                }
                SnapLog.notice(
                    .overlay,
                    "held pill native delivery missed id=\(window.measurementID) "
                        + "point=\(SnapLog.p(point)) windowNumber=\(window.windowNumber)"
                )
                window.orderFrontRegardless()
            }
        }
        if heldMeasurementMissMonitor == nil {
            SnapLog.error(.overlay, "held pill miss monitor failed to install")
        } else {
            SnapLog.notice(.overlay, "held pill miss monitor installed")
        }
    }

    private func stopHeldMeasurementMissMonitor() {
        if let heldMeasurementMissMonitor {
            NSEvent.removeMonitor(heldMeasurementMissMonitor)
            SnapLog.notice(.overlay, "held pill miss monitor removed")
        }
        heldMeasurementMissMonitor = nil
    }

    private func heldMeasurementInteractionWindow(
        at point: CGPoint
    ) -> HeldMeasurementInteractionWindow? {
        heldMeasurementInteractionOrder.reversed().lazy
            .compactMap { self.heldMeasurementInteractionWindows[$0] }
            .first { $0.isVisible && $0.alphaValue > 0.001 && $0.frame.contains(point) }
    }

    @objc private func screensChanged() {
        guard AppState.shared.hasActiveMeasurementUI else { return }
        show()
        if AppState.shared.isShowingRestoredSelection {
            setClickThrough(true)
            if !MeasurementSession.shared.isSelectionRecordingActive,
               let selection = MeasurementSession.shared.committedSelectionRect {
                showSelectionInteraction(for: selection, focus: false)
            }
        } else if !overlaysAreClickThrough {
            makeCursorWindowKey(containing: NSEvent.mouseLocation)
        }
    }

    @objc private func addHorizontalGuide() {
        let point = AppState.shared.contextMenuLocation
        let screen = ScreenGeometry.screen(containing: point)

        AppState.shared.addGuide(
            orientation: .horizontal,
            at: point,
            displayID: screen?.displayID ?? CGMainDisplayID()
        )
    }

    @objc private func addVerticalGuide() {
        let point = AppState.shared.contextMenuLocation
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

private final class HeldMeasurementInteractionWindow: NSPanel {
    let measurementID: UUID
    /// A click, with the modifiers held as it was let go.
    var onClick: ((NSEvent.ModifierFlags) -> Void)? {
        didSet { interactionView.onClick = onClick }
    }
    var onRightClick: ((CGPoint) -> Void)? {
        didSet { interactionView.onRightClick = onRightClick }
    }
    private let interactionView: HeldMeasurementInteractionView

    init(frame: CGRect, measurementID: UUID) {
        self.measurementID = measurementID
        interactionView = HeldMeasurementInteractionView(
            frame: CGRect(origin: .zero, size: frame.size)
        )
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        contentView = interactionView
        var policy = OverlayWindowPolicy.interactive
        policy.sharingType = .readOnly
        policy.ignoresCycle = true
        policy.floatingPanel = true
        policy.acceptsMouseMovedEvents = false
        WindowConfiguration.apply(policy, to: self)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class HeldMeasurementInteractionView: NSView {
    var onClick: ((NSEvent.ModifierFlags) -> Void)?
    var onRightClick: ((CGPoint) -> Void)?
    private var mouseDownLocation: CGPoint?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func scrollWheel(with event: NSEvent) {
        guard let window = window as? HeldMeasurementInteractionWindow else { return }
        MeasurementSession.shared.handleToleranceScroll(event, heldMeasurementID: window.measurementID)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = event.locationInWindow
        if let window = window as? HeldMeasurementInteractionWindow {
            SnapLog.notice(
                .overlay,
                "held pill mouseDown id=\(window.measurementID) "
                    + "point=\(SnapLog.p(window.convertPoint(toScreen: event.locationInWindow)))"
            )
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownLocation = nil }
        let accepted = mouseDownLocation.map { mouseDownLocation in
            hypot(
                event.locationInWindow.x - mouseDownLocation.x,
                event.locationInWindow.y - mouseDownLocation.y
            ) < 3
        } ?? false
        if let window = window as? HeldMeasurementInteractionWindow {
            SnapLog.notice(
                .overlay,
                "held pill mouseUp id=\(window.measurementID) accepted=\(accepted)"
            )
        }
        guard accepted else { return }
        onClick?(event.modifierFlags.intersection(.deviceIndependentFlagsMask))
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let window else { return }
        onRightClick?(window.convertPoint(toScreen: event.locationInWindow))
    }
}

private final class SelectionInteractionView: NSView {
    var onRightClick: ((CGPoint) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func rightMouseDown(with event: NSEvent) {
        guard let window else { return }
        onRightClick?(window.convertPoint(toScreen: event.locationInWindow))
    }
}
