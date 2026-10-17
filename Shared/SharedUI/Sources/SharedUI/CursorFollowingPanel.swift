import AppKit
import CoreImage
import QuartzCore
import SwiftUI

public enum CursorFollowingPanelAnimationCurve: Equatable, Sendable {
    case easeIn
    case easeOut
    case easeInOut

    @MainActor
    fileprivate var timingFunction: CAMediaTimingFunction {
        switch self {
        case .easeIn:
            return CAMediaTimingFunction(name: .easeIn)
        case .easeOut:
            return CAMediaTimingFunction(name: .easeOut)
        case .easeInOut:
            return CAMediaTimingFunction(name: .easeInEaseOut)
        }
    }
}

public enum CursorFollowingPanelPlacement: Equatable, Sendable {
    /// Tracks the mouse cursor every frame.
    case followCursor
    /// Stays centered horizontally on the presenting screen, with the
    /// content's bottom edge `bottomOffset` points above the screen bottom.
    case screenBottomCenter(bottomOffset: CGFloat)
}

public struct CursorFollowingPanelConfiguration: Sendable {
    public var placement: CursorFollowingPanelPlacement
    public var cursorOffset: CGVector
    public var screenInset: CGFloat
    public var contentMargin: CGFloat
    public var followResponse: CFTimeInterval
    public var fadeInDuration: CFTimeInterval
    public var fadeOutDuration: CFTimeInterval
    public var fadeInCurve: CursorFollowingPanelAnimationCurve
    public var fadeOutCurve: CursorFollowingPanelAnimationCurve
    public var blurRadius: CGFloat
    public var followsDuringFadeOut: Bool

    public init(
        placement: CursorFollowingPanelPlacement = .followCursor,
        cursorOffset: CGVector = CGVector(dx: 14, dy: -12),
        screenInset: CGFloat = 12,
        contentMargin: CGFloat = 8,
        followResponse: CFTimeInterval = 0.075,
        fadeInDuration: CFTimeInterval = 0.12,
        fadeOutDuration: CFTimeInterval = 0.16,
        fadeInCurve: CursorFollowingPanelAnimationCurve = .easeOut,
        fadeOutCurve: CursorFollowingPanelAnimationCurve = .easeIn,
        blurRadius: CGFloat = 0.15,
        followsDuringFadeOut: Bool = true
    ) {
        self.placement = placement
        self.cursorOffset = cursorOffset
        self.screenInset = screenInset
        self.contentMargin = contentMargin
        self.followResponse = followResponse
        self.fadeInDuration = fadeInDuration
        self.fadeOutDuration = fadeOutDuration
        self.fadeInCurve = fadeInCurve
        self.fadeOutCurve = fadeOutCurve
        self.blurRadius = blurRadius
        self.followsDuringFadeOut = followsDuringFadeOut
    }

    public static let standard = CursorFollowingPanelConfiguration()
}

public enum CursorAttachmentLayout {
    public static let cursorGap: CGFloat = 10
    public static let screenInset: CGFloat = 12

    public static func frame(
        size: CGSize,
        cursor: CGPoint,
        screenFrame: CGRect,
        cursorOffset: CGVector = CGVector(dx: cursorGap, dy: -cursorGap),
        screenInset: CGFloat = screenInset,
        leadingEdgeOffset: CGFloat? = nil
    ) -> CGRect {
        var frame = CGRect(
            x: cursor.x + (leadingEdgeOffset ?? cursorOffset.dx),
            y: cursor.y + cursorOffset.dy - size.height,
            width: size.width,
            height: size.height
        )
        let insetFrame = screenFrame.insetBy(dx: screenInset, dy: screenInset)
        if frame.maxX > insetFrame.maxX { frame.origin.x = insetFrame.maxX - frame.width }
        if frame.minX < insetFrame.minX { frame.origin.x = insetFrame.minX }
        if frame.minY < insetFrame.minY { frame.origin.y = insetFrame.minY }
        if frame.maxY > insetFrame.maxY { frame.origin.y = insetFrame.maxY - frame.height }
        return frame
    }

