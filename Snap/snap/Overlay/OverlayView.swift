//
//  OverlayView.swift
//  snap
//
//  Measurement chrome only: T-cap crosshairs (no filled rects).
//

import AppKit

/// Immutable render input. The AppKit overlay does not observe AppState; it is
/// handed one coherent snapshot per display frame, avoiding both broad Combine
/// invalidation and partially updated animation coordinates.
struct OverlayRenderSnapshot: Equatable {
    var guides: [Guide]
    var heldMeasurements: [HeldMeasurement]
    var retiringHeldMeasurements: [HeldMeasurement]
    var retiringHeldMeasurementOpacities: [UUID: CGFloat]
    var overlayFrame: OverlayFrame?
    var measurementTolerance: MeasurementTolerance
    /// When set, live size pill shows continuous-scrub feedback instead of WxH.
    var toleranceScrubDisplayValue: Int?
    var showsRayCaps: Bool
    var visibleRayAxes: MeasurementRayAxes
    var horizontalRayVisibility: CGFloat
    var verticalRayVisibility: CGFloat
    var rayCapVisibility: CGFloat
    var isDraggingSelection: Bool
    var dragStart: CGPoint?
    var dragCurrent: CGPoint?
    var selectionVisualStyle: SelectionVisualStyle
    var selectionOpacity: CGFloat
    var transientChromeOpacity: CGFloat
    var snapChromeOpacity: CGFloat
    var persistentChromeOpacity: CGFloat
    var retiringSelectionStart: CGPoint?
    var retiringSelectionCurrent: CGPoint?
    var retiringSelectionOpacity: CGFloat
    var isRecordingSelection: Bool
    var isSelectionRecordingPaused: Bool
    var selectionPillLabelOverride: String?
    var toastMessage: String?

    @MainActor
    init(state: AppState) {
        guides = state.guides
        heldMeasurements = state.heldMeasurements
        retiringHeldMeasurements = state.retiringHeldMeasurements
        retiringHeldMeasurementOpacities = state.retiringHeldMeasurementOpacities
        overlayFrame = state.overlayFrame
        measurementTolerance = state.measurementTolerance
        toleranceScrubDisplayValue = state.toleranceScrubDisplayValue
        showsRayCaps = state.showsRayCaps
        visibleRayAxes = state.visibleRayAxes
        horizontalRayVisibility = state.horizontalRayVisibility
        verticalRayVisibility = state.verticalRayVisibility
        rayCapVisibility = state.rayCapVisibility
        isDraggingSelection = state.isDraggingSelection
        dragStart = state.dragStart
        dragCurrent = state.dragCurrent
        selectionVisualStyle = state.selectionVisualStyle
        selectionOpacity = state.selectionOpacity
        transientChromeOpacity = state.transientChromeOpacity
        snapChromeOpacity = state.snapChromeOpacity
        persistentChromeOpacity = state.persistentChromeOpacity
        retiringSelectionStart = state.retiringSelectionStart
        retiringSelectionCurrent = state.retiringSelectionCurrent
        retiringSelectionOpacity = state.retiringSelectionOpacity
        isRecordingSelection = state.isRecordingSelection
        isSelectionRecordingPaused = state.isSelectionRecordingPaused
        selectionPillLabelOverride = state.selectionPillLabelOverride
        toastMessage = state.toastMessage
    }
}

final class OverlayView: NSView {
    private enum HeldMeasurementLayer {
        case linework
        case labels
    }

    private var snapshot: OverlayRenderSnapshot?

