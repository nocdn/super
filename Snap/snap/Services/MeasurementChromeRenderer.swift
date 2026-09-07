//
//  MeasurementChromeRenderer.swift
//  snap
//

import AppKit

nonisolated enum MeasurementChromeRenderer {
    static let heldColor = NSColor.systemOrange
    static let rayLineWidth = MeasurementRayStyle.lineWidth
    static let labelAttributes: [NSAttributedString.Key: Any] = [
        .font: SnapFonts.monospaced(ofSize: 11),
        .foregroundColor: NSColor.white,
    ]

    static func strokeLine(
        from start: CGPoint,
        to end: CGPoint,
        color: NSColor,
        lineWidth: CGFloat = 1
    ) {
        color.setStroke()
        let path = NSBezierPath()
        path.lineWidth = lineWidth
        path.move(to: start)
        path.line(to: end)
        path.stroke()
    }

    static func strokeHorizontalCap(
        at point: CGPoint,
        half: CGFloat,
        color: NSColor,
        lineWidth: CGFloat = 1
    ) {
        strokeLine(
            from: CGPoint(x: point.x - half, y: point.y),
            to: CGPoint(x: point.x + half, y: point.y),
            color: color,
            lineWidth: lineWidth
        )
    }

    static func strokeVerticalCap(
        at point: CGPoint,
        half: CGFloat,
        color: NSColor,
        lineWidth: CGFloat = 1
    ) {
        strokeLine(
            from: CGPoint(x: point.x, y: point.y - half),
            to: CGPoint(x: point.x, y: point.y + half),
            color: color,
            lineWidth: lineWidth
        )
    }

    static func drawSnapCross(
        cursor: CGPoint,
        box: CGRect,
        color: NSColor,
        lineWidth: CGFloat = rayLineWidth,
        drawCaps: Bool = true,
        horizontalProgress: CGFloat = 1,
        verticalProgress: CGFloat = 1
    ) {
        let horizontalProgress = min(1, max(0, horizontalProgress))
        let verticalProgress = min(1, max(0, verticalProgress))
        if horizontalProgress > 0.001 {
            strokeLine(
                from: CGPoint(x: box.minX, y: cursor.y),
                to: CGPoint(x: box.maxX, y: cursor.y),
                color: color.withAlphaComponent(color.alphaComponent * horizontalProgress),
                lineWidth: lineWidth
            )
        }
        if verticalProgress > 0.001 {
            strokeLine(
                from: CGPoint(x: cursor.x, y: box.minY),
                to: CGPoint(x: cursor.x, y: box.maxY),
                color: color.withAlphaComponent(color.alphaComponent * verticalProgress),
                lineWidth: lineWidth
            )
        }
        guard drawCaps else { return }
        drawSnapRayCaps(
            cursor: cursor,
            box: box,
            color: color,
            lineWidth: lineWidth,
            horizontalProgress: horizontalProgress,
            verticalProgress: verticalProgress
        )
    }

    static func drawSnapRayCaps(
        cursor: CGPoint,
        box: CGRect,
        color: NSColor,
        lineWidth: CGFloat = rayLineWidth,
        progress: CGFloat = 1,
        horizontalProgress: CGFloat = 1,
        verticalProgress: CGFloat = 1
    ) {
        let progress = min(1, max(0, progress))
        guard progress > 0.001 else { return }
        let horizontalProgress = min(1, max(0, horizontalProgress))
        let verticalProgress = min(1, max(0, verticalProgress))
        if verticalProgress > 0.001 {
            let cap = MeasurementRayStyle.capHalfLength * progress * verticalProgress
            strokeHorizontalCap(at: CGPoint(x: cursor.x, y: box.maxY), half: cap, color: color, lineWidth: lineWidth)
            strokeHorizontalCap(at: CGPoint(x: cursor.x, y: box.minY), half: cap, color: color, lineWidth: lineWidth)
        }
        if horizontalProgress > 0.001 {
            let cap = MeasurementRayStyle.capHalfLength * progress * horizontalProgress
            strokeVerticalCap(at: CGPoint(x: box.minX, y: cursor.y), half: cap, color: color, lineWidth: lineWidth)
            strokeVerticalCap(at: CGPoint(x: box.maxX, y: cursor.y), half: cap, color: color, lineWidth: lineWidth)
        }
    }

    static func drawLabel(_ text: String, in box: CGRect, color: NSColor) {
        let background = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
        NSColor.black.withAlphaComponent(0.78).setFill()
        background.fill()
        color.withAlphaComponent(0.9).setStroke()
        background.lineWidth = 1
        background.stroke()
        (text as NSString).draw(
            at: CGPoint(x: box.minX + 5, y: box.minY + 2.5),
            withAttributes: labelAttributes
        )
    }

    static func labelFrame(_ text: String, near point: CGPoint, clampTo frame: CGRect) -> CGRect {
        let size = (text as NSString).size(withAttributes: labelAttributes)
        return MeasurementPillLayout.clampPillFrame(
            CGRect(x: point.x, y: point.y, width: size.width + 10, height: size.height + 5),
            to: frame
        )
    }

    static func heldMeasurementPillFrame(
        _ measurement: HeldMeasurement,
        clampTo displayFrame: CGRect
    ) -> CGRect {
        switch measurement.kind {
        case .horizontal(let y, let x1, let x2, _):
            return labelFrame(
                measurement.label,
                near: CGPoint(x: (x1 + x2) / 2, y: y + 8),
                clampTo: displayFrame
            )
        case .vertical(let x, let y1, let y2, _):
            return labelFrame(
                measurement.label,
                near: CGPoint(x: x + 10, y: (y1 + y2) / 2),
                clampTo: displayFrame
            )
        case .box(let bounds):
            let cursor = CGPoint(x: bounds.rect.midX, y: bounds.rect.midY)
            return MeasurementPillLayout.measurementPillFrame(
                for: measurement.label,
                near: CGPoint(x: cursor.x + 14, y: cursor.y + 14),
                clampTo: displayFrame
            )
        case .pinnedSnap(let cursor, _, _):
            return MeasurementPillLayout.measurementPillFrame(
                for: measurement.label,
                near: CGPoint(x: cursor.x + 14, y: cursor.y + 14),
                clampTo: displayFrame
            )
        }
    }

    static func heldMeasurementIsVisible(
        _ measurement: HeldMeasurement,
        on displayFrame: CGRect,
        allowAcrossDisplays: Bool
    ) -> Bool {
        if case .pinnedSnap(let cursor, _, _) = measurement.kind {
            return displayFrame.contains(cursor)
        }
        let geometry: (anchor: CGPoint, footprint: CGRect)
        switch measurement.kind {
        case .horizontal(let y, let x1, let x2, _):
            geometry = (
                CGPoint(x: (x1 + x2) / 2, y: y),
                CGRect(x: min(x1, x2), y: y - 1, width: abs(x2 - x1), height: 2)
            )
        case .vertical(let x, let y1, let y2, _):
            geometry = (
                CGPoint(x: x, y: (y1 + y2) / 2),
                CGRect(x: x - 1, y: min(y1, y2), width: 2, height: abs(y2 - y1))
            )
        case .box(let bounds):
            geometry = (
                CGPoint(x: bounds.rect.midX, y: bounds.rect.midY),
                bounds.rect
            )
        case .pinnedSnap(let cursor, let bounds, _):
            geometry = (cursor, bounds.rect)
        }
        if allowAcrossDisplays {
            return geometry.footprint.intersects(displayFrame)
        }
        return displayFrame.contains(geometry.anchor)
    }
}
