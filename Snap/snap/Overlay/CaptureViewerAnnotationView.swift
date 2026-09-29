//
//  CaptureViewerAnnotationView.swift
//  snap
//
//  Transparent markup layer over the viewer's media.
//
//  With the Arrow tool it draws new arrows and lines; a plain click on an
//  existing one switches to the Select tool with it selected. With Select:
//  click a stroke to select it (⇧ adds or removes), or drag across empty
//  space to select every stroke the box touches (⇧ adds to the selection).
//  Dragging any selected stroke moves the whole selection; each stroke's
//  start and end handles reshape it, and the handle on an arrow head's base
//  corner resizes the head (⇧ keeps its proportions). ⌫ deletes the
//  selection, ⌘A selects everything, and every change is undoable.
//
//  Holding Space hands the mouse to the media, so a zoomed image can be
//  dragged around whichever tool is chosen.
//

import AppKit
import QuartzCore

@MainActor
final class CaptureViewerAnnotationView: NSView {
    /// Shorter drags than this (in view points) are treated as stray clicks.
    private static let minimumStrokeLength: CGFloat = 3
    private static let marqueeThreshold: CGFloat = 2
    private static let handleDiameter: CGFloat = 10
    /// Handles and strokes are easier to grab than they look.
    private static let handleHitRadius: CGFloat = 9
    private static let strokeHitSlop: CGFloat = 5

    private enum Handle: CaseIterable {
        case start
        case end
        case head
    }

    private enum Interaction {
        /// Moving every selected stroke from where it was at mouse down.
        case move(originals: [Int: CaptureViewerAnnotation], startPoint: CGPoint)
        case handle(Handle, index: Int, original: CaptureViewerAnnotation)
        /// A press on empty space: a click deselects, a drag draws a box.
        case marquee(startPoint: CGPoint, baseSelection: Set<Int>, isDragging: Bool)
        /// ⇧-click on a stroke toggles it once the mouse comes back up.
        case toggle(index: Int)
    }

    var activeTool: CaptureViewerTool? {
        didSet {
            guard activeTool != oldValue else { return }
            cancelDraft()
            if activeTool != .select {
                setSelection([])
            }
            window?.invalidateCursorRects(for: self)
        }
    }

    /// While Space is held the media takes the mouse, e.g. to pan a zoom.
    var isPanOverrideActive = false {
        didSet {
            guard isPanOverrideActive != oldValue else { return }
            restoreCursor()
            window?.invalidateCursorRects(for: self)
        }
    }

    /// Receives scroll and pinch gestures while this view holds the mouse,
    /// so zooming and panning keep working mid-drawing.
    weak var gestureTarget: NSView?
    /// Where the media is drawn, in this view's coordinates.
    var contentFrameProvider: (() -> CGRect)?
    /// Asks the toolbar to switch to the Select tool.
    var onRequestSelectTool: (() -> Void)?

    private let naturalMediaSize: CGSize
    private(set) var annotations: [CaptureViewerAnnotation] = []
    private var annotationLayers: [CAShapeLayer] = []
    private var draft: CaptureViewerAnnotation?
    private let draftLayer = CAShapeLayer()
    private let marqueeLayer = CAShapeLayer()
    private(set) var selectedIndices: Set<Int> = []
    private var handleLayers: [CAShapeLayer] = []
    private var interaction: Interaction?
    private var hoverCursorActive = false
    /// The stroke under a mouse-down while drawing; if the press turns out
    /// to be a click rather than a drag, that stroke gets selected.
    private var clickedAnnotationIndex: Int?

