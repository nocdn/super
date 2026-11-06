import AppKit
import Combine

/// A radial app switcher. Holding the shortcut, or four fingers on the trackpad, opens a wheel of
/// the running apps around the cursor. Letting go over an app switches to it.
final class AppWheelController: NSObject {
    private let panel = AppWheelPanel()
    private let wheelView = AppWheelView()
    private let hotkey = AppWheelHotkeyMonitor()
    private var settingsObservers: Set<AnyCancellable> = []

    private var isEnabled = false
    private var isObservingTrackpad = false
    private var fourFingerHold = AppWheelFourFingerHold()

    private var apps: [NSRunningApplication] = []
    private var geometry: AppWheelGeometry?
    private var center: CGPoint = .zero
    private var highlightedIndex: Int?
    private var pointerTracker: CADisplayLink?
    /// Where `movePointer(by:)` has put the pointer. Kept here because the system's own position
    /// lags behind events still on their way, which would lose movement.
    private var movedPointerPosition: CGPoint?
    /// Identifies the latest show or hide, so a stale fade-out can't order out a reopened wheel.
    private var transitionID = 0

    private enum Metrics {
        /// Room around the wheel for the bounce to overshoot into.
        static let overshootMargin: CGFloat = 16
        static let screenInset: CGFloat = 8
    }

    private enum Timing {
        static let fadeIn: TimeInterval = 0.08
        static let fadeOut: TimeInterval = 0.13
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
        highlightedIndex = nil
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

    /// Switches to the highlighted app, if any, and fades the wheel away.
    private func commit() {
        guard panel.isVisible, geometry != nil else { return }
        var chosenIndex: Int?
        if let highlightedIndex {
            chosenIndex = highlightedIndex
            let app = apps[highlightedIndex]
            if app.isHidden { app.unhide() }
            app.activate()
        }
        dismiss(choosing: chosenIndex)
    }

    private func dismiss(choosing chosenIndex: Int? = nil) {
        stopTrackingPointer()
        movedPointerPosition = nil
        rememberPlacement(choosing: chosenIndex)
        geometry = nil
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
        guard let geometry else { return }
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
            present()
        case .moved(let movement):
            movePointer(by: CGVector(dx: movement.dx * PointerTravel.acrossWidth,
                                     dy: -movement.dy * PointerTravel.acrossHeight))
        case .ended:
            commit()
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
