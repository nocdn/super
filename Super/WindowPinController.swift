import AppKit
import CoreMedia
import ScreenCaptureKit

/// Keeps a window from another app above everything else, from the App Wheel's Pin on Top.
///
/// macOS only lets an app order its own windows, and raising another app's window through
/// Accessibility still leaves it below the frontmost app. So while the pinned window's app isn't
/// frontmost, Super shows a live ScreenCaptureKit copy of it in a floating panel exactly over it.
/// Clicking the copy brings the real window forward. A short arc just outside the window's top-left
/// corner shows it's pinned; clicking the arc unpins it.
final class WindowPinController {
    static let shared = WindowPinController()

    private var pins: [CGWindowID: PinnedWindow] = [:]
    private var starting: Set<CGWindowID> = []

    private init() {}

    func hasPinnedWindow(of app: NSRunningApplication) -> Bool {
        pins.values.contains { $0.processIdentifier == app.processIdentifier && !$0.isEnding }
    }

    /// Pins the app's frontmost window on the current Space.
    func pinFrontWindow(of app: NSRunningApplication) {
        let name = app.localizedName ?? app.bundleIdentifier ?? "app"
        guard let windowID = Self.frontWindowID(of: app.processIdentifier) else {
            SuperLog.info("Pin on Top found no window of \(name) on this Space")
            NSSound.beep()
            return
        }
        guard pins[windowID] == nil, !starting.contains(windowID) else { return }
        starting.insert(windowID)
        Task { @MainActor in
            defer { self.starting.remove(windowID) }
            do {
                let pinned = try await PinnedWindow.start(
                    windowID: windowID,
                    processIdentifier: app.processIdentifier,
                    appName: name
                )
                pinned.onEnd = { ended in
                    let controller = WindowPinController.shared
                    guard controller.pins[ended.windowID] === ended else { return }
                    controller.pins[ended.windowID] = nil
                }
                self.pins[windowID] = pinned
                SuperLog.info("Pinned \(name) window \(windowID) on top")
            } catch {
                SuperLog.error("Pin on Top could not pin \(name)", error: error)
                NSSound.beep()
            }
        }
    }

    func unpinWindows(of app: NSRunningApplication) {
        for pinned in pins.values where pinned.processIdentifier == app.processIdentifier {
            pinned.unpin(reason: "unpinned from the App Wheel")
        }
    }

    /// The app's frontmost ordinary window that's on screen, in CGWindowList's front-to-back order.
    private static func frontWindowID(of pid: pid_t) -> CGWindowID? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                  bounds.width >= 60, bounds.height >= 40,
                  let number = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            return number
        }
        return nil
    }
}

// MARK: - Pinned window

/// One pinned window: its live copy, the arc that marks it, and the tracking that keeps both over
/// the real window.
final class PinnedWindow {
    enum PinError: LocalizedError {
        case windowNotShareable

        var errorDescription: String? {
            switch self {
            case .windowNotShareable: "ScreenCaptureKit did not list the window. Check Screen Recording permission for Super."
            }
        }
    }

    let windowID: CGWindowID
    let processIdentifier: pid_t
    let appName: String
    var onEnd: ((PinnedWindow) -> Void)?

    private let mirrorPanel = PinnedWindowPanel()
    private let mirrorView = PinnedWindowMirrorView()
    private let indicatorPanel = PinnedWindowPanel()
    private let indicatorView = PinnedWindowIndicatorView()
    private let output = PinnedWindowStreamOutput()
    private let captureQueue = DispatchQueue(label: "bartoszbak.org.Super.PinnedWindow.capture")

    private var stream: SCStream?
    private var filter: SCContentFilter?
    private var captureSize: CGSize = .zero
    private var tracker: Timer?
    private var observers: [NSObjectProtocol] = []

    /// The real window's frame in AppKit screen coordinates.
    private var frame: CGRect = .zero
    private var isOnScreen = false
    private var cornerRadius: CGFloat?
    private var hasFrame = false
    private var isMirrorShown = false
    private var isIndicatorShown = false
    private(set) var isEnding = false
    private var hasShownMirror = false
    private var mirrorTransition = 0