    init(naturalMediaSize: CGSize) {
        self.naturalMediaSize = naturalMediaSize
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        configure(draftLayer)
        layer?.addSublayer(draftLayer)
        marqueeLayer.lineWidth = 1
        marqueeLayer.isHidden = true
        layer?.addSublayer(marqueeLayer)
        updateSelectionColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var drawsAnnotations: Bool { activeTool == .arrow && !isPanOverrideActive }
    private var selectsAnnotations: Bool { activeTool == .select && !isPanOverrideActive }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point), drawsAnnotations || selectsAnnotations else { return nil }
        return self
    }

    override func resetCursorRects() {
        if drawsAnnotations {
            addCursorRect(bounds, cursor: .crosshair)
        }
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

    override func layout() {
        super.layout()
        contentFrameDidChange()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelectionColors()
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
        updateHandles()
        CATransaction.commit()
    }

    // MARK: Keys

    /// ⌫ deletes the selection; ⌘A selects every stroke.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command,
           event.charactersIgnoringModifiers?.lowercased() == "a",
           !annotations.isEmpty {
            if activeTool != .select {
                onRequestSelectTool?()
            }
            setSelection(Set(annotations.indices))
            return true
        }
        guard modifiers.isEmpty,
              event.keyCode == 51 || event.keyCode == 117,
              !selectedIndices.isEmpty else { return false }
        remove(selectedIndices)
        return true
    }

    /// Escape clears the selection before anything else.
    func deselect() -> Bool {
        guard !selectedIndices.isEmpty else { return false }
        setSelection([])
        return true
    }

    // MARK: Gestures pass through

    override func scrollWheel(with event: NSEvent) { gestureTarget?.scrollWheel(with: event) }
    override func magnify(with event: NSEvent) { gestureTarget?.magnify(with: event) }
    override func smartMagnify(with event: NSEvent) { gestureTarget?.smartMagnify(with: event) }

    // MARK: Mouse

    override func mouseMoved(with event: NSEvent) {
        guard selectsAnnotations, interaction == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        if handle(at: point) != nil {
            NSCursor.crosshair.set()
            hoverCursorActive = true
        } else if annotationIndex(at: point) != nil {
            NSCursor.openHand.set()
            hoverCursorActive = true
        } else {
            restoreCursor()
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard interaction == nil else { return }
        restoreCursor()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if drawsAnnotations {
            clickedAnnotationIndex = annotationIndex(at: point)
            beginDraft(at: point)
            return
        }
        guard selectsAnnotations else { return }
        let extending = event.modifierFlags.contains(.shift)

        if !extending, let hit = handle(at: point) {
            setSelection(selectedIndices.union([hit.index]))
            interaction = .handle(hit.handle, index: hit.index, original: annotations[hit.index])
            return
        }
        guard let index = annotationIndex(at: point) else {
            interaction = .marquee(
                startPoint: point,
                baseSelection: extending ? selectedIndices : [],
                isDragging: false
            )
            return
        }
        if extending {
            interaction = .toggle(index: index)
            return
        }
        if !selectedIndices.contains(index) {
            setSelection([index])
        }
        interaction = .move(
            originals: Dictionary(uniqueKeysWithValues: selectedIndices.map { ($0, annotations[$0]) }),
            startPoint: point
        )
        NSCursor.closedHand.set()
        hoverCursorActive = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if draft != nil {
            continueDraft(to: point, snapping: event.modifierFlags.contains(.shift))
            return
        }
        guard let interaction else { return }
        let shift = event.modifierFlags.contains(.shift)
        switch interaction {
        case .move(let originals, let startPoint):
            let moved = move(originals, by: CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y))
            moved.forEach { setAnnotation($0.value, at: $0.key) }
        case .handle(let handle, let index, let original):
            var annotation = original
            switch handle {
            case .start:
                annotation.start = endpoint(at: point, other: annotation.end, snapping: shift)
            case .end:
                annotation.end = endpoint(at: point, other: annotation.start, snapping: shift)
            case .head:
                resizeHead(of: &annotation, to: point, keepingProportions: shift)
            }
            setAnnotation(annotation, at: index)
        case .marquee(let startPoint, let baseSelection, let isDragging):
            guard isDragging
                || hypot(point.x - startPoint.x, point.y - startPoint.y) >= Self.marqueeThreshold else {
                return
            }
            self.interaction = .marquee(startPoint: startPoint, baseSelection: baseSelection, isDragging: true)
            let box = CGRect(
                x: min(startPoint.x, point.x),
                y: min(startPoint.y, point.y),
                width: abs(point.x - startPoint.x),
                height: abs(point.y - startPoint.y)
            )
            showMarquee(box)
            setSelection(baseSelection.union(annotationIndices(touching: box)))
        case .toggle:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let draft {
            let clickedIndex = clickedAnnotationIndex
            clickedAnnotationIndex = nil
            if !finishDraft(draft), let clickedIndex {
                onRequestSelectTool?()
                setSelection([clickedIndex])
                mouseMoved(with: event)
            }
            return
        }
        guard let interaction else { return }
        self.interaction = nil
        switch interaction {
        case .move(let originals, _):
            let changed = originals.filter { annotations[$0.key] != $0.value }
            if !changed.isEmpty {
                // The live edit already applied; record how to put it back.
                registerUndoRestoring(changed, actionName: "Move")
            }
        case .handle(_, let index, let original):
            if annotations[index] != original {
                registerUndoRestoring([index: original], actionName: "Edit \(original.style.title)")
            }
        case .marquee(_, let baseSelection, let isDragging):
            hideMarquee()
            if !isDragging {
                setSelection(baseSelection)
            }
        case .toggle(let index):
            setSelection(selectedIndices.symmetricDifference([index]))
        }
        mouseMoved(with: event)
    }

    // MARK: Drawing new strokes

    private func beginDraft(at point: CGPoint) {
        let settings = CaptureViewerArrowSettingsStore.shared.settings
        let start = unitPoint(for: point)
        draft = CaptureViewerAnnotation(
            style: settings.style,
            color: settings.color,
            thickness: settings.thickness,
            start: start,
            end: start
        )
        updateDraftLayer()
    }

    private func continueDraft(to point: CGPoint, snapping: Bool) {
        guard var draft else { return }
        draft.end = endpoint(at: point, other: draft.start, snapping: snapping)
        self.draft = draft
        updateDraftLayer()
    }

    /// Adds the draft unless it was too short to be a stroke (a click).
    @discardableResult
    private func finishDraft(_ draft: CaptureViewerAnnotation) -> Bool {
        cancelDraft()
        let start = viewPoint(for: draft.start)
        let end = viewPoint(for: draft.end)
        guard hypot(end.x - start.x, end.y - start.y) >= Self.minimumStrokeLength else { return false }
        insert([(annotations.count, draft)])
        return true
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

    // MARK: Editing

    /// Moves every stroke by the same amount, stopping as a group at the
    /// media's edges so their layout never distorts.
    private func move(
        _ originals: [Int: CaptureViewerAnnotation],
        by delta: CGPoint
    ) -> [Int: CaptureViewerAnnotation] {
        let frame = contentFrame
        guard frame.width > 0, frame.height > 0, !originals.isEmpty else { return originals }
        let points = originals.values.flatMap { [$0.start, $0.end] }
        let minX = points.map(\.x).min() ?? 0
        let maxX = points.map(\.x).max() ?? 1
        let minY = points.map(\.y).min() ?? 0
        let maxY = points.map(\.y).max() ?? 1
        let dx = min(max(delta.x / frame.width, -minX), 1 - maxX)
        let dy = min(max(delta.y / frame.height, -minY), 1 - maxY)
        return originals.mapValues { annotation in
            var annotation = annotation
            annotation.start = CGPoint(x: annotation.start.x + dx, y: annotation.start.y + dy)
            annotation.end = CGPoint(x: annotation.end.x + dx, y: annotation.end.y + dy)
            return annotation
        }
    }

    /// The unit point under `point`, snapped to 45° from `other` with Shift.
    private func endpoint(at point: CGPoint, other: CGPoint, snapping: Bool) -> CGPoint {
        let unit = unitPoint(for: point)
        guard snapping else { return unit }
        // Snap in media points, so 45° is 45° whatever the aspect ratio.
        let snapped = CaptureViewerAnnotationGeometry.snapped(mediaPoint(for: unit), from: mediaPoint(for: other))
        return clampedUnit(CGPoint(
            x: snapped.x / naturalMediaSize.width,
            y: snapped.y / naturalMediaSize.height
        ))
    }

    /// Dragging the head's corner sets how far back the base sits from the
    /// tip (length) and how far the corner sits from the shaft (width).
    /// With Shift, both scale together from the original shape.
    private func resizeHead(
        of annotation: inout CaptureViewerAnnotation,
        to point: CGPoint,
        keepingProportions: Bool
    ) {
        let scale = displayScale
        guard scale > 0 else { return }
        let start = viewPoint(for: annotation.start)
        let end = viewPoint(for: annotation.end)
        let lineWidth = annotation.thickness * scale
        let shaftLength = hypot(end.x - start.x, end.y - start.y)
        guard shaftLength > 0 else { return }
        let direction = CGPoint(x: (end.x - start.x) / shaftLength, y: (end.y - start.y) / shaftLength)
        let normal = CGPoint(x: -direction.y, y: direction.x)
        let tip = CGPoint(x: end.x - direction.x * lineWidth / 2, y: end.y - direction.y * lineWidth / 2)
        let offset = CGPoint(x: point.x - tip.x, y: point.y - tip.y)
        let current = annotation.resolvedHead
        var length = -(offset.x * direction.x + offset.y * direction.y)
        var halfWidth = abs(offset.x * normal.x + offset.y * normal.y)
        if keepingProportions {
            let corner = CGPoint(
                x: -direction.x * current.length * scale + normal.x * current.halfWidth * scale,
                y: -direction.y * current.length * scale + normal.y * current.halfWidth * scale
            )
            let cornerLengthSquared = corner.x * corner.x + corner.y * corner.y
            guard cornerLengthSquared > 0 else { return }
            let factor = (offset.x * corner.x + offset.y * corner.y) / cornerLengthSquared
            length = current.length * scale * factor
            halfWidth = current.halfWidth * scale * factor
        }
        length = min(max(length, lineWidth * 1.2), shaftLength)
        halfWidth = max(halfWidth, lineWidth * 0.6)
        annotation.headLength = length / scale
        annotation.headHalfWidth = halfWidth / scale
    }

    // MARK: Model changes

    /// Inserts strokes at their indices (ascending), selecting nothing new.
    private func insert(_ items: [(index: Int, annotation: CaptureViewerAnnotation)]) {
        guard !items.isEmpty else { return }
        var selection = selectedIndices
        for (index, annotation) in items.sorted(by: { $0.index < $1.index }) {
            let shapeLayer = CAShapeLayer()
            configure(shapeLayer)
            render(annotation, into: shapeLayer)
            // Annotation layers sit first, below the draft and the handles.
            layer?.insertSublayer(shapeLayer, at: UInt32(index))
            annotations.insert(annotation, at: index)
            annotationLayers.insert(shapeLayer, at: index)
            selection = Set(selection.map { $0 >= index ? $0 + 1 : $0 })
        }
        let indices = Set(items.map(\.index))
        undoManager?.registerUndo(withTarget: self) { $0.remove(indices) }
        undoManager?.setActionName(items.count == 1 ? items[0].annotation.style.title : "Markup")
        setSelection(selection)
    }

    private func remove(_ indices: Set<Int>) {
        let indices = indices.filter { annotations.indices.contains($0) }
        guard !indices.isEmpty else { return }
        var removed: [(index: Int, annotation: CaptureViewerAnnotation)] = []
        for index in indices.sorted(by: >) {
            removed.append((index, annotations.remove(at: index)))
            annotationLayers.remove(at: index).removeFromSuperlayer()
        }
        let selection = Set(selectedIndices.subtracting(indices).map { selected in
            selected - indices.filter { $0 < selected }.count
        })
        undoManager?.registerUndo(withTarget: self) { $0.insert(removed) }
        undoManager?.setActionName(
            removed.count == 1 ? "Delete \(removed[0].annotation.style.title)" : "Delete Markup"
        )
        setSelection(selection)
    }

    /// Records putting `previous` back; that undo records its own redo.
    private func registerUndoRestoring(_ previous: [Int: CaptureViewerAnnotation], actionName: String) {
        undoManager?.registerUndo(withTarget: self) { $0.replace(previous, actionName: actionName) }
        undoManager?.setActionName(actionName)
    }

    private func replace(_ replacements: [Int: CaptureViewerAnnotation], actionName: String) {
        var previous: [Int: CaptureViewerAnnotation] = [:]
        for (index, annotation) in replacements where annotations.indices.contains(index) {
            previous[index] = annotations[index]
            setAnnotation(annotation, at: index)
        }
        registerUndoRestoring(previous, actionName: actionName)
    }

    /// Applies an edit without recording it, for live dragging.
    private func setAnnotation(_ annotation: CaptureViewerAnnotation, at index: Int) {
        guard annotations.indices.contains(index) else { return }
        annotations[index] = annotation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        render(annotation, into: annotationLayers[index])
        updateHandles()
        CATransaction.commit()
    }

    private func setSelection(_ indices: Set<Int>) {
        let indices = indices.filter { annotations.indices.contains($0) }
        guard selectedIndices != indices else { return }
        selectedIndices = indices
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateHandles()
        CATransaction.commit()
    }

    // MARK: Hit testing

    /// The handle under `point`, checking the topmost selected stroke first.
    private func handle(at point: CGPoint) -> (handle: Handle, index: Int)? {
        for index in selectedIndices.sorted(by: >) {
            for handle in [Handle.head, .end, .start] {
                guard let center = handlePoint(handle, of: annotations[index]) else { continue }
                if hypot(point.x - center.x, point.y - center.y) <= Self.handleHitRadius {
                    return (handle, index)
                }
            }
        }
        return nil
    }

    /// The topmost stroke under `point`.
    private func annotationIndex(at point: CGPoint) -> Int? {
        annotations.indices.reversed().first { index in
            let annotation = annotations[index]
            let start = viewPoint(for: annotation.start)
            let end = viewPoint(for: annotation.end)
            let lineWidth = annotation.thickness * displayScale
            let slop = max(lineWidth / 2 + Self.strokeHitSlop, 6)
            if CaptureViewerAnnotationGeometry.distance(from: point, toSegmentFrom: start, to: end) <= slop {
                return true
            }
            guard annotation.style == .arrow, let head = head(of: annotation) else { return false }
            let triangle = CGMutablePath()
            triangle.addLines(between: [head.tip, head.leadingCorner, head.trailingCorner])
            triangle.closeSubpath()
            return triangle.contains(point)
        }
    }

    /// Every stroke the selection box touches, counting its stroke width.
    private func annotationIndices(touching box: CGRect) -> Set<Int> {
        Set(annotations.indices.filter { index in
            let annotation = annotations[index]
            let reach = annotation.thickness * displayScale / 2
            let area = box.insetBy(dx: -reach, dy: -reach)
            if CaptureViewerAnnotationGeometry.segment(
                from: viewPoint(for: annotation.start),
                to: viewPoint(for: annotation.end),
                intersects: area
            ) {
                return true
            }
            guard annotation.style == .arrow, let head = head(of: annotation) else { return false }
            return CaptureViewerAnnotationGeometry.triangle(
                [head.tip, head.leadingCorner, head.trailingCorner],
                intersects: area
            )
        })
    }

    // MARK: Rendering

    private func configure(_ shapeLayer: CAShapeLayer) {
        shapeLayer.lineCap = .round
        shapeLayer.lineJoin = .round
        shapeLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    private func render(_ annotation: CaptureViewerAnnotation, into shapeLayer: CAShapeLayer) {
        let color = annotation.color.nsColor.cgColor
        let scale = displayScale
        let lineWidth = annotation.thickness * scale
        let head = annotation.resolvedHead
        shapeLayer.frame = bounds
        shapeLayer.path = CaptureViewerAnnotationGeometry.path(
            for: annotation.style,
            from: viewPoint(for: annotation.start),
            to: viewPoint(for: annotation.end),
            lineWidth: lineWidth,
            headLength: head.length * scale,
            headHalfWidth: head.halfWidth * scale
        )
        shapeLayer.lineWidth = lineWidth
        shapeLayer.strokeColor = color
        shapeLayer.fillColor = annotation.style == .arrow ? color : nil
    }

    private func head(of annotation: CaptureViewerAnnotation) -> CaptureViewerArrowHead? {
        let scale = displayScale
        let head = annotation.resolvedHead
        return CaptureViewerAnnotationGeometry.arrowHead(
            from: viewPoint(for: annotation.start),
            to: viewPoint(for: annotation.end),
            lineWidth: annotation.thickness * scale,
            length: head.length * scale,
            halfWidth: head.halfWidth * scale
        )
    }

    private func handlePoint(_ handle: Handle, of annotation: CaptureViewerAnnotation) -> CGPoint? {
        switch handle {
        case .start: return viewPoint(for: annotation.start)
        case .end: return viewPoint(for: annotation.end)
        case .head:
            guard annotation.style == .arrow else { return nil }
            return head(of: annotation)?.leadingCorner
        }
    }

    /// Every selected stroke shows its handles.
    private func updateHandles() {
        let centers = selectedIndices.sorted().flatMap { index in
            Handle.allCases.compactMap { handlePoint($0, of: annotations[index]) }
        }
        while handleLayers.count < centers.count {
            let handleLayer = CAShapeLayer()
            handleLayer.lineWidth = 1.5
            handleLayer.shadowColor = NSColor.black.cgColor
            handleLayer.shadowOpacity = 0.22
            handleLayer.shadowRadius = 1.5
            handleLayer.shadowOffset = CGSize(width: 0, height: -0.5)
            layer?.insertSublayer(handleLayer, below: marqueeLayer)
            handleLayers.append(handleLayer)
        }
        updateSelectionColors()
        let diameter = Self.handleDiameter
        for (index, handleLayer) in handleLayers.enumerated() {
            guard index < centers.count else {
                handleLayer.isHidden = true
                continue
            }
            let center = centers[index]
            handleLayer.isHidden = false
            handleLayer.frame = bounds
            handleLayer.path = CGPath(
                ellipseIn: CGRect(
                    x: center.x - diameter / 2,
                    y: center.y - diameter / 2,
                    width: diameter,
                    height: diameter
                ),
                transform: nil
            )
        }
    }

    private func showMarquee(_ box: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marqueeLayer.isHidden = false
        marqueeLayer.frame = bounds
        marqueeLayer.path = CGPath(
            roundedRect: box.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: min(3, box.width / 2),
            cornerHeight: min(3, box.height / 2),
            transform: nil
        )
        CATransaction.commit()
    }

    private func hideMarquee() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marqueeLayer.isHidden = true
        marqueeLayer.path = nil
        CATransaction.commit()
    }

    /// Handles are white dots ringed in the accent colour, and the selection
    /// box is a faint accent wash: the viewer's selection colour throughout.
    private func updateSelectionColors() {
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        for handleLayer in handleLayers {
            handleLayer.fillColor = NSColor.white.cgColor
            handleLayer.strokeColor = palette.accent.cgColor
        }
        marqueeLayer.fillColor = palette.accent.withAlphaComponent(0.1).cgColor
        marqueeLayer.strokeColor = palette.accent.withAlphaComponent(0.7).cgColor
    }

    private func restoreCursor() {
        guard hoverCursorActive else { return }
        hoverCursorActive = false
        NSCursor.arrow.set()
        // Let the media below (e.g. the zoomed image's hand) take over again.
        if let gestureTarget {
            window?.invalidateCursorRects(for: gestureTarget)
        }
    }

    // MARK: Coordinates

    private var contentFrame: CGRect { contentFrameProvider?() ?? bounds }

    /// View points per media point at the current zoom.
    private var displayScale: CGFloat { contentFrame.width / max(1, naturalMediaSize.width) }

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