    public static func bottomCenterFrame(
        size: CGSize,
        screenFrame: CGRect,
        bottomOffset: CGFloat
    ) -> CGRect {
        CGRect(
            x: (screenFrame.midX - size.width / 2).rounded(.down),
            y: (screenFrame.minY + bottomOffset).rounded(),
            width: size.width,
            height: size.height
        )
    }
}

@MainActor
public final class CursorFollower: NSObject {
    public struct Sample: Sendable {
        public let cursor: CGPoint
        public let screenFrame: CGRect
        public let timestamp: CFTimeInterval

        public init(cursor: CGPoint, screenFrame: CGRect, timestamp: CFTimeInterval) {
            self.cursor = cursor
            self.screenFrame = screenFrame
            self.timestamp = timestamp
        }
    }

    private weak var displayView: NSView?
    private var smoothedCursor: CGPoint
    private var currentScreenFrame: CGRect
    private let response: CFTimeInterval
    private let onUpdate: (Sample) -> Void
    private var displayLink: CADisplayLink?
    private var trackingDisplayID: CGDirectDisplayID?
    private var lastTimestamp: CFTimeInterval?
    private var isRunning = false

    public init(
        displayView: NSView,
        cursor: CGPoint,
        screenFrame: CGRect,
        response: CFTimeInterval,
        onUpdate: @escaping (Sample) -> Void
    ) {
        self.displayView = displayView
        smoothedCursor = cursor
        currentScreenFrame = screenFrame
        self.response = max(0.001, response)
        self.onUpdate = onUpdate
        super.init()
    }

    public func start() {
        stop()
        isRunning = true
        rebuildDisplayLink()
    }

    public func stop() {
        isRunning = false
        displayLink?.invalidate()
        displayLink = nil
        trackingDisplayID = nil
        lastTimestamp = nil
    }

    private func rebuildDisplayLink() {
        displayLink?.invalidate()
        lastTimestamp = nil
        guard isRunning, let displayView else {
            displayLink = nil
            trackingDisplayID = nil
            return
        }

        let link = displayView.displayLink(
            target: self,
            selector: #selector(displayLinkDidFire(_:))
        )
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 60,
            maximum: 120,
            preferred: 120
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
        trackingDisplayID = Self.displayID(for: displayView.window?.screen)
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        guard let displayView else {
            stop()
            return
        }

        let target = NSEvent.mouseLocation
        let elapsed: CFTimeInterval = lastTimestamp.map {
            min(1.0 / 30.0, max(1.0 / 240.0, link.timestamp - $0))
        } ?? (1.0 / 120.0)
        lastTimestamp = link.timestamp
        let followAmount = CGFloat(1.0 - exp(-elapsed / response))
        smoothedCursor = CGPoint(
            x: smoothedCursor.x + (target.x - smoothedCursor.x) * followAmount,
            y: smoothedCursor.y + (target.y - smoothedCursor.y) * followAmount
        )

        if let screen = Self.screen(containing: smoothedCursor)
            ?? Self.screen(containing: target)
            ?? NSScreen.main {
            currentScreenFrame = screen.frame
        }

        onUpdate(
            Sample(
                cursor: smoothedCursor,
                screenFrame: currentScreenFrame,
                timestamp: link.timestamp
            )
        )

        guard isRunning, displayLink === link else { return }
        let currentDisplayID = Self.displayID(for: displayView.window?.screen)
        if currentDisplayID != trackingDisplayID {
            rebuildDisplayLink()
        }
    }

    private static func screen(containing point: CGPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) })
    }

    private static func displayID(for screen: NSScreen?) -> CGDirectDisplayID? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }
}

@MainActor
open class CursorFollowingPanel: NSPanel {
    private static let blurFilterName = "sharedCursorFollowingBlur"

    public let hostedView: NSView
    public let configuration: CursorFollowingPanelConfiguration

    private let containerView: NSView
    private var hostedSize: CGSize
    private var lastCursor: CGPoint
    private var currentScreenFrame: CGRect
    private var cursorFollower: CursorFollower?
    private var leadingEdgeOffset: CGFloat?