    private let accent = SnapColors.accent
    private let guideColor = NSColor.systemTeal
    private let heldColor = NSColor.systemOrange
    private let objectColor = NSColor.systemYellow
    private let lenientToleranceOutline = NSColor(
        srgbRed: 173 / 255,
        green: 210 / 255,
        blue: 186 / 255,
        alpha: 1
    )
    private let strictToleranceOutline = NSColor(
        srgbRed: 231 / 255,
        green: 177 / 255,
        blue: 180 / 255,
        alpha: 1
    )
    /// Snap rays + T-caps (1px thicker than the previous 1.5pt stroke).
    private let rayLineWidth = MeasurementChromeRenderer.rayLineWidth

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    /// Apply a new frame and invalidate only the pixels occupied by the old or
    /// new dynamic chrome. Static guide/held changes and toast changes are rare
    /// and deliberately fall back to a complete redraw.
    func apply(_ newSnapshot: OverlayRenderSnapshot) {
        guard let screen = window?.screen else {
            snapshot = newSnapshot
            needsDisplay = true
            return
        }
        let oldSnapshot = snapshot
        guard oldSnapshot != newSnapshot else { return }
        snapshot = newSnapshot

        guard let oldSnapshot else {
            needsDisplay = true
            return
        }
        if oldSnapshot.guides != newSnapshot.guides
            || oldSnapshot.heldMeasurements != newSnapshot.heldMeasurements
            || oldSnapshot.retiringHeldMeasurements != newSnapshot.retiringHeldMeasurements
            || oldSnapshot.retiringHeldMeasurementOpacities
                != newSnapshot.retiringHeldMeasurementOpacities
            || oldSnapshot.measurementTolerance != newSnapshot.measurementTolerance
            || oldSnapshot.toleranceScrubDisplayValue != newSnapshot.toleranceScrubDisplayValue
            || oldSnapshot.showsRayCaps != newSnapshot.showsRayCaps
            || oldSnapshot.visibleRayAxes != newSnapshot.visibleRayAxes
            || oldSnapshot.selectionVisualStyle != newSnapshot.selectionVisualStyle
            || oldSnapshot.persistentChromeOpacity != newSnapshot.persistentChromeOpacity
            || oldSnapshot.toastMessage != newSnapshot.toastMessage {
            needsDisplay = true
            return
        }

        var dirty = dynamicBounds(for: oldSnapshot, on: screen)
        if let newBounds = dynamicBounds(for: newSnapshot, on: screen) {
            dirty = dirty.map { $0.union(newBounds) } ?? newBounds
        }
        guard var dirty else { return }
        dirty = dirty.intersection(screen.frame)
        guard !dirty.isNull, !dirty.isEmpty else { return }
        dirty.origin.x -= screen.frame.minX
        dirty.origin.y -= screen.frame.minY
        setNeedsDisplay(dirty.insetBy(dx: -3, dy: -3).intersection(bounds))
    }