    private enum Metrics {
        /// Room past the window's edge for the arc and its shadow.
        static let arcGap: CGFloat = 6
        static let arcWidth: CGFloat = 5
        /// Half the arc's sweep, either side of the corner's diagonal.
        static let arcHalfSweep: CGFloat = .pi / 9
        static let indicatorPadding: CGFloat = 10
        static let fallbackCornerRadius: CGFloat = 16
    }

    private enum Timing {
        static let trackInterval: TimeInterval = 1.0 / 60
        static let mirrorFade: TimeInterval = 0.16
        static let endLinger: TimeInterval = 0.4
    }

    private init(windowID: CGWindowID, processIdentifier: pid_t, appName: String) {
        self.windowID = windowID
        self.processIdentifier = processIdentifier
        self.appName = appName

        mirrorPanel.contentView = mirrorView
        mirrorPanel.hasShadow = true
        mirrorView.onMouseDown = { [weak self] in self?.focusRealWindow() }

        indicatorPanel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        indicatorPanel.contentView = indicatorView
        indicatorPanel.allowsToolTipsWhenApplicationIsInactive = true
        indicatorView.toolTip = "\(appName) is pinned on top. Click to unpin."
        indicatorView.onClick = { [weak self] in self?.unpin(reason: "unpinned from its corner") }
    }