    public init(
        hostedView: NSView,
        contentSize: CGSize,
        cursor: CGPoint,
        screenFrame: CGRect,
        configuration: CursorFollowingPanelConfiguration = .standard
    ) {
        self.hostedView = hostedView
        self.configuration = configuration
        hostedSize = contentSize
        lastCursor = cursor
        currentScreenFrame = screenFrame

        let contentFrame = Self.contentFrame(
            size: contentSize,
            cursor: cursor,
            screenFrame: screenFrame,
            configuration: configuration,
            leadingEdgeOffset: nil
        )
        let windowFrame = contentFrame.insetBy(
            dx: -configuration.contentMargin,
            dy: -configuration.contentMargin
        )
        containerView = NSView(frame: CGRect(origin: .zero, size: windowFrame.size))

        super.init(
            contentRect: windowFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        containerView.wantsLayer = true
        containerView.layer?.backgroundColor = NSColor.clear.cgColor
        hostedView.frame = CGRect(
            origin: CGPoint(x: configuration.contentMargin, y: configuration.contentMargin),
            size: contentSize
        )
        containerView.addSubview(hostedView)
        contentView = containerView
        configureWindowDefaults()
        installBlurFilter()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    open override var canBecomeKey: Bool { false }
    open override var canBecomeMain: Bool { false }

    public func present(completion: (@MainActor @Sendable () -> Void)? = nil) {
        hostedView.alphaValue = 0
        setBlurRadius(configuration.blurRadius)
        orderFrontRegardless()
        startFollowing()
        animateBlur(
            from: configuration.blurRadius,
            to: 0,
            duration: configuration.fadeInDuration
        )
        NSAnimationContext.runAnimationGroup { context in
            context.duration = configuration.fadeInDuration
            context.timingFunction = configuration.fadeInCurve.timingFunction
            hostedView.animator().alphaValue = 1
        } completionHandler: {
            MainActor.assumeIsolated {
                completion?()
            }
        }
    }

    public func dismiss(completion: (@MainActor @Sendable () -> Void)? = nil) {
        if !configuration.followsDuringFadeOut {
            stopFollowing()
        }
        animateBlur(
            from: 0,
            to: configuration.blurRadius,
            duration: configuration.fadeOutDuration
        )
        NSAnimationContext.runAnimationGroup { context in
            context.duration = configuration.fadeOutDuration
            context.timingFunction = configuration.fadeOutCurve.timingFunction
            hostedView.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                if self?.configuration.followsDuringFadeOut == true {
                    self?.stopFollowing()
                }
                completion?()
            }
        }
    }

    public func dismissImmediately() {
        hostedView.layer?.removeAllAnimations()
        stopFollowing()
        orderOut(nil)
    }

    public func stopFollowing() {
        cursorFollower?.stop()
        cursorFollower = nil
    }

    public func relayout(
        contentSize: CGSize,
        preservingLeadingEdge: Bool = false
    ) {
        if preservingLeadingEdge {
            if leadingEdgeOffset == nil {
                leadingEdgeOffset = frame.minX
                    + hostedView.frame.minX
                    - lastCursor.x
            }
        } else {
            leadingEdgeOffset = nil
        }
        hostedSize = contentSize
        updateFrame()
        hostedView.needsDisplay = true
        hostedView.needsLayout = true
    }

    public func restorePresentedAppearance() {
        hostedView.layer?.removeAllAnimations()
        hostedView.alphaValue = 1
        setBlurRadius(0)
        orderFrontRegardless()
    }

    private func configureWindowDefaults() {
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = false
        // Setting isFloatingPanel resets the window level to .floating.
        isFloatingPanel = true
        level = .screenSaver
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    private func installBlurFilter() {
        hostedView.wantsLayer = true
        guard configuration.blurRadius > 0,
              let blur = CIFilter(name: "CIGaussianBlur") else { return }
        blur.name = Self.blurFilterName
        blur.setValue(0, forKey: kCIInputRadiusKey)
        hostedView.layer?.filters = [blur]
    }

    private static func contentFrame(
        size: CGSize,
        cursor: CGPoint,
        screenFrame: CGRect,
        configuration: CursorFollowingPanelConfiguration,
        leadingEdgeOffset: CGFloat?
    ) -> CGRect {
        switch configuration.placement {
        case .followCursor:
            return CursorAttachmentLayout.frame(
                size: size,
                cursor: cursor,
                screenFrame: screenFrame,
                cursorOffset: configuration.cursorOffset,
                screenInset: configuration.screenInset,
                leadingEdgeOffset: leadingEdgeOffset
            )
        case .screenBottomCenter(let bottomOffset):
            return CursorAttachmentLayout.bottomCenterFrame(
                size: size,
                screenFrame: screenFrame,
                bottomOffset: bottomOffset
            )
        }
    }

    private func startFollowing() {
        stopFollowing()
        guard configuration.placement == .followCursor else { return }
        let follower = CursorFollower(
            displayView: hostedView,
            cursor: lastCursor,
            screenFrame: currentScreenFrame,
            response: configuration.followResponse
        ) { [weak self] sample in
            guard let self else { return }
            lastCursor = sample.cursor
            currentScreenFrame = sample.screenFrame
            updateFrame()
        }
        cursorFollower = follower
        follower.start()
    }

    private func updateFrame() {
        let contentFrame = Self.contentFrame(
            size: hostedSize,
            cursor: lastCursor,
            screenFrame: currentScreenFrame,
            configuration: configuration,
            leadingEdgeOffset: leadingEdgeOffset
        )
        let windowFrame = contentFrame.insetBy(
            dx: -configuration.contentMargin,
            dy: -configuration.contentMargin
        )
        if frame.size == windowFrame.size {
            if frame.origin != windowFrame.origin {
                setFrameOrigin(windowFrame.origin)
            }
        } else {
            setFrame(windowFrame, display: true)
            containerView.frame = CGRect(origin: .zero, size: windowFrame.size)
            hostedView.frame = CGRect(
                origin: CGPoint(
                    x: configuration.contentMargin,
                    y: configuration.contentMargin
                ),
                size: hostedSize
            )
        }
    }

    private func setBlurRadius(_ radius: CGFloat) {
        hostedView.layer?.setValue(
            radius,
            forKeyPath: "filters.\(Self.blurFilterName).inputRadius"
        )
    }

    private func animateBlur(from: CGFloat, to: CGFloat, duration: CFTimeInterval) {
        guard configuration.blurRadius > 0, let layer = hostedView.layer else { return }
        let keyPath = "filters.\(Self.blurFilterName).inputRadius"
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.setValue(to, forKeyPath: keyPath)
        layer.add(animation, forKey: "shared-cursor-following-blur")
    }
}

public enum CursorPillChrome {
    public static let fill = NSColor(
        srgbRed: 251 / 255,
        green: 251 / 255,
        blue: 251 / 255,
        alpha: 1
    )
    public static let outline = NSColor(
        srgbRed: 229 / 255,
        green: 229 / 255,
        blue: 229 / 255,
        alpha: 1
    )
    public static let labelColor = NSColor(
        srgbRed: 51 / 255,
        green: 51 / 255,
        blue: 51 / 255,
        alpha: 1
    )

    public static let outlineWidth: CGFloat = 1
    public static let horizontalPadding: CGFloat = 8
    public static let verticalPadding: CGFloat = 3

    /// Every pill's shape: a capsule with macOS's continuous corner
    /// smoothing, its ends easing into the straight sides as the system's
    /// own controls do, rather than meeting them in a plain half circle.
    public static func capsuleCGPath(in bounds: CGRect) -> CGPath {
        Capsule(style: .continuous).path(in: bounds).cgPath
    }

    public static func capsulePath(in bounds: CGRect) -> NSBezierPath {
        NSBezierPath(cgPath: capsuleCGPath(in: bounds))
    }

    public static func drawCapsule(
        in bounds: CGRect,
        fillColor: NSColor = fill,
        outlineColor: NSColor = outline
    ) {
        let path = capsulePath(in: bounds)
        fillColor.setFill()
        path.fill()
        outlineColor.setStroke()
        path.lineWidth = outlineWidth
        path.stroke()
    }

    @MainActor
    public static func configureShadow(
        _ view: NSView,
        opacity: Float = 0.10,
        radius: CGFloat = 2,
        offset: CGSize = .zero
    ) {
        view.wantsLayer = true
        view.layer?.masksToBounds = false
        view.layer?.shadowColor = NSColor.black.cgColor
        view.layer?.shadowOpacity = opacity
        view.layer?.shadowRadius = radius
        view.layer?.shadowOffset = offset
    }
}
