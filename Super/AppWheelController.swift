import AppKit
import Combine

/// A radial app switcher. Holding the shortcut, or four fingers on the trackpad, opens a wheel of
/// the running apps around the cursor. Letting go over an app switches to it.
///
/// On the trackpad, tapping a fifth finger down over an app swaps the wheel for Pin on Top (or Unpin
/// Window), Quit, Force Quit, Minimize and Primary Screen for that app; letting go over one does it,
/// and another tap goes back to the apps.
final class AppWheelController: NSObject {
    private let panel = AppWheelPanel()
    private let wheelView = AppWheelView()
    private let hotkey = AppWheelHotkeyMonitor()
    private var settingsObservers: Set<AnyCancellable> = []

    private var isEnabled = false
    private var isObservingTrackpad = false
    private var fourFingerHold = AppWheelFourFingerHold()
    private var isTrackpadPresentation = false

    private var apps: [NSRunningApplication] = []
    /// The wedges on screen, which are the apps' or the actions' depending on `mode`.
    private var geometry: AppWheelGeometry?
    private var appGeometry: AppWheelGeometry?
    private var mode = Mode.apps
    private var screenScale: CGFloat = 2
    /// The pointer is moved when the wheel swaps its wedges, and `NSEvent.mouseLocation` takes a
    /// moment to catch up. Until then the old position would highlight, and buzz, a wedge.
    private var highlightPausedUntil: CFTimeInterval = 0
    private var center: CGPoint = .zero
    private var highlightedIndex: Int?
    private var pointerTracker: CADisplayLink?
    /// Where `movePointer(by:)` has put the pointer. Kept here because the system's own position
    /// lags behind events still on their way, which would lose movement.
    private var movedPointerPosition: CGPoint?
    /// Identifies the latest show or hide, so a stale fade-out can't order out a reopened wheel.
    private var transitionID = 0
    /// Identifies the latest switch, so a late check can't act on an older one.
    private var switchID = 0

    private enum Mode {
        case apps
        /// `returnPointer` is where the pointer was, in global display coordinates with y pointing
        /// down, so that going back to the apps leaves the same app highlighted.
        case actions(appIndex: Int, returnPointer: CGPoint?)
    }

    /// The actions on screen while `mode` is `.actions`.
    private var actions: [AppWheelAction] = []
    /// Pinning at the top, then clockwise Quit, Force Quit, Minimize, and Primary Screen between
    /// Minimize and the pin.
    private static func actions(for app: NSRunningApplication) -> [AppWheelAction] {
        let pin: AppWheelAction = WindowPinController.shared.hasPinnedWindow(of: app) ? .unpinWindow : .pinOnTop
        return [pin, .quit, .forceQuit, .minimize, .primaryScreen]
    }
    private static let firstActionAngle: CGFloat = .pi / 2

    private enum Metrics {
        /// Room around the wheel for the bounce to overshoot into.
        static let overshootMargin: CGFloat = 16
        static let screenInset: CGFloat = 8
    }

    private enum Timing {
        static let fadeIn: TimeInterval = 0.08
        static let fadeOut: TimeInterval = 0.13
        static let pointerSettle: CFTimeInterval = 0.06
    }

    /// How far the pointer travels for a full swipe across the trackpad. The two differ because
    /// the positions are normalized and the trackpad is wider than it is tall, so this keeps the
    /// same speed in both directions.
    private enum PointerTravel {
        static let acrossWidth: CGFloat = 1000
        static let acrossHeight: CGFloat = 615
    }

    override init() {
        super.init()
        panel.contentView = wheelView
        hotkey.onPress = { [weak self] in self?.present() }
        hotkey.onRelease = { [weak self] in self?.commit() }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled

        if enabled {
            if !hotkey.start() {
                SuperLog.error("App Wheel could not create its event tap")
            }
            let settings = SuperSettings.shared
            settings.$appWheelShortcut
                .sink { [hotkey] in hotkey.setShortcut($0) }
                .store(in: &settingsObservers)
            settings.$appWheelFourFingerHoldEnabled
                .sink { [weak self] in self?.setObservingTrackpad($0) }
                .store(in: &settingsObservers)
        } else {
            settingsObservers.removeAll()
            hotkey.stop()
            setObservingTrackpad(false)
            if geometry != nil { dismiss() }
        }
        SuperLog.info("App Wheel enabled=\(enabled)")
    }