    static func start(windowID: CGWindowID, processIdentifier: pid_t, appName: String) async throws -> PinnedWindow {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw PinError.windowNotShareable
        }
        let pinned = PinnedWindow(windowID: windowID, processIdentifier: processIdentifier, appName: appName)
        try await pinned.startCapture(of: window)
        pinned.startTracking()
        return pinned
    }

    func unpin(reason: String) {
        guard !isEnding else { return }
        isEnding = true
        SuperLog.info("Unpinned \(appName) window \(windowID); \(reason)")
        tracker?.invalidate()
        tracker = nil
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
        output.onFrame = nil
        output.onStop = nil
        if let stream {
            Task { try? await stream.stopCapture() }
        }
        stream = nil
        setMirrorShown(false, animated: true)
        isIndicatorShown = false
        indicatorView.disappear { [indicatorPanel] in indicatorPanel.orderOut(nil) }
        // Stays alive until both fades finish, then lets go.
        DispatchQueue.main.asyncAfter(deadline: .now() + Timing.endLinger) {
            MainActor.assumeIsolated {
                self.mirrorPanel.orderOut(nil)
                self.indicatorPanel.orderOut(nil)
                self.onEnd?(self)
            }
        }
    }

    // MARK: Capture

    private func startCapture(of window: SCWindow) async throws {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        self.filter = filter
        let configuration = streamConfiguration(for: window.frame.size, scale: CGFloat(filter.pointPixelScale))
        captureSize = window.frame.size

        output.onFrame = { [weak self] frame in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.show(frame) }
            }
        }
        output.onStop = { [weak self] error in
            let description = error.localizedDescription
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.unpin(reason: "capture stopped: \(description)") }
            }
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: captureQueue)
        try await stream.startCapture()
        self.stream = stream
    }

    private func streamConfiguration(for size: CGSize, scale: CGFloat) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int((size.width * scale).rounded()))
        configuration.height = max(1, Int((size.height * scale).rounded()))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.captureResolution = .best
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.queueDepth = 5
        return configuration
    }

    /// Keeps the capture at the window's own size, so the copy is pixel for pixel.
    private func updateCaptureSizeIfNeeded() {
        guard let stream, let filter,
              abs(frame.width - captureSize.width) >= 1 || abs(frame.height - captureSize.height) >= 1 else { return }
        captureSize = frame.size
        let configuration = streamConfiguration(for: frame.size, scale: CGFloat(filter.pointPixelScale))
        stream.updateConfiguration(configuration) { error in
            if let error {
                SuperLog.warning("Pinned window capture resize failed; \(error.localizedDescription)")
            }
        }
    }

    private func show(_ frame: PinnedWindowFrame) {
        guard !isEnding else { return }
        mirrorView.display(frame.surface)
        if cornerRadius == nil, let measured = frame.cornerRadiusPixels, let filter {
            cornerRadius = measured / CGFloat(filter.pointPixelScale)
            SuperLog.info("Pinned \(appName) window corner radius=\(cornerRadius ?? 0)")
        }
        if !hasFrame {
            hasFrame = true
            mirrorPanel.invalidateShadow()
            update()
        }
    }

    // MARK: Tracking

    private func startTracking() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil,
                                            queue: .main) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, app?.processIdentifier == self.processIdentifier else { return }
                self.unpin(reason: "its app quit")
            }
        })
        // Window moves and resizes don't post notifications to other apps, so the frame is polled.
        let timer = Timer(timeInterval: Timing.trackInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tracker = timer
        update()
    }

    private func update() {
        guard !isEnding else { return }
        guard let info = Self.windowInfo(windowID) else {
            unpin(reason: "its window closed")
            return
        }
        isOnScreen = info.isOnScreen
        if info.frame != frame {
            frame = info.frame
            mirrorPanel.setFrame(frame, display: false)
            updateCaptureSizeIfNeeded()
            if isIndicatorShown { placeIndicator() }
        }

        let appIsFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier
        let showMirror = hasFrame && isOnScreen && !appIsFrontmost
        // Fades in the first time, as the window is pinned; after that it swaps in place.
        setMirrorShown(showMirror, animated: showMirror && !hasShownMirror)
        if showMirror { hasShownMirror = true }
        setIndicatorShown(hasFrame && isOnScreen)
    }

    private func setMirrorShown(_ shown: Bool, animated: Bool) {
        guard shown != isMirrorShown else { return }
        isMirrorShown = shown
        mirrorTransition += 1
        let transition = mirrorTransition
        if shown {
            mirrorPanel.setFrame(frame, display: true)
            mirrorPanel.alphaValue = animated ? 0 : 1
            mirrorPanel.orderFrontRegardless()
            if indicatorPanel.isVisible { indicatorPanel.orderFrontRegardless() }
            if animated { fadeMirror(to: 1, transition: transition) }
        } else if animated {
            fadeMirror(to: 0, transition: transition)
        } else {
            mirrorPanel.orderOut(nil)
        }
    }

    private func fadeMirror(to alpha: CGFloat, transition: Int) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Timing.mirrorFade
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            mirrorPanel.animator().alphaValue = alpha
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, alpha == 0, self.mirrorTransition == transition else { return }
                self.mirrorPanel.orderOut(nil)
            }
        }
    }

    private func setIndicatorShown(_ shown: Bool) {
        guard shown != isIndicatorShown else { return }
        isIndicatorShown = shown
        if shown {
            placeIndicator()
            indicatorPanel.orderFrontRegardless()
            indicatorView.appear()
        } else {
            indicatorView.disappear { [weak self] in
                guard let self, !self.isIndicatorShown else { return }
                self.indicatorPanel.orderOut(nil)
            }
        }
    }

    /// Sizes the arc's panel to the arc, concentric with the window's top-left corner.
    private func placeIndicator() {
        let radius = cornerRadius ?? Metrics.fallbackCornerRadius
        let arcRadius = radius + Metrics.arcGap
        let center = CGPoint(x: frame.minX + radius, y: frame.maxY - radius)
        let middle: CGFloat = .pi * 3 / 4
        let angles = stride(from: middle - Metrics.arcHalfSweep, through: middle + Metrics.arcHalfSweep,
                            by: Metrics.arcHalfSweep / 8)
        let points = angles.map { CGPoint(x: center.x + arcRadius * cos($0), y: center.y + arcRadius * sin($0)) }
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        let pad = Metrics.indicatorPadding
        let panelFrame = CGRect(x: (xs.min()! - pad).rounded(.down), y: (ys.min()! - pad).rounded(.down),
                                width: 0, height: 0)
            .union(CGRect(x: (xs.max()! + pad).rounded(.up), y: (ys.max()! + pad).rounded(.up), width: 0, height: 0))
        indicatorPanel.setFrame(panelFrame, display: false)
        indicatorView.configure(
            center: CGPoint(x: center.x - panelFrame.minX, y: center.y - panelFrame.minY),
            radius: arcRadius,
            startAngle: middle - Metrics.arcHalfSweep,
            endAngle: middle + Metrics.arcHalfSweep,
            lineWidth: Metrics.arcWidth
        )
    }

    // MARK: Focus

    /// Raises the real window and switches to its app, so it takes over from the copy.
    private func focusRealWindow() {
        if let window = Self.accessibilityWindow(of: processIdentifier, matching: frame) {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        NSRunningApplication(processIdentifier: processIdentifier)?.activate()
    }

    private static func accessibilityWindow(of pid: pid_t, matching frame: CGRect) -> AXUIElement? {
        guard let primary = NSScreen.screens.first else { return nil }
        let application = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        // Accessibility uses top-left screen coordinates, like CGWindowList.
        let target = CGPoint(x: frame.minX, y: primary.frame.maxY - frame.maxY)
        return windows.first { window in
            var positionValue: CFTypeRef?
            var sizeValue: CFTypeRef?
            var position = CGPoint.zero
            var size = CGSize.zero
            guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
                  AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success,
                  let positionValue, let sizeValue,
                  AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
                  AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return false }
            return abs(position.x - target.x) < 2 && abs(position.y - target.y) < 2
                && abs(size.width - frame.width) < 2 && abs(size.height - frame.height) < 2
        }
    }

    private struct WindowInfo {
        var frame: CGRect
        var isOnScreen: Bool
    }

    private static func windowInfo(_ windowID: CGWindowID) -> WindowInfo? {
        let ids = UnsafeMutablePointer<UnsafeRawPointer?>.allocate(capacity: 1)
        defer { ids.deallocate() }
        ids[0] = UnsafeRawPointer(bitPattern: UInt(windowID))
        guard let array = CFArrayCreate(kCFAllocatorDefault, ids, 1, nil),
              let info = (CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]])?.first,
              let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
              let primary = NSScreen.screens.first else { return nil }
        let frame = CGRect(x: bounds.minX, y: primary.frame.maxY - bounds.maxY,
                           width: bounds.width, height: bounds.height)
        return WindowInfo(frame: frame, isOnScreen: info[kCGWindowIsOnscreen as String] as? Bool ?? false)
    }
}