    private func dynamicBounds(
        for snapshot: OverlayRenderSnapshot,
        on screen: NSScreen
    ) -> CGRect? {
        let screenFrame = screen.frame
        let localBounds = CGRect(origin: .zero, size: screenFrame.size)
        var result: CGRect?
        func include(_ rect: CGRect) {
            guard rect.intersects(screenFrame) else { return }
            result = result.map { $0.union(rect) } ?? rect
        }
        func includeSelection(
            start: CGPoint?,
            current: CGPoint?,
            committed: Bool
        ) {
            guard let start, let current else { return }
            let rect = CGRect(
                x: min(start.x, current.x),
                y: min(start.y, current.y),
                width: abs(current.x - start.x),
                height: abs(current.y - start.y)
            )
            guard rect.intersects(screenFrame) else { return }
            include(rect.insetBy(dx: -4, dy: -4))

            let localRect = rect.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
            let label = MeasurementPillLayout.dimensionLabel(
                for: rect,
                scale: screen.backingScaleFactor
            )
            let gap = committed
                ? MeasurementPillLayout.gapAboveCommittedSelection
                : MeasurementPillLayout.gapAboveSelection
            let localPill = MeasurementPillLayout.measurementPillFrame(
                for: label,
                near: CGPoint(x: localRect.midX, y: localRect.maxY + gap),
                centeredOnX: localRect.midX,
                clampTo: localBounds
            )
            let pill = localPill.offsetBy(dx: screenFrame.minX, dy: screenFrame.minY)
            include(pill.insetBy(dx: -4, dy: -4))
            include(CGRect(x: pill.midX - 220, y: pill.minY, width: 440, height: 90))
        }

        includeSelection(
            start: snapshot.retiringSelectionStart,
            current: snapshot.retiringSelectionCurrent,
            committed: false
        )
        includeSelection(
            start: snapshot.dragStart,
            current: snapshot.dragCurrent,
            committed: !snapshot.isDraggingSelection
        )

        if let frame = snapshot.overlayFrame, screenFrame.insetBy(dx: -2, dy: -2).contains(frame.cursorGlobal) {
            if let bounds = frame.bounds?.rect { include(bounds.insetBy(dx: -12, dy: -12)) }
            if let object = frame.objectBox?.rect {
                include(object.insetBy(dx: -12, dy: -12))
                include(CGRect(x: object.midX - 180, y: object.maxY, width: 360, height: 70))
            }
            include(CGRect(
                x: frame.cursorGlobal.x - 20,
                y: frame.cursorGlobal.y - 20,
                width: 340,
                height: 110
            ))
        }
        return result
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSGraphicsContext.current?.cgContext.clear(dirtyRect)
        guard let state = snapshot else { return }
        guard let window, let screen = window.screen else { return }

        let screenFrame = screen.frame
        func local(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x - screenFrame.minX, y: p.y - screenFrame.minY)
        }
        func localRect(_ r: CGRect) -> CGRect {
            CGRect(
                x: r.origin.x - screenFrame.minX,
                y: r.origin.y - screenFrame.minY,
                width: r.width,
                height: r.height
            )
        }

        if state.persistentChromeOpacity > 0.001 {
            let context = NSGraphicsContext.current?.cgContext
            context?.saveGState()
            context?.setAlpha(state.persistentChromeOpacity)
            for guide in state.guides where guide.displayID == screen.displayID {
                drawGuide(guide, screenFrame: screenFrame)
            }
            // Draw held measurements in layers so no persistent line can cross
            // over a dimension pill belonging to an earlier measurement.
            for held in state.heldMeasurements {
                drawHeld(
                    held,
                    layer: .linework,
                    local: local,
                    localRect: localRect,
                    drawRayCaps: state.showsRayCaps,
                    screenFrame: screenFrame
                )
            }
            for held in state.retiringHeldMeasurements {
                context?.saveGState()
                context?.setAlpha(
                    state.persistentChromeOpacity
                        * (state.retiringHeldMeasurementOpacities[held.id] ?? 0)
                )
                drawHeld(
                    held,
                    layer: .linework,
                    local: local,
                    localRect: localRect,
                    drawRayCaps: state.showsRayCaps,
                    screenFrame: screenFrame
                )
                context?.restoreGState()
            }
            for held in state.heldMeasurements {
                drawHeld(
                    held,
                    layer: .labels,
                    local: local,
                    localRect: localRect,
                    drawRayCaps: state.showsRayCaps,
                    screenFrame: screenFrame
                )
            }
            for held in state.retiringHeldMeasurements {
                context?.saveGState()
                context?.setAlpha(
                    state.persistentChromeOpacity
                        * (state.retiringHeldMeasurementOpacities[held.id] ?? 0)
                )
                drawHeld(
                    held,
                    layer: .labels,
                    local: local,
                    localRect: localRect,
                    drawRayCaps: state.showsRayCaps,
                    screenFrame: screenFrame
                )
                context?.restoreGState()
            }
            context?.restoreGState()
        }

        // Stack status/warning pills above the live size pill (same chrome).
        var sizePillRect: CGRect?