    func setShortcutRecordingActive(_ active: Bool) {
        hotkey.setSuspended(active)
    }

    private func setObservingTrackpad(_ observing: Bool) {
        guard observing != isObservingTrackpad else { return }
        isObservingTrackpad = observing
        if observing {
            fourFingerHold = AppWheelFourFingerHold()
            if !MultitouchDeviceListener.shared.addObserver(self) {
                SuperLog.error("App Wheel could not start listening to the trackpad")
            }
        } else {
            MultitouchDeviceListener.shared.removeObserver(self)
            if isTrackpadPresentation { dismiss() }
        }
    }

    private func present() {
        // The hotkey and the trackpad can both ask for the wheel.
        guard geometry == nil else { return }
        let launchOrder = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .sorted { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }
        guard !launchOrder.isEmpty else { return }
        let apps = SuperSettings.shared.appWheelPlacementMemory
            .arrangement(of: launchOrder.map(Self.placementKey), at: Date())
            .map { launchOrder[$0] }

        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { return }

        let frame = screen.frame.insetBy(dx: Metrics.screenInset, dy: Metrics.screenInset)
        let geometry = AppWheelGeometry(count: apps.count, maxRadius: min(frame.width, frame.height) / 2)
        let radius = geometry.radius
        // Normally the cursor is dead centre; near a screen edge the wheel slides to stay visible.
        center = CGPoint(x: mouse.x.appWheelClamped(to: (frame.minX + radius)...(frame.maxX - radius)).rounded(),
                         y: mouse.y.appWheelClamped(to: (frame.minY + radius)...(frame.maxY - radius)).rounded())
        // The pointer comes along when that happens, because it has to start in the hub. There,
        // letting go straight away does nothing, and every app is in its usual direction.
        if hypot(mouse.x - center.x, mouse.y - center.y) > 1, let primaryScreen = NSScreen.screens.first {
            postPointerMove(to: CGPoint(x: center.x, y: primaryScreen.frame.maxY - center.y))
        }

        self.apps = apps
        self.geometry = geometry
        appGeometry = geometry
        mode = .apps
        screenScale = screen.backingScaleFactor
        highlightedIndex = nil
        highlightPausedUntil = 0
        transitionID += 1

        let extent = radius + Metrics.overshootMargin
        panel.setFrame(CGRect(x: center.x - extent, y: center.y - extent, width: extent * 2, height: extent * 2), display: false)
        wheelView.configure(geometry: geometry, apps: apps, scale: screen.backingScaleFactor)

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSCursor.arrow.set()
        wheelView.playOpenAnimation()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Timing.fadeIn
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        startTrackingPointer()
    }

    /// Switches to the highlighted app, or does the highlighted action, and fades the wheel away.
    private func commit() {
        guard panel.isVisible, geometry != nil else { return }
        switch mode {
        case .apps:
            var chosenIndex: Int?
            if let highlightedIndex {
                chosenIndex = highlightedIndex
                switchTo(apps[highlightedIndex])
            }
            dismiss(choosing: chosenIndex)
        case .actions(let appIndex, _):
            let app = apps[appIndex]
            let action = highlightedIndex.map { actions[$0] }
            dismiss()
            if let action { perform(action, on: app) }
        }
    }

    /// How long a switch gets to take effect before the wheel opens the app the way the Dock does.
    private static let switchCheckDelay: TimeInterval = 0.35

