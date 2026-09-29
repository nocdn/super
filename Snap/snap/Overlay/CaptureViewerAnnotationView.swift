//
//  CaptureViewerAnnotationView.swift
//  snap
//
//  Transparent drawing layer over the viewer's media. It only takes the
//  mouse while a drawing tool is chosen; otherwise every event falls through
//  to the media below. Annotations follow the media's zoom and pan, and
//  each stroke is undoable with ⌘Z.
//

import AppKit
import QuartzCore

@MainActor
final class CaptureViewerAnnotationView: NSView {
    /// Shorter drags than this (in view points) are treated as stray clicks.
    private static let minimumStrokeLength: CGFloat = 3

    var activeTool: CaptureViewerTool? {
        didSet {
            guard activeTool != oldValue else { return }
            cancelDraft()
            window?.invalidateCursorRects(for: self)
        }
    }

    /// Receives scroll and pinch gestures while this view holds the mouse,
    /// so zooming and panning keep working mid-drawing.
    weak var gestureTarget: NSView?
    /// Where the media is drawn, in this view's coordinates.
    var contentFrameProvider: (() -> CGRect)?

    private let naturalMediaSize: CGSize
    private(set) var annotations: [CaptureViewerAnnotation] = []
    private var annotationLayers: [CAShapeLayer] = []
    private var draft: CaptureViewerAnnotation?
    private let draftLayer = CAShapeLayer()

    init(naturalMediaSize: CGSize) {
        self.naturalMediaSize = naturalMediaSize
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        configure(draftLayer)
        layer?.addSublayer(draftLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var drawsAnnotations: Bool { activeTool == .arrow }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        drawsAnnotations && frame.contains(point) ? self : nil
    }

    override func resetCursorRects() {
        if drawsAnnotations {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    override func layout() {
        super.layout()
        contentFrameDidChange()
    }

    func contentFrameDidChange() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (annotation, shapeLayer) in zip(annotations, annotationLayers) {
            render(annotation, into: shapeLayer)
        }
        if let draft {
            render(draft, into: draftLayer)
        }
        CATransaction.commit()
    }

    // MARK: Gestures pass through

    override func scrollWheel(with event: NSEvent) { gestureTarget?.scrollWheel(with: event) }
    override func magnify(with event: NSEvent) { gestureTarget?.magnify(with: event) }
    override func smartMagnify(with event: NSEvent) { gestureTarget?.smartMagnify(with: event) }

    // MARK: Drawing

    override func mouseDown(with event: NSEvent) {
        guard drawsAnnotations else { return }
        let settings = CaptureViewerArrowSettingsStore.shared.settings
        let start = unitPoint(for: convert(event.locationInWindow, from: nil))
        draft = CaptureViewerAnnotation(
            style: settings.style,
            color: settings.color,
            thickness: settings.thickness,
            start: start,
            end: start
        )
        updateDraftLayer()
    }

    override func mouseDragged(with event: NSEvent) {
        guard var draft else { return }
        var end = unitPoint(for: convert(event.locationInWindow, from: nil))
        if event.modifierFlags.contains(.shift) {
            // Snap in media points, so 45° is 45° whatever the aspect ratio.
            let snapped = CaptureViewerAnnotationGeometry.snapped(
                mediaPoint(for: end),
                from: mediaPoint(for: draft.start)
            )
            end = clampedUnit(CGPoint(
                x: snapped.x / naturalMediaSize.width,
                y: snapped.y / naturalMediaSize.height
            ))
        }
        draft.end = end
        self.draft = draft
        updateDraftLayer()
    }

    override func mouseUp(with event: NSEvent) {
        guard let draft else { return }
        cancelDraft()
        let start = viewPoint(for: draft.start)
        let end = viewPoint(for: draft.end)
        guard hypot(end.x - start.x, end.y - start.y) >= Self.minimumStrokeLength else { return }
        add(draft)
    }

    private func add(_ annotation: CaptureViewerAnnotation) {
        let shapeLayer = CAShapeLayer()
        configure(shapeLayer)
        render(annotation, into: shapeLayer)
        layer?.insertSublayer(shapeLayer, below: draftLayer)
        annotations.append(annotation)
        annotationLayers.append(shapeLayer)
        undoManager?.registerUndo(withTarget: self) { $0.removeLast() }
        undoManager?.setActionName(annotation.style.title)
    }

    private func removeLast() {
        guard let annotation = annotations.popLast() else { return }
        annotationLayers.popLast()?.removeFromSuperlayer()
        undoManager?.registerUndo(withTarget: self) { $0.add(annotation) }
        undoManager?.setActionName(annotation.style.title)
    }

    private func cancelDraft() {
        draft = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        draftLayer.path = nil
        CATransaction.commit()
    }

    private func updateDraftLayer() {
        guard let draft else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        render(draft, into: draftLayer)
        CATransaction.commit()
    }

    // MARK: Rendering

    private func configure(_ shapeLayer: CAShapeLayer) {
        shapeLayer.lineCap = .round
        shapeLayer.lineJoin = .round
        shapeLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    private func render(_ annotation: CaptureViewerAnnotation, into shapeLayer: CAShapeLayer) {
        let color = annotation.color.nsColor.cgColor
        let lineWidth = annotation.thickness * contentFrame.width / max(1, naturalMediaSize.width)
        shapeLayer.frame = bounds
        shapeLayer.path = CaptureViewerAnnotationGeometry.path(
            for: annotation.style,
            from: viewPoint(for: annotation.start),
            to: viewPoint(for: annotation.end),
            lineWidth: lineWidth
        )
        shapeLayer.lineWidth = lineWidth
        shapeLayer.strokeColor = color
        shapeLayer.fillColor = annotation.style == .arrow ? color : nil
    }

    // MARK: Coordinates

    private var contentFrame: CGRect { contentFrameProvider?() ?? bounds }

    private func unitPoint(for point: CGPoint) -> CGPoint {
        let frame = contentFrame
        guard frame.width > 0, frame.height > 0 else { return .zero }
        return clampedUnit(CGPoint(
            x: (point.x - frame.minX) / frame.width,
            y: (point.y - frame.minY) / frame.height
        ))
    }

    private func viewPoint(for unit: CGPoint) -> CGPoint {
        let frame = contentFrame
        return CGPoint(x: frame.minX + unit.x * frame.width, y: frame.minY + unit.y * frame.height)
    }

    private func mediaPoint(for unit: CGPoint) -> CGPoint {
        CGPoint(x: unit.x * naturalMediaSize.width, y: unit.y * naturalMediaSize.height)
    }

    private func clampedUnit(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
    }
}
