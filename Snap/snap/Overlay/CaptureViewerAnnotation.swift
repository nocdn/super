//
//  CaptureViewerAnnotation.swift
//  snap
//
//  Markup drawn over a capture in the viewer. Points are stored in unit
//  coordinates of the media (0...1, origin bottom-left) and thickness in the
//  media's own points, so annotations stay attached to the same part of the
//  image, at the same relative weight, while the viewer zooms and resizes.
//

import CoreGraphics
import Foundation

nonisolated enum CaptureViewerLineStyle: String, CaseIterable, Sendable {
    case arrow
    case line

    var title: String {
        switch self {
        case .arrow: return "Arrow"
        case .line: return "Line"
        }
    }

    var symbolName: String {
        switch self {
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        }
    }

    /// Picks the Arrow tool in this style.
    var shortcut: String {
        switch self {
        case .arrow: return "A"
        case .line: return "L"
        }
    }
}

nonisolated enum CaptureViewerAnnotationColor: String, CaseIterable, Sendable {
    case red, orange, yellow, green, blue, purple, black, white

    var title: String { rawValue.capitalized }

    /// Fixed sRGB values, so markup looks the same in light and dark mode.
    var components: (red: CGFloat, green: CGFloat, blue: CGFloat) {
        switch self {
        case .red: return (1.00, 0.23, 0.19)
        case .orange: return (1.00, 0.58, 0.00)
        case .yellow: return (1.00, 0.80, 0.00)
        case .green: return (0.20, 0.78, 0.35)
        case .blue: return (0.00, 0.48, 1.00)
        case .purple: return (0.69, 0.32, 0.87)
        case .black: return (0.11, 0.11, 0.12)
        case .white: return (1.00, 1.00, 1.00)
        }
    }
}

nonisolated struct CaptureViewerAnnotation: Equatable, Sendable {
    var style: CaptureViewerLineStyle
    var color: CaptureViewerAnnotationColor
    /// Stroke width in media points.
    var thickness: CGFloat
    var start: CGPoint
    var end: CGPoint
    /// Arrow head size in media points; `nil` follows the thickness.
    var headLength: CGFloat? = nil
    var headHalfWidth: CGFloat? = nil

    var resolvedHead: (length: CGFloat, halfWidth: CGFloat) {
        let standard = CaptureViewerAnnotationGeometry.defaultHead(forThickness: thickness)
        return (headLength ?? standard.length, headHalfWidth ?? standard.halfWidth)
    }
}

nonisolated struct CaptureViewerArrowHead: Equatable, Sendable {
    var tip: CGPoint
    var base: CGPoint
    /// Base corner on the left of the arrow's direction; it carries the
    /// head's resize handle.
    var leadingCorner: CGPoint
    var trailingCorner: CGPoint
}

nonisolated enum CaptureViewerAnnotationGeometry {
    /// Head size for a new arrow, in media points.
    static func defaultHead(forThickness thickness: CGFloat) -> (length: CGFloat, halfWidth: CGFloat) {
        let length = max(thickness * 4, 10)
        return (length, length * 0.55)
    }

    /// The head's corners. It is stroked with round joins too, so the tip is
    /// pulled back by half the stroke to land exactly on `end`.
    static func arrowHead(
        from start: CGPoint,
        to end: CGPoint,
        lineWidth: CGFloat,
        length headLength: CGFloat,
        halfWidth: CGFloat
    ) -> CaptureViewerArrowHead? {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return nil }
        let direction = CGPoint(x: dx / length, y: dy / length)
        let normal = CGPoint(x: -direction.y, y: direction.x)
        let headLength = min(length, headLength)
        let tip = CGPoint(
            x: end.x - direction.x * lineWidth / 2,
            y: end.y - direction.y * lineWidth / 2
        )
        let base = CGPoint(x: tip.x - direction.x * headLength, y: tip.y - direction.y * headLength)
        return CaptureViewerArrowHead(
            tip: tip,
            base: base,
            leadingCorner: CGPoint(x: base.x + normal.x * halfWidth, y: base.y + normal.y * halfWidth),
            trailingCorner: CGPoint(x: base.x - normal.x * halfWidth, y: base.y - normal.y * halfWidth)
        )
    }

    /// A line with round caps, or the same with a filled head at `end`. The
    /// shaft stops inside the head so its round cap never pokes past the tip.
    static func path(
        for style: CaptureViewerLineStyle,
        from start: CGPoint,
        to end: CGPoint,
        lineWidth: CGFloat,
        headLength: CGFloat,
        headHalfWidth: CGFloat
    ) -> CGPath {
        let path = CGMutablePath()
        guard hypot(end.x - start.x, end.y - start.y) > 0 else { return path }
        guard style == .arrow,
              let head = arrowHead(
                  from: start,
                  to: end,
                  lineWidth: lineWidth,
                  length: headLength,
                  halfWidth: headHalfWidth
              ) else {
            path.move(to: start)
            path.addLine(to: end)
            return path
        }
        let shaftEnd = CGPoint(
            x: head.base.x + (head.tip.x - head.base.x) * 0.4,
            y: head.base.y + (head.tip.y - head.base.y) * 0.4
        )
        path.move(to: start)
        path.addLine(to: shaftEnd)
        path.move(to: head.tip)
        path.addLine(to: head.leadingCorner)
        path.addLine(to: head.trailingCorner)
        path.closeSubpath()
        return path
    }

    static func distance(from point: CGPoint, toSegmentFrom start: CGPoint, to end: CGPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(point.x - start.x, point.y - start.y) }
        let t = min(1, max(0, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
        return hypot(point.x - (start.x + t * dx), point.y - (start.y + t * dy))
    }

    /// Whether a straight segment crosses or lies inside `rect`.
    static func segment(from start: CGPoint, to end: CGPoint, intersects rect: CGRect) -> Bool {
        if rect.contains(start) || rect.contains(end) { return true }
        // Liang–Barsky: clip the segment's parameter range to the rectangle.
        let dx = end.x - start.x
        let dy = end.y - start.y
        var lower: CGFloat = 0
        var upper: CGFloat = 1
        for (p, q) in [
            (-dx, start.x - rect.minX), (dx, rect.maxX - start.x),
            (-dy, start.y - rect.minY), (dy, rect.maxY - start.y),
        ] {
            if p == 0 {
                if q < 0 { return false }
                continue
            }
            let t = q / p
            if p < 0 { lower = max(lower, t) } else { upper = min(upper, t) }
            if lower > upper { return false }
        }
        return true
    }

    /// Whether a filled triangle overlaps `rect` at all.
    static func triangle(_ corners: [CGPoint], intersects rect: CGRect) -> Bool {
        guard corners.count == 3 else { return false }
        for index in 0..<3 where segment(from: corners[index], to: corners[(index + 1) % 3], intersects: rect) {
            return true
        }
        let path = CGMutablePath()
        path.addLines(between: corners)
        path.closeSubpath()
        return path.contains(CGPoint(x: rect.midX, y: rect.midY))
    }

    /// Shift-drag: keeps the length but snaps the angle to 45° steps.
    static func snapped(_ end: CGPoint, from start: CGPoint) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return end }
        let step = CGFloat.pi / 4
        let angle = (atan2(dy, dx) / step).rounded() * step
        return CGPoint(x: start.x + cos(angle) * length, y: start.y + sin(angle) * length)
    }
}
