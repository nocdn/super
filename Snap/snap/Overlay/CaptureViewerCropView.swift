//
//  CaptureViewerCropView.swift
//  snap
//
//  The Crop tool's frame over the whole image: everything outside the crop
//  is dimmed, and bracket handles at the corners and bars on the edges
//  resize it (a set aspect ratio holds; ⇧ takes as much off the opposite
//  side, symmetric about the middle; ⌥ on a corner keeps the current
//  shape). Dragging inside moves it (⇧ keeps to the way it first went,
//  across or up and down; near the middle of the image it snaps there, a
//  guide line showing), dragging outside draws a new one (⌘:
//  anywhere, even over the crop; ⇧ draws it out from its middle), and a
//  rule-of-thirds grid shows while it changes. Double-clicking inside
//  applies it.
//

import AppKit
import QuartzCore

@MainActor
final class CaptureViewerCropView: NSView {
    private static let handleLength: CGFloat = 18
    private static let handleThickness: CGFloat = 3
    /// How close to a corner or an edge the pointer must be to grab it.
    private static let grabDistance: CGFloat = 12
    /// Smallest crop, in view points at the current zoom.
    private static let minimumViewSize: CGFloat = 24
    private static let dragThreshold: CGFloat = 3
    /// How near (view points) the crop's middle snaps to the image's.
    private static let centerSnapReach: CGFloat = 6
    /// How far a ⇧-drag goes before it picks the way it keeps to.
    private static let axisLockDistance: CGFloat = 4