        // Previous selection fading out when a new drag begins.
        if let s = state.retiringSelectionStart, let c = state.retiringSelectionCurrent {
            drawSelectionMarquee(
                from: s,
                to: c,
                opacity: state.retiringSelectionOpacity * state.transientChromeOpacity,
                screenFrame: screenFrame,
                localRect: localRect,
                scale: screen.backingScaleFactor,
                committed: false,
                showSizePill: true,
                sizePillRect: &sizePillRect
            )
        }

        // Smart drag selection: solid accent outline + soft fill. After release
        // these same two points animate inward to the detected element bounds.
        if let s = state.dragStart, let c = state.dragCurrent {
            drawSelectionMarquee(
                from: s,
                to: c,
                opacity: state.selectionOpacity * state.transientChromeOpacity,
                screenFrame: screenFrame,
                localRect: localRect,
                scale: screen.backingScaleFactor,
                committed: !state.isDraggingSelection,
                showSizePill: true,
                sizePillRect: &sizePillRect
            )
        }

        guard let frame = state.overlayFrame,
              screenFrame.contains(frame.cursorGlobal)
                || screenFrame.insetBy(dx: -2, dy: -2).contains(frame.cursorGlobal) else {
            drawStatusPill(state.toastMessage, above: sizePillRect, near: nil)
            return
        }

        let cursor = local(frame.cursorGlobal)

        // Live snap: 4-direction rays + T-caps + dimensions (no fill, no corner box).
        // Fades out while dragging a selection; selection marquee stays fully visible.
        let snapAlpha = state.snapChromeOpacity * state.transientChromeOpacity
        if snapAlpha > 0.001, let bounds = frame.bounds {
            let context = NSGraphicsContext.current?.cgContext
            context?.saveGState()
            context?.setAlpha(snapAlpha)

            let lr = localRect(bounds.rect)
            let scrubValue = state.toleranceScrubDisplayValue
            let liveSizePill = drawSnapCross(
                cursor: cursor,
                box: lr,
                color: accent,
                widthPx: bounds.pixelWidth,
                heightPx: bounds.pixelHeight,
                pillOutlineColor: tolerancePillOutlineColor(
                    for: state.measurementTolerance,
                    showingScrubFeedback: scrubValue != nil
                ),
                pillFillColor: tolerancePillFillColor(
                    for: state.measurementTolerance,
                    showingScrubFeedback: scrubValue != nil
                ),
                toleranceScrubDisplayValue: scrubValue,
                drawCaps: false,
                axes: state.visibleRayAxes,
                horizontalProgress: state.horizontalRayVisibility,
                verticalProgress: state.verticalRayVisibility
            )

            context?.restoreGState()

            // Prefer the live size pill only when snap chrome is fully visible;
            // while fading/hidden, keep the selection size pill as the anchor.
            if sizePillRect == nil || snapAlpha >= 0.99 {
                sizePillRect = liveSizePill
            }
        }

        if snapAlpha > 0.001,
           state.rayCapVisibility > 0.001,
           (frame.includesRayCaps || !state.showsRayCaps),
           let capBounds = frame.bounds {
            let context = NSGraphicsContext.current?.cgContext
            context?.saveGState()
            context?.setAlpha(snapAlpha * state.rayCapVisibility)
            MeasurementChromeRenderer.drawSnapRayCaps(
                cursor: cursor,
                box: localRect(capBounds.rect),
                color: accent,
                lineWidth: rayLineWidth,
                progress: state.rayCapVisibility,
                horizontalProgress: state.horizontalRayVisibility,
                verticalProgress: state.verticalRayVisibility
            )
            context?.restoreGState()
        }

        // Object detect: thin outline only (same fade as the rays).
        if snapAlpha > 0.001, let obj = frame.objectBox {
            let context = NSGraphicsContext.current?.cgContext
            context?.saveGState()
            context?.setAlpha(snapAlpha)
            let lr = localRect(obj.rect)
            drawObjectOutline(lr, color: objectColor, label: obj.dimensionString)
            context?.restoreGState()
        }

