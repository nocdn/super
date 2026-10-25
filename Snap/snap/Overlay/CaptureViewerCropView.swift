//
//  CaptureViewerCropView.swift
//  snap
//
//  The Crop tool's frame over the whole image: everything outside the crop
//  is dimmed, a blue dashed line runs round it, and rounded square handles
//  at the corners and edge middles resize it (a set aspect ratio holds; ⇧
//  takes as much off the opposite
//  side, symmetric about the middle; ⌥ on a corner keeps the current
//  shape). Dragging inside moves it (⇧ keeps to the way it first went,
//  across or up and down; near the middle of the image it snaps there, a
//  guide line showing), dragging outside draws a new one (⌘:
//  anywhere, even over the crop; ⇧ draws it out from its middle), and a
//  rule-of-thirds grid shows while it changes. Double-clicking inside
//  applies it.
//
//  Measure (red, as in measure mode): the next drag draws a new crop, as ⌘
//  does, which then glides in around what's inside it, as a measure-mode
//  selection does, and Measure ends. Holding ⌥ and moving the pointer grows
//  or shrinks the crop about its middle, again as in measure mode (read
//  every frame, the same way; a measured crop never smaller than what was
//  found). The handles go while a crop is drawn, tightened or grown.
//
//  The arrow keys nudge the edge or corner handle last pressed (nothing
//  marks it) one image pixel at a time (⇧: ten): a side handle across, the
//  top and bottom up and down, a corner either way.
//

import AppKit
import QuartzCore

@MainActor
final class CaptureViewerCropView: NSView {
    private static let handleSize: CGFloat = 10
    private static let handleCornerRadius: CGFloat = 2
    private static let handleLineWidth: CGFloat = 1.5
    private static let color = NSColor(srgbRed: 45 / 255, green: 150 / 255, blue: 230 / 255, alpha: 1)
    /// How close to a corner or an edge the pointer must be to grab it.
    private static let grabDistance: CGFloat = 12
    /// Smallest crop a handle takes it to, in view points at the current
    /// zoom (never above what it already is).
    private static let minimumViewSize: CGFloat = 24
    /// Smallest crop drawn, in media points: it follows the pointer.
    private static let minimumDrawnSize: CGFloat = 1
    private static let dragThreshold: CGFloat = 3
    /// How near (view points) the crop's middle snaps to the image's.
    private static let centerSnapReach: CGFloat = 6
    /// How far a ⇧-drag goes before it picks the way it keeps to.
    private static let axisLockDistance: CGFloat = 4

    /// The way a ⇧-drag of the whole crop keeps to, once it's clear:
    /// true across, false up and down.
    private var lockedAxis: Bool?
    /// Where the crop and pointer were as ⇧ went down, so the locked drag
    /// keeps to that line rather than the one the drag started on.
    private var axisLockAnchor: (rect: CGRect, point: CGPoint)?
    /// The image's middle lines, while the crop sits snapped to them.
    private let guideLayer = CAShapeLayer()

    private enum Drag {
        case handle(CaptureViewerCropHandle, original: CGRect, startPoint: CGPoint)
        /// A new crop from where the press landed, once the drag is real.
        case draw(anchor: CGPoint, startPoint: CGPoint, original: CGRect)
    }