    /// `activate()` is only a request, which macOS can quietly turn down, so the wheel checks it
    /// went through and otherwise reopens the app through Launch Services, as a Dock click does.
    private func switchTo(_ app: NSRunningApplication) {
        let name = app.localizedName ?? app.bundleIdentifier ?? "app"
        let previous = NSWorkspace.shared.frontmostApplication
        // With nothing on screen, such as Finder with every window closed or an app whose windows
        // are all minimized, switching would only change the menu bar. The Dock opens or restores
        // a window then, so the wheel does the same.
        if !app.isHidden, !Self.hasWindowOnScreen(app.processIdentifier) {
            SuperLog.info("App Wheel switching to \(name) with no window on screen; reopening")
            reopen(app, name: name)
            return
        }
        if app.isHidden { app.unhide() }
        let accepted = app.activate()
        switchID += 1
        let switchID = switchID
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.switchCheckDelay) { [weak self] in
            guard let self, self.switchID == switchID, !app.isTerminated else { return }
            let front = NSWorkspace.shared.frontmostApplication
            guard front?.processIdentifier != app.processIdentifier else {
                SuperLog.info("App Wheel switched to \(name); from=\(previous?.localizedName ?? "none")")
                return
            }
            // Leave it if the user has since moved on to some other app themselves.
            guard front?.processIdentifier == previous?.processIdentifier else { return }
            SuperLog.warning(
                "App Wheel switch to \(name) did not take; accepted=\(accepted); hidden=\(app.isHidden); front=\(front?.localizedName ?? "none"); reopening"
            )
            self.reopen(app, name: name)
        }
    }

    /// Opens the running app through Launch Services, as a Dock click does: it comes forward, and
    /// it opens or restores a window if none is showing.
    private func reopen(_ app: NSRunningApplication, name: String) {
        guard let url = app.bundleURL else {
            app.activate()
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            DispatchQueue.main.async {
                let now = NSWorkspace.shared.frontmostApplication
                if let error {
                    SuperLog.error("App Wheel could not reopen \(name); \(error.localizedDescription)")
                } else {
                    SuperLog.info("App Wheel reopened \(name); front=\(now?.localizedName ?? "none")")
                }
            }
        }
    }

    /// Whether the app has an ordinary window on screen in the current Space.
    private static func hasWindowOnScreen(_ pid: pid_t) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return list.contains { info in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary) else { return false }
            return bounds.width >= 60 && bounds.height >= 40
        }
    }

    /// Swaps the apps for the actions on the highlighted app, or back again.
    private func toggleActions() {
        guard let appGeometry else { return }
        let current = movedPointerPosition ?? CGEvent(source: nil)?.location
        switch mode {
        case .apps:
            guard let appIndex = highlightedIndex else { return }
            mode = .actions(appIndex: appIndex, returnPointer: current)
            actions = Self.actions(for: apps[appIndex])
            let geometry = AppWheelGeometry(count: actions.count, radius: appGeometry.radius,
                                         firstWedgeAngle: Self.firstActionAngle)
            self.geometry = geometry
            wheelView.configureActions(actions, for: apps[appIndex], geometry: geometry)
            // Starting in the hub means letting go straight away can't quit anything by accident.
            if let primaryScreen = NSScreen.screens.first {
                postPointerMove(to: CGPoint(x: center.x, y: primaryScreen.frame.maxY - center.y))
            }
        case .actions(_, let returnPointer):
            mode = .apps
            geometry = appGeometry
            wheelView.configure(geometry: appGeometry, apps: apps, scale: screenScale, crossfade: true)
            if let returnPointer { postPointerMove(to: returnPointer) }
        }
        highlightedIndex = nil
        highlightPausedUntil = CACurrentMediaTime() + Timing.pointerSettle
        wheelView.playSwitchAnimation()
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    private func perform(_ action: AppWheelAction, on app: NSRunningApplication) {
        let name = app.localizedName ?? "app"
        switch action {
        case .pinOnTop:
            WindowPinController.shared.pinFrontWindow(of: app)
        case .unpinWindow:
            WindowPinController.shared.unpinWindows(of: app)
        case .quit:
            if !app.terminate() { SuperLog.error("App Wheel could not quit \(name)") }
        case .forceQuit:
            if !app.forceTerminate() { SuperLog.error("App Wheel could not force quit \(name)") }
        case .minimize:
            let pid = app.processIdentifier
            // Accessibility calls wait on the app, which may be busy.
            DispatchQueue.global(qos: .userInitiated).async {
                let minimized = Self.minimizeWindows(of: pid)
                DispatchQueue.main.async {
                    if minimized == 0 { SuperLog.info("App Wheel found no windows of \(name) to minimize") }
                }
            }
        case .primaryScreen:
            moveToPrimaryScreen(app)
        }
    }

    /// How long Primary Screen waits for its app to come forward before moving the windows anyway.
    private static let primaryScreenActivationWait: CFTimeInterval = 0.3

    /// Moves the app's windows onto the built-in display and switches to the app there. The app
    /// comes forward first: moving a window doesn't change its stacking, so otherwise it would land
    /// behind the frontmost app's windows and then jump in front of them.
    private func moveToPrimaryScreen(_ app: NSRunningApplication) {
        guard let screens = PrimaryScreenMover.screens() else { return }
        if app.isHidden { app.unhide() }
        app.activate(options: .activateAllWindows)
        whenFrontmost(app, until: CACurrentMediaTime() + Self.primaryScreenActivationWait) { [weak self] in
            self?.moveWindows(of: app, to: screens)
        }
    }

    /// Runs `action` once `app` is frontmost, or at `deadline` if macOS hasn't brought it forward.
    private func whenFrontmost(_ app: NSRunningApplication, until deadline: CFTimeInterval, _ action: @escaping () -> Void) {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier,
              CACurrentMediaTime() < deadline else { return action() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            self?.whenFrontmost(app, until: deadline, action)
        }
    }

    private func moveWindows(of app: NSRunningApplication, to screens: PrimaryScreenMover.Screens) {
        let name = app.localizedName ?? "app"
        let pid = app.processIdentifier
        let display = screens.targetIsBuiltIn ? "built-in display" : "main display"
        let start = CACurrentMediaTime()
        // Accessibility calls wait on the app, which may be busy.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = PrimaryScreenMover.moveWindows(of: pid, to: screens)
            DispatchQueue.main.async {
                guard outcome.windows > 0 else {
                    SuperLog.info("App Wheel found no windows of \(name) to move to the \(display)")
                    NSSound.beep()
                    return
                }
                let milliseconds = Int((CACurrentMediaTime() - start) * 1000)
                SuperLog.info(
                    "App Wheel moved \(outcome.moved) of \(outcome.windows) windows of \(name) to the \(display) in \(milliseconds) ms; failed=\(outcome.failed)"
                )
                // Opens the app the way the Dock does if it didn't come forward.
                if let app = NSRunningApplication(processIdentifier: pid) { self?.switchTo(app) }
            }
        }
    }

    /// Minimizes the app's standard windows, leaving panels and the like alone. Returns how many.
    private nonisolated static func minimizeWindows(of pid: pid_t) -> Int {
        let application = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return 0 }
        var minimized = 0
        for window in windows {
            var subrole: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole)
            guard subrole as? String == kAXStandardWindowSubrole as String else { continue }
            if AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                minimized += 1
            }
        }
        return minimized
    }

    private func dismiss(choosing chosenIndex: Int? = nil) {
        isTrackpadPresentation = false
        stopTrackingPointer()
        movedPointerPosition = nil
        rememberPlacement(choosing: chosenIndex)
        geometry = nil
        appGeometry = nil
        mode = .apps
        apps = []

        transitionID += 1
        let transition = transitionID
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Timing.fadeOut
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.transitionID == transition else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    /// Saved as the wheel closes, so that it doesn't add anything to the time taken to open it.
    private func rememberPlacement(choosing chosenIndex: Int?) {
        let keys = apps.map(Self.placementKey)
        var memory = SuperSettings.shared.appWheelPlacementMemory
        if let chosenIndex {
            memory.recordChoice(of: keys[chosenIndex], wedge: chosenIndex, count: keys.count, at: Date())
        }
        memory.recordShown(keys)
        SuperSettings.shared.appWheelPlacementMemory = memory
    }

    private static func placementKey(for app: NSRunningApplication) -> String {
        app.bundleIdentifier ?? app.bundleURL?.path ?? app.localizedName ?? "unknown"
    }

    /// Moves the pointer on the trackpad gesture's behalf, since macOS doesn't move it for four
    /// fingers. It stays on the wheel's display. `delta` is in points, with y pointing down.
    private func movePointer(by delta: CGVector) {
        guard geometry != nil, let current = movedPointerPosition ?? CGEvent(source: nil)?.location else { return }

        var display: CGDirectDisplayID = 0
        var displayCount: UInt32 = 0
        guard CGGetDisplaysWithPoint(current, 1, &display, &displayCount) == .success, displayCount > 0 else { return }
        let bounds = CGDisplayBounds(display)
        let target = CGPoint(x: (current.x + delta.dx).appWheelClamped(to: bounds.minX...(bounds.maxX - 1)),
                             y: (current.y + delta.dy).appWheelClamped(to: bounds.minY...(bounds.maxY - 1)))
        postPointerMove(to: target)
    }

    /// `target` is in global display coordinates, with y pointing down.
    private func postPointerMove(to target: CGPoint) {
        movedPointerPosition = target
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    /// Checks the pointer every frame while the wheel is open, because it can be anywhere on screen
    /// (past the rim still selects) and a global event monitor doesn't reliably get mouse moves.
    private func startTrackingPointer() {
        guard pointerTracker == nil else { return }
        let tracker = wheelView.displayLink(target: self, selector: #selector(pointerTrackerFired))
        tracker.add(to: .main, forMode: .common)
        pointerTracker = tracker
    }

    private func stopTrackingPointer() {
        pointerTracker?.invalidate()
        pointerTracker = nil
    }

    @objc private func pointerTrackerFired() {
        updateHighlight()
    }

    private func updateHighlight() {
        guard let geometry, CACurrentMediaTime() >= highlightPausedUntil else { return }
        let mouse = NSEvent.mouseLocation
        let index = geometry.wedgeIndex(atOffset: CGPoint(x: mouse.x - center.x, y: mouse.y - center.y))
        guard index != highlightedIndex else { return }

        highlightedIndex = index
        wheelView.setHighlightedIndex(index)
        if index != nil {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }
}

extension AppWheelController: MultitouchDeviceListenerDelegate {
    func multitouchDeviceListener(_ listener: MultitouchDeviceListener, didReceive frame: TrackpadTouchFrame) {
        let contacts = frame.touches.filter(\.isContact).map {
            AppWheelFourFingerHold.Contact(id: $0.id, position: CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)))
        }
        switch fourFingerHold.process(contacts, at: frame.timestamp) {
        case .began:
            guard geometry == nil else { return }
            present()
            isTrackpadPresentation = geometry != nil
        case .moved(let movement):
            guard isTrackpadPresentation else { return }
            movePointer(by: CGVector(dx: movement.dx * PointerTravel.acrossWidth,
                                     dy: -movement.dy * PointerTravel.acrossHeight))
        case .extraFingerLanded:
            guard isTrackpadPresentation else { return }
            toggleActions()
        case .ended:
            guard isTrackpadPresentation else { return }
            commit()
        case .cancelled:
            if isTrackpadPresentation { dismiss() }
        case nil:
            break
        }
    }
}

/// An overlay that never takes focus from the frontmost app. It does take mouse events, so that
/// the app underneath stops choosing the cursor while the pointer is over the wheel.
private final class AppWheelPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private extension CGFloat {
    /// Tolerates an empty range: a wheel as big as the screen simply centres on it.
    func appWheelClamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
