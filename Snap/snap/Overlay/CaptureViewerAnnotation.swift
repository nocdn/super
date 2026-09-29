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
}

nonisolated enum CaptureViewerAnnotationGeometry {
    /// A line with round caps, or the same with a filled head at `end`. The
    /// shaft stops inside the head so its round cap never pokes past the tip.
    static func path(
        for style: CaptureViewerLineStyle,
        from start: CGPoint,
        to end: CGPoint,
        lineWidth: CGFloat
    ) -> CGPath {
        let path = CGMutablePath()
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return path }
        guard style == .arrow else {
            path.move(to: start)
            path.addLine(to: end)
            return path
        }
        let direction = CGPoint(x: dx / length, y: dy / length)
        let normal = CGPoint(x: -direction.y, y: direction.x)
        let headLength = min(length, max(lineWidth * 4, 10))
        let headHalfWidth = headLength * 0.55
        // The head is stroked with round joins too, so pull its tip back by
        // half the stroke to land exactly on `end`.
        let tip = CGPoint(
            x: end.x - direction.x * lineWidth / 2,
            y: end.y - direction.y * lineWidth / 2
        )
        let base = CGPoint(
            x: tip.x - direction.x * headLength,
            y: tip.y - direction.y * headLength
        )
        let shaftEnd = CGPoint(
            x: base.x + direction.x * headLength * 0.4,
            y: base.y + direction.y * headLength * 0.4
        )
        path.move(to: start)
        path.addLine(to: shaftEnd)
        path.move(to: tip)
        path.addLine(to: CGPoint(x: base.x + normal.x * headHalfWidth, y: base.y + normal.y * headHalfWidth))
        path.addLine(to: CGPoint(x: base.x - normal.x * headHalfWidth, y: base.y - normal.y * headHalfWidth))
        path.closeSubpath()
        return path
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