        drawStatusPill(state.toastMessage, above: sizePillRect, near: cursor)
    }

    // MARK: - Selection marquee

    private func drawSelectionMarquee(
        from start: CGPoint,
        to current: CGPoint,
        opacity: CGFloat,
        screenFrame: CGRect,
        localRect: (CGRect) -> CGRect,
        scale: CGFloat,
        committed: Bool,
        showSizePill: Bool,
        sizePillRect: inout CGRect?
    ) {
        guard opacity > 0.001 else { return }
        let r = CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
        guard r.intersects(screenFrame) else { return }

        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        context?.setAlpha(opacity)

        let lr = localRect(r)
        let visualStyle = snapshot?.selectionVisualStyle ?? .measurement
        let fillColor = snapshot?.isSelectionRecordingPaused == true
            ? visualStyle.outlineColor.blended(withFraction: 0.62, of: .white)?
                .withAlphaComponent(0.32)
            : visualStyle.fillColor
        (fillColor ?? visualStyle.fillColor).setFill()
        NSBezierPath(rect: lr).fill()
        visualStyle.outlineColor.setStroke()
        let path = NSBezierPath(rect: lr.insetBy(dx: 0.5, dy: 0.5))
        path.lineWidth = 1
        path.stroke()

        if showSizePill {
            let gap = committed
                ? MeasurementPillLayout.gapAboveCommittedSelection
                : MeasurementPillLayout.gapAboveSelection
            let label = MeasurementPillLayout.dimensionLabel(for: r, scale: scale)
            let pill = drawSelectionSizePill(
                label,
                near: CGPoint(x: lr.midX, y: lr.maxY + gap),
                centeredOnX: lr.midX
            )
            // Prefer the live/active selection pill over a retiring one for status stack.
            if sizePillRect == nil || opacity >= 0.99 {
                sizePillRect = pill
            }
        }
        context?.restoreGState()
    }

    // MARK: - Snap cross (T-caps)

    ///
    /// ```
    ///         ┬
    ///         |
    ///  -------+-------
    ///         |
    ///         ┴
    /// ```
    @discardableResult
    private func drawSnapCross(
        cursor: CGPoint,
        box: CGRect,
        color: NSColor,
        widthPx: Int,
        heightPx: Int,
        pillOutlineColor: NSColor = MeasurementPillLayout.outlineStroke,
        pillFillColor: NSColor = MeasurementPillLayout.baseFill,
        toleranceScrubDisplayValue: Int? = nil,
        drawCaps: Bool = true,
        axes: MeasurementRayAxes = .both,
        horizontalProgress: CGFloat = 1,
        verticalProgress: CGFloat = 1
    ) -> CGRect {
        MeasurementChromeRenderer.drawSnapCross(
            cursor: cursor,
            box: box,
            color: color,
            lineWidth: rayLineWidth,
            drawCaps: drawCaps,
            horizontalProgress: horizontalProgress,
            verticalProgress: verticalProgress
        )

        let dimensionText = axes.dimensionLabel(width: widthPx, height: heightPx)
        let near = CGPoint(x: cursor.x + 14, y: cursor.y + 14)
        if let scrubValue = toleranceScrubDisplayValue {
            return drawToleranceScrubPill(
                value: scrubValue,
                dimensionText: dimensionText,
                near: near,
                outlineColor: pillOutlineColor,
                fillColor: pillFillColor
            )
        }

        return drawMeasurementPill(
            dimensionText,
            near: near,
            outlineColor: pillOutlineColor,
            fillColor: pillFillColor
        )
    }

    private func tolerancePillOutlineColor(
        for tolerance: MeasurementTolerance,
        showingScrubFeedback: Bool = false
    ) -> NSColor {
        // Continuous scrub keeps neutral chrome; discrete levels still tint.
        if showingScrubFeedback || tolerance.isContinuous {
            return MeasurementPillLayout.outlineStroke
        }
        switch tolerance {
        case .lenient: return lenientToleranceOutline
        case .medium, .continuous: return MeasurementPillLayout.outlineStroke
        case .strict: return strictToleranceOutline
        }
    }

    private func tolerancePillFillColor(
        for tolerance: MeasurementTolerance,
        showingScrubFeedback: Bool = false
    ) -> NSColor {
        if showingScrubFeedback || tolerance.isContinuous {
            return MeasurementPillLayout.baseFill
        }
        switch tolerance {
        case .lenient:
            return NSColor(srgbRed: 239 / 255, green: 249 / 255, blue: 242 / 255, alpha: 1)
        case .medium, .continuous:
            return MeasurementPillLayout.baseFill
        case .strict:
            return NSColor(srgbRed: 253 / 255, green: 241 / 255, blue: 242 / 255, alpha: 1)
        }
    }

    private func strokeHCap(at point: CGPoint, half: CGFloat, color: NSColor, lineWidth: CGFloat = 1) {
        MeasurementChromeRenderer.strokeHorizontalCap(
            at: point,
            half: half,
            color: color,
            lineWidth: lineWidth
        )
    }

    private func strokeVCap(at point: CGPoint, half: CGFloat, color: NSColor, lineWidth: CGFloat = 1) {
        MeasurementChromeRenderer.strokeVerticalCap(
            at: point,
            half: half,
            color: color,
            lineWidth: lineWidth
        )
    }

    private func drawObjectOutline(_ rect: CGRect, color: NSColor, label: String) {
        color.setStroke()
        let path = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5))
        path.lineWidth = 1
        path.stroke()
        drawLabel(label, near: CGPoint(x: rect.midX, y: rect.maxY + 8), color: color)
    }

    // MARK: - Guides / held

    private func drawGuide(_ guide: Guide, screenFrame: CGRect) {
        guideColor.withAlphaComponent(0.85).setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1
        path.setLineDash([6, 4], count: 2, phase: 0)
        switch guide.orientation {
        case .horizontal:
            let y = guide.position - screenFrame.minY
            path.move(to: CGPoint(x: 0, y: y))
            path.line(to: CGPoint(x: bounds.width, y: y))
        case .vertical:
            let x = guide.position - screenFrame.minX
            path.move(to: CGPoint(x: x, y: 0))
            path.line(to: CGPoint(x: x, y: bounds.height))
        }
        path.stroke()
    }

    private func drawHeld(
        _ held: HeldMeasurement,
        layer: HeldMeasurementLayer,
        local: (CGPoint) -> CGPoint,
        localRect: (CGRect) -> CGRect,
        drawRayCaps: Bool,
        screenFrame: CGRect
    ) {
        heldColor.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1

        switch held.kind {
        case .horizontal(let y, let x1, let x2, let drawsCaps):
            let globalLine = CGRect(
                x: min(x1, x2),
                y: y - 1,
                width: max(1, abs(x2 - x1)),
                height: 2
            )
            guard heldMeasurementCanDraw(
                anchor: CGPoint(x: (x1 + x2) / 2, y: y),
                footprint: globalLine,
                on: screenFrame
            ) else { return }
            let p1 = local(CGPoint(x: x1, y: y))
            let p2 = local(CGPoint(x: x2, y: y))
            switch layer {
            case .linework:
                path.move(to: p1)
                path.line(to: p2)
                path.stroke()
                if drawsCaps {
                    strokeVCap(at: p1, half: 6, color: heldColor)
                    strokeVCap(at: p2, half: 6, color: heldColor)
                }
            case .labels:
                drawLabel(held.label, near: CGPoint(x: (p1.x + p2.x) / 2, y: p1.y + 8), color: heldColor)
            }
        case .vertical(let x, let y1, let y2, let drawsCaps):
            let globalLine = CGRect(
                x: x - 1,
                y: min(y1, y2),
                width: 2,
                height: max(1, abs(y2 - y1))
            )
            guard heldMeasurementCanDraw(
                anchor: CGPoint(x: x, y: (y1 + y2) / 2),
                footprint: globalLine,
                on: screenFrame
            ) else { return }
            let p1 = local(CGPoint(x: x, y: y1))
            let p2 = local(CGPoint(x: x, y: y2))
            switch layer {
            case .linework:
                path.move(to: p1)
                path.line(to: p2)
                path.stroke()
                if drawsCaps {
                    strokeHCap(at: p1, half: 6, color: heldColor)
                    strokeHCap(at: p2, half: 6, color: heldColor)
                }
            case .labels:
                drawLabel(held.label, near: CGPoint(x: p1.x + 10, y: (p1.y + p2.y) / 2), color: heldColor)
            }
        case .box(let bounds):
            let anchor = CGPoint(x: bounds.rect.midX, y: bounds.rect.midY)
            guard heldMeasurementCanDraw(
                anchor: anchor,
                footprint: bounds.rect,
                on: screenFrame
            ) else { return }
            let lr = localRect(bounds.rect)
            let mid = CGPoint(x: lr.midX, y: lr.midY)
            drawHeldSnapCross(
                cursor: mid,
                box: lr,
                measurementBounds: bounds,
                drawCaps: drawRayCaps,
                layer: layer
            )
        case .pinnedSnap(let cursor, let measurementBounds, let drawsRayCaps):
            guard screenFrame.contains(cursor) else { return }
            guard heldMeasurementCanDraw(
                anchor: cursor,
                footprint: measurementBounds.rect,
                on: screenFrame
            ) else { return }
            let pinnedCursor = local(cursor)
            drawHeldSnapCross(
                cursor: pinnedCursor,
                box: localRect(measurementBounds.rect),
                measurementBounds: measurementBounds,
                drawCaps: drawsRayCaps,
                layer: layer
            )
        }
    }

    private func drawHeldSnapCross(
        cursor: CGPoint,
        box: CGRect,
        measurementBounds: MeasurementBounds,
        drawCaps: Bool,
        layer: HeldMeasurementLayer
    ) {
        switch layer {
        case .linework:
            MeasurementChromeRenderer.drawSnapCross(
                cursor: cursor,
                box: box,
                color: heldColor,
                lineWidth: rayLineWidth,
                drawCaps: drawCaps
            )
        case .labels:
            drawMeasurementPill(
                measurementBounds.dimensionString,
                near: CGPoint(x: cursor.x + 14, y: cursor.y + 14)
            )
        }
    }

    private func heldMeasurementCanDraw(
        anchor: CGPoint,
        footprint: CGRect,
        on screenFrame: CGRect
    ) -> Bool {
        if !AppSettings.shared.allowMeasurementsAcrossDisplays {
            return screenFrame.contains(anchor)
        }
        return footprint.intersects(screenFrame)
    }

    // MARK: - Labels / chrome

    private func drawLabel(_ text: String, near point: CGPoint, color: NSColor) {
        MeasurementChromeRenderer.drawLabel(
            text,
            in: MeasurementChromeRenderer.labelFrame(text, near: point, clampTo: bounds),
            color: color
        )
    }

    /// Shared chrome for dimension labels and status/warning messages.
    @discardableResult
    private func drawMeasurementPill(
        _ text: String,
        near point: CGPoint,
        centeredOnX centerX: CGFloat? = nil,
        outlineColor: NSColor = MeasurementPillLayout.outlineStroke,
        fillColor: NSColor = MeasurementPillLayout.baseFill
    ) -> CGRect {
        let box = pillFrame(for: text, near: point, centeredOnX: centerX)
        fillPillBackground(box, outlineColor: outlineColor, fillColor: fillColor)
        let attrs = MeasurementPillLayout.textAttributes
        let padX = MeasurementPillLayout.padX
        let padY = MeasurementPillLayout.padY
        (text as NSString).draw(
            at: CGPoint(x: box.minX + padX, y: box.minY + padY),
            withAttributes: attrs
        )
        return box
    }

    /// Continuous scrub feedback: pill width is fixed to the live dimensions
    /// text; only the number is drawn, centered inside that frame.
    @discardableResult
    private func drawToleranceScrubPill(
        value: Int,
        dimensionText: String,
        near point: CGPoint,
        outlineColor: NSColor,
        fillColor: NSColor
    ) -> CGRect {
        // Width comes only from dimensions (e.g. "1231 × 813"); scrub value never resizes it.
        let box = pillFrame(for: dimensionText, near: point, centeredOnX: nil)
        fillPillBackground(box, outlineColor: outlineColor, fillColor: fillColor)

        let text = "\(value)" as NSString
        let attrs = MeasurementPillLayout.textAttributes
        let textSize = text.size(withAttributes: attrs)
        text.draw(
            at: CGPoint(
                x: box.midX - textSize.width / 2,
                y: box.minY + MeasurementPillLayout.padY
            ),
            withAttributes: attrs
        )
        return box
    }

    /// Selection size pill: dimensions (or a brief status override like "Copied").
    /// Actions live on the native right-click menu, not hover.
    @discardableResult
    private func drawSelectionSizePill(
        _ text: String,
        near point: CGPoint,
        centeredOnX centerX: CGFloat? = nil
    ) -> CGRect {
        let box = pillFrame(for: text, near: point, centeredOnX: centerX)
        fillPillBackground(box)

        if let override = snapshot?.selectionPillLabelOverride {
            let attrs = MeasurementPillLayout.roundedStatusAttributes
            let textSize = (override as NSString).size(withAttributes: attrs)
            (override as NSString).draw(
                at: CGPoint(
                    x: box.midX - textSize.width / 2,
                    y: box.minY + MeasurementPillLayout.padY
                ),
                withAttributes: attrs
            )
            return box
        }

        let attrs = MeasurementPillLayout.textAttributes
        (text as NSString).draw(
            at: CGPoint(x: box.minX + MeasurementPillLayout.padX, y: box.minY + MeasurementPillLayout.padY),
            withAttributes: attrs
        )
        return box
    }

    private func pillFrame(
        for text: String,
        near point: CGPoint,
        centeredOnX centerX: CGFloat?
    ) -> CGRect {
        MeasurementPillLayout.measurementPillFrame(
            for: text,
            near: point,
            centeredOnX: centerX,
            clampTo: bounds
        )
    }

    private func fillPillBackground(
        _ box: CGRect,
        outlineColor: NSColor = MeasurementPillLayout.outlineStroke,
        fillColor: NSColor = MeasurementPillLayout.baseFill
    ) {
        PillChrome.drawCapsule(in: box, fillColor: fillColor, outlineColor: outlineColor)
    }

    /// Warnings / info (e.g. screen recording permission) as a size-matching
    /// pill stacked just above the dimension pill, or near the cursor.
    private func drawStatusPill(_ message: String?, above sizePill: CGRect?, near cursor: CGPoint?) {
        guard let message else { return }
        let gap: CGFloat = 6
        if let sizePill {
            // View is not flipped: higher Y is above the size pill.
            _ = drawMeasurementPill(
                message,
                near: CGPoint(x: sizePill.midX, y: sizePill.maxY + gap),
                centeredOnX: sizePill.midX
            )
            return
        }
        if let cursor {
            _ = drawMeasurementPill(
                message,
                near: CGPoint(x: cursor.x + 14, y: cursor.y + 14)
            )
            return
        }
        // Fallback when the cursor isn't on this screen: still show the status.
        _ = drawMeasurementPill(
            message,
            near: CGPoint(x: bounds.midX, y: bounds.height * 0.12),
            centeredOnX: bounds.midX
        )
    }

}
