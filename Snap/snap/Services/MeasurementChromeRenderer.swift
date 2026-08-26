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
        drawCaps: Bool = true
    ) {
        strokeLine(
            from: CGPoint(x: box.minX, y: cursor.y),
            to: CGPoint(x: box.maxX, y: cursor.y),
            color: color,
            lineWidth: lineWidth
        )
        strokeLine(
            from: CGPoint(x: cursor.x, y: box.minY),
            to: CGPoint(x: cursor.x, y: box.maxY),
            color: color,
            lineWidth: lineWidth
        )
        guard drawCaps else { return }
        drawSnapRayCaps(
            cursor: cursor,
            box: box,
            color: color,
            lineWidth: lineWidth
        )
    }

    static func drawSnapRayCaps(
        cursor: CGPoint,
        box: CGRect,
        color: NSColor,
        lineWidth: CGFloat = rayLineWidth,
        progress: CGFloat = 1
    ) {
        let progress = min(1, max(0, progress))
        guard progress > 0.001 else { return }
        let cap = MeasurementRayStyle.capHalfLength * progress
        strokeHorizontalCap(at: CGPoint(x: cursor.x, y: box.maxY), half: cap, color: color, lineWidth: lineWidth)
        strokeHorizontalCap(at: CGPoint(x: cursor.x, y: box.minY), half: cap, color: color, lineWidth: lineWidth)
        strokeVerticalCap(at: CGPoint(x: box.minX, y: cursor.y), half: cap, color: color, lineWidth: lineWidth)
        strokeVerticalCap(at: CGPoint(x: box.maxX, y: cursor.y), half: cap, color: color, lineWidth: lineWidth)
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
}