    /// The way a ⇧-drag of the whole crop keeps to, once it's clear:
    /// true across, false up and down.
    private var lockedAxis: Bool?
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
    /// Width over height in media points, or `nil` for any shape.
    var aspectRatio: CGFloat?
    var cornerRadius: CGFloat = 0 {
        didSet { clipLayer.cornerRadius = cornerRadius }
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
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.5).cgColor
        clipLayer.addSublayer(dimLayer)
        gridLayer.fillColor = nil
        gridLayer.strokeColor = NSColor.white.withAlphaComponent(0.55).cgColor
        gridLayer.opacity = 0
        clipLayer.addSublayer(gridLayer)
        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        borderLayer.lineWidth = 1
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
        handlesLayer.fillColor = NSColor.white.cgColor
        handlesLayer.shadowColor = NSColor.black.cgColor
        handlesLayer.shadowOpacity = 0.35
        handlesLayer.shadowRadius = 2
        handlesLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.addSublayer(handlesLayer)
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
        guard window != nil else { return }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.flagsDidChange(event)
            return event
        }
    }

    /// Cropping starts afresh: nothing held, nothing being drawn.
    func resetFreeDrawing() {
        isCommandHeld = false
        isFreeDrawing = false
        reportsFreeDrawing = false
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
    func setCropRect(_ rect: CGRect, animated: Bool) {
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
        cursor(at: convert(event.locationInWindow, from: nil), modifiers: event.modifierFlags).set()
    }

    private func cursor(at point: CGPoint, modifiers: NSEvent.ModifierFlags) -> NSCursor {
        modifiers.contains(.command) ? .crosshair : cursor(for: handle(at: point))
    }

    override func mouseExited(with event: NSEvent) {
        guard drag == nil else { return }
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // ⌘ draws a new crop wherever the press lands.
        let grabbed = event.modifierFlags.contains(.command) ? nil : handle(at: point)
        if event.clickCount == 2, grabbed == CaptureViewerCropHandle(x: 0, y: 0) {
            onCommit?()
            return
        }
        lockedAxis = nil
        if let grabbed {
            drag = .handle(grabbed, original: cropRect, startPoint: point)
            if grabbed == CaptureViewerCropHandle(x: 0, y: 0) {
                NSCursor.closedHand.set()
            }
        } else {
            drag = .draw(anchor: unitPoint(for: point), startPoint: point, original: cropRect)
            NSCursor.crosshair.set()
            if event.modifierFlags.contains(.command) {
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
                var delta = CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)
                // ⇧: only the way it first went.
                if event.modifierFlags.contains(.shift) {
                    (delta, lockedAxis) = CaptureViewerCropGeometry.axisLocked(delta, axis: lockedAxis, distance: Self.axisLockDistance)
                } else {
                    lockedAxis = nil
                }
                let moved = CaptureViewerCropGeometry.moved(original, by: CGPoint(x: delta.x / frame.width, y: delta.y / frame.height))
                // Its middle lands on the image's middle when close (⌃: free).
                // Along a locked way only, so ⇧ never shifts it sideways.
                let snaps = !event.modifierFlags.contains(.control)
                let snapped = CaptureViewerCropGeometry.snappedToMiddle(
                    moved,
                    reach: CGSize(width: Self.centerSnapReach / frame.width, height: Self.centerSnapReach / frame.height),
                    axes: (snaps && lockedAxis != false, snaps && lockedAxis != true)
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
                cropRect = resize(original, handle, unitPoint(for: point), ratio, minimum, mediaSize)
            }
        case .draw(let anchor, let startPoint, _):
            guard hypot(point.x - startPoint.x, point.y - startPoint.y) >= Self.dragThreshold else { return }
            NSCursor.crosshair.set()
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
                    minimumSize: minimum,
                    bounds: bounds
                )
                : CaptureViewerCropGeometry.corner(from: from, to: to, ratio: aspectRatio, minimumSize: minimum, bounds: bounds)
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
        }
        mouseMoved(with: event)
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

    /// L-shaped brackets inside each corner and short bars on each edge,
    /// shrinking with a small crop so they never cross.
    private func handlesPath(around rect: CGRect) -> CGPath {
        let thickness = Self.handleThickness
        let length = min(Self.handleLength, rect.width / 3, rect.height / 3)
        let path = CGMutablePath()
        for (x, y) in [(rect.minX, rect.minY), (rect.maxX, rect.minY), (rect.minX, rect.maxY), (rect.maxX, rect.maxY)] {
            let dx: CGFloat = x == rect.minX ? 1 : -1
            let dy: CGFloat = y == rect.minY ? 1 : -1
            path.addRect(CGRect(x: x, y: y, width: dx * length, height: dy * thickness).standardized)
            path.addRect(CGRect(x: x, y: y, width: dx * thickness, height: dy * length).standardized)
        }
        let bar = min(Self.handleLength, rect.width / 3)
        let barHeight = min(Self.handleLength, rect.height / 3)
        path.addRect(CGRect(x: rect.midX - bar / 2, y: rect.minY, width: bar, height: thickness))
        path.addRect(CGRect(x: rect.midX - bar / 2, y: rect.maxY - thickness, width: bar, height: thickness))
        path.addRect(CGRect(x: rect.minX, y: rect.midY - barHeight / 2, width: thickness, height: barHeight))
        path.addRect(CGRect(x: rect.maxX - thickness, y: rect.midY - barHeight / 2, width: thickness, height: barHeight))
        return path
    }

    /// Dashed lines through the image's middle, for the crop snapped there.
    private func showGuides(_ guides: (vertical: Bool, horizontal: Bool)) {
        let frame = imageFrame
        let path = CGMutablePath()
        if guides.vertical {
            path.move(to: CGPoint(x: frame.midX.rounded() + 0.5, y: frame.minY))
            path.addLine(to: CGPoint(x: frame.midX.rounded() + 0.5, y: frame.maxY))
        }
        if guides.horizontal {
            path.move(to: CGPoint(x: frame.minX, y: frame.midY.rounded() + 0.5))
            path.addLine(to: CGPoint(x: frame.maxX, y: frame.midY.rounded() + 0.5))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        guideLayer.frame = bounds
        guideLayer.path = path.isEmpty ? nil : path
        CATransaction.commit()
    }

    private func setGridVisible(_ visible: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(visible ? 0.12 : 0.3)
        gridLayer.opacity = visible ? 1 : 0
        CATransaction.commit()
    }
}