    /// Where the whole image is drawn, in this view's coordinates.
    var imageFrameProvider: (() -> CGRect)?
    /// Receives scroll and pinch gestures, so zooming works while cropping.
    weak var gestureTarget: NSView?
    /// The whole image's size in media points.
    var mediaSize = CGSize(width: 1, height: 1)
    /// Image pixels per media point, so a nudge moves one pixel.
    var pixelScale: CGFloat = 1
    /// The edge or corner handle last pressed, which the arrow keys nudge.
    private var nudgedHandle: CaptureViewerCropHandle?
    /// Width over height in media points, or `nil` for any shape.
    var aspectRatio: CGFloat?
    var cornerRadius: CGFloat = 0 {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clipLayer.cornerRadius = cornerRadius
            CATransaction.commit()
        }
    }
    /// After a drag changes the crop.
    var onChange: ((CGRect) -> Void)?
    /// A drag changed the crop from `before` (one undo step).
    var onEdit: ((_ before: CGRect) -> Void)?
    /// ⌘ held or a ⌘-drawn crop in progress (the moment either starts),
    /// and when both are over.
    var onFreeDrawingChange: ((Bool) -> Void)?
    private var isCommandHeld = false
    private var isFreeDrawing = false
    private var reportsFreeDrawing = false
    /// A double-click inside the crop: apply it.
    var onCommit: (() -> Void)?
    /// A crop drawn while measuring, for tightening around what's inside.
    var onMeasureDrawn: ((CGRect) -> Void)?
    /// Drags draw crops that tighten around what they hold, in red.
    var isMeasuring = false {
        didSet {
            guard isMeasuring != oldValue else { return }
            updateColors()
            refreshCursor()
        }
    }

    /// What the pointer and keys are doing right now, read every frame as
    /// measure mode reads them (stood in for by tests).
    struct LiveInput {
        var modifierFlags: () -> NSEvent.ModifierFlags
        /// Screen coordinates.
        var mouseLocation: () -> CGPoint
        /// Whether `window` is the one taking the keys.
        var isFront: (NSWindow) -> Bool
    }
    static var liveInput = LiveInput(
        modifierFlags: { NSEvent.modifierFlags },
        mouseLocation: { NSEvent.mouseLocation },
        isFront: { $0.isKeyWindow && NSApp.isActive }
    )

    /// ⌥ held: the crop grows about its middle as the pointer moves.
    private struct Expansion {
        var center: CGPoint
        var baseHalf: CGSize
        var minimumHalf: CGSize
        /// Where the pointer was (view points) as ⌥ went down.
        var origin: CGPoint
        var before: CGRect
    }
    private var expansion: Expansion?
    /// The crop as measured: ⌥ never takes it smaller, until it's changed
    /// some other way.
    private var measuredMinimum: CGRect?
    /// A drawn crop waiting to be measured, then gliding in.
    private var isAwaitingMeasure = false
    private var measureGlide: (animation: RectDisplayAnimation, completion: () -> Void)?
    /// A new crop being drawn (past the drag threshold).
    private var isDrawingCrop = false
    private var handlesShown = true
    private var displayLink: CADisplayLink?
    private var focusObservers: [NSObjectProtocol] = []

    private(set) var cropRect = CaptureViewerCropGeometry.full
    private var drag: Drag?
    private let clipLayer = CALayer()
    private let dimLayer = CAShapeLayer()
    private let gridLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let handlesLayer = CAShapeLayer()
    /// Follows ⌘ while the pointer is over the crop, for the crosshair.
    private var flagsMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipLayer.masksToBounds = true
        layer?.addSublayer(clipLayer)
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.35).cgColor
        clipLayer.addSublayer(dimLayer)
        gridLayer.fillColor = nil
        gridLayer.strokeColor = NSColor.white.withAlphaComponent(0.55).cgColor
        gridLayer.opacity = 0
        clipLayer.addSublayer(gridLayer)
        borderLayer.fillColor = nil
        borderLayer.lineWidth = 1
        borderLayer.lineDashPattern = [4, 3]
        layer?.addSublayer(borderLayer)
        guideLayer.fillColor = nil
        guideLayer.strokeColor = NSColor.white.withAlphaComponent(0.8).cgColor
        guideLayer.lineWidth = 1
        guideLayer.lineDashPattern = [4, 3]
        guideLayer.shadowColor = NSColor.black.cgColor
        guideLayer.shadowOpacity = 0.3
        guideLayer.shadowRadius = 1
        guideLayer.shadowOffset = .zero
        clipLayer.addSublayer(guideLayer)
        // Rounded white squares centred on the crop's edge, outlined in the tint.
        handlesLayer.fillColor = NSColor.white.cgColor
        handlesLayer.lineWidth = Self.handleLineWidth
        layer?.addSublayer(handlesLayer)
        updateColors()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Crop")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        updateLayers(animated: false)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        gridLayer.lineWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        focusObservers.forEach(NotificationCenter.default.removeObserver)
        focusObservers = []
        guard let window else {
            stopDisplayLink()
            return
        }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.flagsDidChange(event)
            return event
        }
        // Back in the window with ⌥ already down: it works straight away,
        // as if focus had never gone.
        let center = NotificationCenter.default
        focusObservers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.followOptionIfHeld() }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.followOptionIfHeld() }
            },
        ]
    }

    /// Cropping starts afresh: nothing held, drawn, measured or gliding.
    func resetFreeDrawing() {
        isCommandHeld = false
        isFreeDrawing = false
        reportsFreeDrawing = false
        expansion = nil
        measuredMinimum = nil
        isAwaitingMeasure = false
        measureGlide = nil
        isDrawingCrop = false
        nudgedHandle = nil
        updateHandlesShown()
    }

    /// The measured crop for the one just drawn (`nil` if nothing was
    /// found): it glides there as a measure-mode selection does, then
    /// `completion` runs and the handles come back.
    func finishMeasuring(with measured: CGRect?, completion: @escaping () -> Void) {
        isAwaitingMeasure = false
        guard let measured, measured != cropRect else {
            updateHandlesShown()
            completion()
            return
        }
        measuredMinimum = measured
        measureGlide = (
            RectDisplayAnimation(source: cropRect, destination: measured, startedAt: CACurrentMediaTime(), duration: MotionSpec.selectionSnap),
            completion
        )
        startDisplayLink()
    }

    // MARK: Every frame, as measure mode

    private func startDisplayLink() {
        guard displayLink == nil, isCropping else { return }
        let link = displayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
        DisplayLinkSetup.install(link)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    /// ⌥ might be down: follow the pointer while it is.
    private func followOptionIfHeld() {
        guard Self.liveInput.modifierFlags().contains(.option) else { return }
        startDisplayLink()
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        var running = false
        if let glide = measureGlide {
            let sample = glide.animation.sample(at: link.targetTimestamp)
            cropRect = sample.rect
            updateLayers(animated: false)
            if sample.finished {
                measureGlide = nil
                updateHandlesShown()
                onChange?(cropRect)
                glide.completion()
            } else {
                running = true
            }
        }
        if measureGlide == nil, followOption() {
            running = true
        }
        if !running {
            stopDisplayLink()
        }
    }

    /// While ⌥ is held (and nothing else is going on), the pointer's move
    /// from where ⌥ went down grows the crop (right and up) or shrinks it
    /// (left and down) about its middle. Letting go is one undoable step.
    /// Returns whether it's still following.
    private func followOption() -> Bool {
        guard drag == nil, !isAwaitingMeasure, isCropping, let window,
              Self.liveInput.isFront(window),
              Self.liveInput.modifierFlags().contains(.option) else {
            endExpansionGesture()
            return false
        }
        let frame = imageFrame
        guard frame.width > 0, frame.height > 0 else { return true }
        let point = convert(window.convertPoint(fromScreen: Self.liveInput.mouseLocation()), from: nil)
        if expansion == nil {
            let half = CGSize(width: cropRect.width / 2, height: cropRect.height / 2)
            let smallest = CGSize(
                width: Self.minimumViewSize / frame.width / 2,
                height: Self.minimumViewSize / frame.height / 2
            )
            let floor = measuredMinimum.map { CGSize(width: $0.width / 2, height: $0.height / 2) } ?? smallest
            expansion = Expansion(
                center: CGPoint(x: cropRect.midX, y: cropRect.midY),
                baseHalf: half,
                minimumHalf: CGSize(width: min(floor.width, half.width), height: min(floor.height, half.height)),
                origin: point,
                before: cropRect
            )
            updateHandlesShown()
        }
        guard let current = expansion else { return false }
        cropRect = CaptureViewerCropGeometry.expanded(
            center: current.center,
            baseHalf: current.baseHalf,
            by: CGSize(width: (point.x - current.origin.x) / frame.width, height: (point.y - current.origin.y) / frame.height),
            minimumHalf: current.minimumHalf,
            ratio: aspectRatio,
            mediaSize: mediaSize
        )
        updateLayers(animated: false)
        return true
    }

    private func endExpansionGesture() {
        guard let current = expansion else { return }
        expansion = nil
        updateHandlesShown()
        if current.before != cropRect {
            onEdit?(current.before)
            onChange?(cropRect)
        }
    }

    /// The handles go at once while a crop is drawn, being measured, gliding
    /// in, or growing with ⌥, and fade back in after.
    private func updateHandlesShown() {
        let shown = !isDrawingCrop && !isAwaitingMeasure && measureGlide == nil && expansion == nil
        guard shown != handlesShown else { return }
        handlesShown = shown
        CATransaction.begin()
        if shown, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.setAnimationDuration(MotionSpec.chromeFade)
        } else {
            CATransaction.setDisableActions(true)
        }
        handlesLayer.opacity = shown ? 1 : 0
        CATransaction.commit()
    }

    /// Where the crop is, in this view's coordinates.
    var cropFrame: CGRect { viewRect }

    private var isCropping: Bool { !isHidden && alphaValue > 0 && window != nil }

    private func commandHoldDidChange(_ held: Bool) {
        isCommandHeld = held && isCropping
        updateFreeDrawing()
    }

    private func updateFreeDrawing() {
        let drawing = (isCommandHeld || isFreeDrawing) && isCropping
        guard drawing != reportsFreeDrawing else { return }
        reportsFreeDrawing = drawing
        onFreeDrawingChange?(drawing)
    }

    /// Pressing or letting go of ⌘ over the crop swaps in (or out) the
    /// crosshair that draws a new one.
    private func flagsDidChange(_ event: NSEvent) {
        if event.window === window {
            commandHoldDidChange(event.modifierFlags.contains(.command))
        }
        guard drag == nil, !isHidden, alphaValue > 0, let window, event.window === window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if event.modifierFlags.contains(.option) {
            startDisplayLink()
        }
        guard bounds.contains(point) else { return }
        cursor(at: point, modifiers: event.modifierFlags).set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    /// Sets the crop, gliding to it when `animated` (Reset, aspect presets).
    /// One set from outside is no longer the crop measured.
    func setCropRect(_ rect: CGRect, animated: Bool) {
        endExpansionGesture()
        measuredMinimum = nil
        isAwaitingMeasure = false
        measureGlide = nil
        updateHandlesShown()
        cropRect = rect
        updateLayers(animated: animated)
    }

    /// The image moved (zoom, window resize): follow it.
    func imageFrameDidChange() {
        updateLayers(animated: false)
    }

    // MARK: Gestures pass through

    override func scrollWheel(with event: NSEvent) { gestureTarget?.scrollWheel(with: event) }
    override func magnify(with event: NSEvent) { gestureTarget?.magnify(with: event) }
    override func smartMagnify(with event: NSEvent) { gestureTarget?.smartMagnify(with: event) }

    // MARK: Mouse

    override func mouseMoved(with event: NSEvent) {
        guard drag == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.option) {
            startDisplayLink()
        }
        cursor(at: point, modifiers: event.modifierFlags).set()
    }

    /// While measuring, or holding ⌘, every press draws: the crosshair.
    private var drawsAnywhere: Bool { isMeasuring }

    private func cursor(at point: CGPoint, modifiers: NSEvent.ModifierFlags) -> NSCursor {
        modifiers.contains(.command) || drawsAnywhere ? .crosshair : cursor(for: handle(at: point))
    }

    private func refreshCursor() {
        guard drag == nil, isCropping, let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point) else { return }
        cursor(at: point, modifiers: NSEvent.modifierFlags).set()
    }

    override func mouseExited(with event: NSEvent) {
        guard drag == nil else { return }
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        endExpansionGesture()
        measuredMinimum = nil
        isAwaitingMeasure = false
        measureGlide = nil
        updateHandlesShown()
        // ⌘ (or measuring) draws a new crop wherever the press lands.
        let freeDraws = event.modifierFlags.contains(.command) || drawsAnywhere
        let underPointer = handle(at: point)
        if event.clickCount == 2, underPointer == CaptureViewerCropHandle(x: 0, y: 0) {
            onCommit?()
            return
        }
        let grabbed = freeDraws ? nil : underPointer
        lockedAxis = nil
        axisLockAnchor = event.modifierFlags.contains(.shift) ? (cropRect, point) : nil
        if let grabbed {
            drag = .handle(grabbed, original: cropRect, startPoint: point)
            if grabbed == CaptureViewerCropHandle(x: 0, y: 0) {
                NSCursor.closedHand.set()
            } else {
                nudgedHandle = grabbed
            }
        } else {
            drag = .draw(anchor: unitPoint(for: point), startPoint: point, original: cropRect)
            NSCursor.crosshair.set()
            if freeDraws {
                isFreeDrawing = true
                updateFreeDrawing()
            }
        }
        setGridVisible(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let point = convert(event.locationInWindow, from: nil)
        let frame = imageFrame
        guard frame.width > 0, frame.height > 0 else { return }
        let minimum = Self.minimumViewSize * mediaSize.width / frame.width
        switch drag {
        case .handle(let handle, let original, let startPoint):
            if handle == CaptureViewerCropHandle(x: 0, y: 0) {
                var base = original
                var delta = CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)
                // ⇧: only the way it first went, from where it was as ⇧ went down.
                if event.modifierFlags.contains(.shift) {
                    if axisLockAnchor == nil {
                        axisLockAnchor = (cropRect, point)
                        lockedAxis = nil
                    }
                    if let anchor = axisLockAnchor {
                        base = anchor.rect
                        delta = CGPoint(x: point.x - anchor.point.x, y: point.y - anchor.point.y)
                    }
                    (delta, lockedAxis) = CaptureViewerCropGeometry.axisLocked(delta, axis: lockedAxis, distance: Self.axisLockDistance)
                } else {
                    axisLockAnchor = nil
                    lockedAxis = nil
                }
                let moved = CaptureViewerCropGeometry.moved(base, by: CGPoint(x: delta.x / frame.width, y: delta.y / frame.height))
                // Its middle lands on the image's middle when close (⌃: free).
                // Along a locked way only, so ⇧ never shifts it sideways.
                let snaps = !event.modifierFlags.contains(.control)
                let snapped = CaptureViewerCropGeometry.snappedToMiddle(
                    moved,
                    reach: CGSize(width: Self.centerSnapReach / frame.width, height: Self.centerSnapReach / frame.height),
                    axes: (snaps && (axisLockAnchor == nil || lockedAxis == true), snaps && (axisLockAnchor == nil || lockedAxis == false))
                )
                cropRect = snapped.rect
                showGuides((snapped.x, snapped.y))
            } else {
                let keepsShape = handle.isCorner && event.modifierFlags.contains(.option)
                let ratio = aspectRatio ?? (keepsShape
                    ? original.width * mediaSize.width / max(.ulpOfOne, original.height * mediaSize.height)
                    : nil)
                // ⇧: the opposite side follows, mirrored about the middle.
                let resize = event.modifierFlags.contains(.shift)
                    ? CaptureViewerCropGeometry.resizedSymmetrically
                    : CaptureViewerCropGeometry.resized
                // A crop drawn smaller doesn't jump up on its handles.
                let handleMinimum = min(minimum, original.width * mediaSize.width, original.height * mediaSize.height)
                cropRect = resize(original, handle, unitPoint(for: point), ratio, handleMinimum, mediaSize)
            }
        case .draw(let anchor, let startPoint, _):
            guard hypot(point.x - startPoint.x, point.y - startPoint.y) >= Self.dragThreshold else { return }
            NSCursor.crosshair.set()
            if !isDrawingCrop {
                isDrawingCrop = true
                updateHandlesShown()
            }
            let target = unitPoint(for: point)
            let from = CGPoint(x: anchor.x * mediaSize.width, y: anchor.y * mediaSize.height)
            let to = CGPoint(x: target.x * mediaSize.width, y: target.y * mediaSize.height)
            let bounds = CGRect(origin: .zero, size: mediaSize)
            // ⇧: out from where the press landed, as its middle.
            let drawn = event.modifierFlags.contains(.shift)
                ? CaptureViewerCropGeometry.centered(
                    at: from,
                    reaching: to,
                    axes: (true, true),
                    size: .zero,
                    ratio: aspectRatio,
                    minimumSize: Self.minimumDrawnSize,
                    bounds: bounds
                )
                : CaptureViewerCropGeometry.corner(from: from, to: to, ratio: aspectRatio, minimumSize: Self.minimumDrawnSize, bounds: bounds)
            cropRect = CGRect(
                x: drawn.minX / mediaSize.width,
                y: drawn.minY / mediaSize.height,
                width: drawn.width / mediaSize.width,
                height: drawn.height / mediaSize.height
            )
        }
        updateLayers(animated: false)
    }

    override func mouseUp(with event: NSEvent) {
        showGuides((false, false))
        lockedAxis = nil
        axisLockAnchor = nil
        if isFreeDrawing {
            isFreeDrawing = false
            isCommandHeld = event.modifierFlags.contains(.command) && isCommandHeld
            updateFreeDrawing()
        }
        guard let drag else { return }
        self.drag = nil
        setGridVisible(false)
        let original: CGRect
        switch drag {
        case .handle(_, let rect, _), .draw(_, _, let rect): original = rect
        }
        if original != cropRect {
            onEdit?(original)
            onChange?(cropRect)
            if case .draw = drag, isMeasuring, let onMeasureDrawn {
                // Handles stay away until it has glided in.
                isAwaitingMeasure = true
                onMeasureDrawn(cropRect)
            }
        }
        isDrawingCrop = false
        updateHandlesShown()
        mouseMoved(with: event)
        // ⌥ still down from before the press: carry on following it.
        followOptionIfHeld()
    }

    // MARK: Keys

    /// An arrow key (`step` -1, 0 or 1 per axis) for the handle last
    /// pressed: its edge moves one image pixel that way, onto the pixel
    /// grid, kept inside the image, a pixel wide at least and to any set
    /// shape. A side handle takes only the arrows along its way; a corner
    /// takes all four. Returns whether the key was the handle's.
    func nudgeHandle(by step: CGVector, pixels: CGFloat = 1) -> Bool {
        guard let handle = nudgedHandle, drag == nil, isCropping,
              (step.dx != 0 && handle.x != 0) || (step.dy != 0 && handle.y != 0)
        else { return false }
        endExpansionGesture()
        measuredMinimum = nil
        isAwaitingMeasure = false
        measureGlide = nil
        updateHandlesShown()
        let pixel = 1 / max(pixelScale, .ulpOfOne)
        let before = cropRect
        let points = CGRect(
            x: before.minX * mediaSize.width,
            y: before.minY * mediaSize.height,
            width: before.width * mediaSize.width,
            height: before.height * mediaSize.height
        )
        // The opposite edges stay; the handle's own go to the next pixel.
        let anchor = CGPoint(x: handle.x > 0 ? points.minX : points.maxX, y: handle.y > 0 ? points.minY : points.maxY)
        var target = CGPoint(x: handle.x > 0 ? points.maxX : points.minX, y: handle.y > 0 ? points.maxY : points.minY)
        func stepped(_ value: CGFloat, _ direction: CGFloat) -> CGFloat {
            let current = value / pixel
            return (direction > 0 ? (current + 0.001).rounded(.down) + pixels : (current - 0.001).rounded(.up) - pixels) * pixel
        }
        if handle.x != 0, step.dx != 0 {
            target.x = stepped(target.x, step.dx)
            target.x = handle.x > 0 ? max(target.x, anchor.x + pixel) : min(target.x, anchor.x - pixel)
        }
        if handle.y != 0, step.dy != 0 {
            target.y = stepped(target.y, step.dy)
            target.y = handle.y > 0 ? max(target.y, anchor.y + pixel) : min(target.y, anchor.y - pixel)
        }
        // A corner with a set shape follows the side the arrow moved.
        if handle.isCorner, let ratio = aspectRatio {
            if step.dx != 0 {
                target.y = anchor.y + CGFloat(handle.y) * abs(target.x - anchor.x) / ratio
            } else {
                target.x = anchor.x + CGFloat(handle.x) * abs(target.y - anchor.y) * ratio
            }
        }
        cropRect = CaptureViewerCropGeometry.resized(
            before,
            handle: handle,
            to: CGPoint(
                x: min(max(target.x / max(mediaSize.width, .ulpOfOne), 0), 1),
                y: min(max(target.y / max(mediaSize.height, .ulpOfOne), 0), 1)
            ),
            ratio: aspectRatio,
            minimumSize: pixel,
            mediaSize: mediaSize
        )
        guard cropRect != before else { return true }
        updateLayers(animated: false)
        onEdit?(before)
        onChange?(cropRect)
        return true
    }

    // MARK: Hit testing

    /// The corner or edge within reach of `point`, (0, 0) inside the crop,
    /// or `nil` outside it.
    private func handle(at point: CGPoint) -> CaptureViewerCropHandle? {
        let rect = viewRect
        let reach = Self.grabDistance
        let nearLeft = abs(point.x - rect.minX) <= reach
        let nearRight = abs(point.x - rect.maxX) <= reach
        let nearBottom = abs(point.y - rect.minY) <= reach
        let nearTop = abs(point.y - rect.maxY) <= reach
        let withinX = point.x >= rect.minX - reach && point.x <= rect.maxX + reach
        let withinY = point.y >= rect.minY - reach && point.y <= rect.maxY + reach
        guard withinX, withinY else { return nil }
        let x = nearLeft && !nearRight ? -1 : nearRight && !nearLeft ? 1 : nearLeft ? (point.x < rect.midX ? -1 : 1) : 0
        let y = nearBottom && !nearTop ? -1 : nearTop && !nearBottom ? 1 : nearBottom ? (point.y < rect.midY ? -1 : 1) : 0
        if x == 0, y == 0, !rect.contains(point) { return nil }
        return CaptureViewerCropHandle(x: x, y: y)
    }

    private func cursor(for handle: CaptureViewerCropHandle?) -> NSCursor {
        guard let handle else { return .crosshair }
        let position: NSCursor.FrameResizePosition
        switch (handle.x, handle.y) {
        case (0, 0): return .openHand
        case (-1, 0): position = .left
        case (1, 0): position = .right
        case (0, -1): position = .bottom
        case (0, 1): position = .top
        case (-1, -1): position = .bottomLeft
        case (1, -1): position = .bottomRight
        case (-1, 1): position = .topLeft
        default: position = .topRight
        }
        return .frameResize(position: position, directions: .all)
    }

    // MARK: Drawing

    private var imageFrame: CGRect { imageFrameProvider?() ?? bounds }

    private var viewRect: CGRect {
        let frame = imageFrame
        return CGRect(
            x: frame.minX + cropRect.minX * frame.width,
            y: frame.minY + cropRect.minY * frame.height,
            width: cropRect.width * frame.width,
            height: cropRect.height * frame.height
        )
    }

    private func unitPoint(for point: CGPoint) -> CGPoint {
        let frame = imageFrame
        guard frame.width > 0, frame.height > 0 else { return .zero }
        return CGPoint(
            x: min(max((point.x - frame.minX) / frame.width, 0), 1),
            y: min(max((point.y - frame.minY) / frame.height, 0), 1)
        )
    }

    private func updateLayers(animated: Bool) {
        CATransaction.begin()
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.setAnimationDuration(0.28)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1))
        } else {
            CATransaction.setDisableActions(true)
        }
        for sublayer in [clipLayer, dimLayer, gridLayer, borderLayer, handlesLayer, guideLayer] {
            sublayer.frame = bounds
        }
        let rect = viewRect
        let dim = CGMutablePath()
        dim.addRect(imageFrame.union(bounds))
        dim.addRect(rect)
        dimLayer.path = dim
        borderLayer.path = CGPath(rect: rect.insetBy(dx: 0.5, dy: 0.5), transform: nil)
        let grid = CGMutablePath()
        for third in [CGFloat(1) / 3, CGFloat(2) / 3] {
            grid.move(to: CGPoint(x: rect.minX + rect.width * third, y: rect.minY))
            grid.addLine(to: CGPoint(x: rect.minX + rect.width * third, y: rect.maxY))
            grid.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * third))
            grid.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * third))
        }
        gridLayer.path = grid
        handlesLayer.path = handlesPath(around: rect)
        CATransaction.commit()
    }

    /// A rounded square on each corner and the middle of each edge, centred
    /// on the dashed line. The edge middles go when the crop is too small
    /// for them to sit clear of the corners.
    private func handlesPath(around rect: CGRect) -> CGPath {
        let line = rect.insetBy(dx: 0.5, dy: 0.5)
        var centers = [
            CGPoint(x: line.minX, y: line.minY), CGPoint(x: line.maxX, y: line.minY),
            CGPoint(x: line.minX, y: line.maxY), CGPoint(x: line.maxX, y: line.maxY),
        ]
        let room = Self.handleSize * 3
        if line.width >= room {
            centers += [CGPoint(x: line.midX, y: line.minY), CGPoint(x: line.midX, y: line.maxY)]
        }
        if line.height >= room {
            centers += [CGPoint(x: line.minX, y: line.midY), CGPoint(x: line.maxX, y: line.midY)]
        }
        let half = Self.handleSize / 2
        let path = CGMutablePath()
        for center in centers {
            path.addRoundedRect(
                in: CGRect(x: center.x - half, y: center.y - half, width: Self.handleSize, height: Self.handleSize),
                cornerWidth: Self.handleCornerRadius,
                cornerHeight: Self.handleCornerRadius
            )
        }
        return path
    }

    /// Dashed lines along the image's middle, for the crop snapped there,
    /// stopping at the crop so they never cross it.
    private func showGuides(_ guides: (vertical: Bool, horizontal: Bool)) {
        let frame = imageFrame
        let crop = viewRect
        let path = CGMutablePath()
        if guides.vertical {
            let x = frame.midX.rounded() + 0.5
            path.addLines(between: [CGPoint(x: x, y: frame.minY), CGPoint(x: x, y: crop.minY)])
            path.addLines(between: [CGPoint(x: x, y: crop.maxY), CGPoint(x: x, y: frame.maxY)])
        }
        if guides.horizontal {
            let y = frame.midY.rounded() + 0.5
            path.addLines(between: [CGPoint(x: frame.minX, y: y), CGPoint(x: crop.minX, y: y)])
            path.addLines(between: [CGPoint(x: crop.maxX, y: y), CGPoint(x: frame.maxX, y: y)])
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        guideLayer.frame = bounds
        guideLayer.path = path.isEmpty ? nil : path
        CATransaction.commit()
    }

    /// Blue, or measure mode's red while measuring.
    private func updateColors() {
        let color = isMeasuring ? SnapColors.accent : Self.color
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.15)
        borderLayer.strokeColor = color.cgColor
        handlesLayer.strokeColor = color.cgColor
        CATransaction.commit()
    }

    private func setGridVisible(_ visible: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(visible ? 0.12 : 0.3)
        gridLayer.opacity = visible ? 1 : 0
        CATransaction.commit()
    }
}