// MARK: - Capture output

nonisolated struct PinnedWindowFrame: @unchecked Sendable {
    let surface: IOSurface
    /// Measured on the first frame from the transparent rounded corner, in pixels.
    let cornerRadiusPixels: CGFloat?
}

nonisolated final class PinnedWindowStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onFrame: (@Sendable (PinnedWindowFrame) -> Void)?
    var onStop: (@Sendable (Error) -> Void)?
    private var hasMeasuredCorner = false

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return }
        var corner: CGFloat?
        if !hasMeasuredCorner {
            hasMeasuredCorner = true
            corner = Self.cornerRadius(of: pixelBuffer)
        }
        onFrame?(PinnedWindowFrame(surface: surface, cornerRadiusPixels: corner))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop?(error)
    }

    /// Walks the diagonal in from the top-left pixel until it meets the window. A rounded corner of
    /// radius r meets the diagonal at r(1 - 1/√2).
    private static func cornerRadius(of pixelBuffer: CVPixelBuffer) -> CGFloat? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let limit = min(CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer), 160)
        for step in 0..<limit where base[step * bytesPerRow + step * 4 + 3] >= 128 {
            return CGFloat(step) / (1 - 1 / 2.0.squareRoot())
        }
        return nil
    }
}

// MARK: - Panels and views

/// A borderless panel that never takes focus, floating above ordinary windows.
final class PinnedWindowPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Shows the latest captured frame of the pinned window.
final class PinnedWindowMirrorView: NSView {
    var onMouseDown: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsGravity = .resize
        layer?.isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func display(_ surface: IOSurface) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = surface
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?()
    }
}

/// The short arc outside the pinned window's top-left corner. It springs out from the top left
/// when the window is pinned, and clicking it unpins.
final class PinnedWindowIndicatorView: NSView {
    var onClick: (() -> Void)?

    private let arc = CAShapeLayer()
    private var lineWidth: CGFloat = 5
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    private enum Motion {
        static let appearScale: CGFloat = 0.35
        static let disappearScale: CGFloat = 0.5
        static let fadeIn: CFTimeInterval = 0.16
        static let fadeOut: CFTimeInterval = 0.16
        static let hoverGrowth: CGFloat = 1.5
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        arc.fillColor = nil
        arc.strokeColor = NSColor.white.cgColor
        arc.lineCap = .round
        arc.shadowColor = NSColor.black.cgColor
        arc.shadowOpacity = 0.35
        arc.shadowRadius = 3
        arc.shadowOffset = CGSize(width: 0, height: -1)
        arc.opacity = 0
        layer?.addSublayer(arc)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// `center` is in this view's coordinates.
    func configure(center: CGPoint, radius: CGFloat, startAngle: CGFloat, endAngle: CGFloat, lineWidth: CGFloat) {
        self.lineWidth = lineWidth
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Anchored at the top left, so scaling grows the arc out of that corner.
        arc.anchorPoint = CGPoint(x: 0, y: 1)
        arc.bounds = bounds
        arc.position = CGPoint(x: bounds.minX, y: bounds.maxY)
        let path = CGMutablePath()
        path.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        arc.path = path
        arc.lineWidth = isHovered ? lineWidth + Motion.hoverGrowth : lineWidth
        if let layer, let scale = window?.backingScaleFactor { layer.contentsScale = scale; arc.contentsScale = scale }
        CATransaction.commit()
    }

    func appear() {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        arc.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.opacity = 1
        arc.transform = CATransform3DIdentity
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Motion.fadeIn
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        arc.add(fade, forKey: "fade")
        guard !reduceMotion else { return }

        let spring = CASpringAnimation(keyPath: "transform.scale")
        spring.fromValue = Motion.appearScale
        spring.toValue = 1
        spring.mass = 1
        spring.stiffness = 320
        spring.damping = 14
        spring.duration = spring.settlingDuration
        arc.add(spring, forKey: "scale")
    }

    func disappear(completion: @escaping () -> Void) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let fromOpacity = arc.presentation()?.opacity ?? arc.opacity
        let fromScale = (arc.presentation()?.value(forKeyPath: "transform.scale") as? CGFloat) ?? 1
        arc.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)
        CATransaction.setDisableActions(true)
        arc.opacity = 0
        if !reduceMotion {
            arc.transform = CATransform3DMakeScale(Motion.disappearScale, Motion.disappearScale, 1)
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fromOpacity
        fade.toValue = 0
        fade.duration = Motion.fadeOut
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        arc.add(fade, forKey: "fade")
        if !reduceMotion {
            let shrink = CABasicAnimation(keyPath: "transform.scale")
            shrink.fromValue = fromScale
            shrink.toValue = Motion.disappearScale
            shrink.duration = Motion.fadeOut
            shrink.timingFunction = CAMediaTimingFunction(name: .easeIn)
            arc.add(shrink, forKey: "scale")
        }
        CATransaction.commit()
    }

    // MARK: Hover and click

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    private func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        let width = hovered ? lineWidth + Motion.hoverGrowth : lineWidth
        let animation = CABasicAnimation(keyPath: "lineWidth")
        animation.fromValue = arc.presentation()?.lineWidth ?? arc.lineWidth
        animation.toValue = width
        animation.duration = 0.12
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        arc.add(animation, forKey: "lineWidth")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.lineWidth = width
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onClick?()
    }
}
