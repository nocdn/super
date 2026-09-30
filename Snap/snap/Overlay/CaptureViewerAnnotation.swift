//
//  CaptureViewerAnnotation.swift
//  snap
//
//  Markup drawn over a capture in the viewer: arrows, lines, rectangles,
//  ovals, text, drawings and highlighter strokes. Points are stored in unit coordinates of the media
//  (0...1, origin bottom-left) and sizes in the media's own points, so
//  markup stays attached to the same part of the image, at the same
//  relative weight, while the viewer zooms and resizes.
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

nonisolated enum CaptureViewerShapeKind: String, CaseIterable, Sendable {
    case rectangle
    case roundedRectangle
    case oval
    case triangle

    init?(_ kind: CaptureViewerAnnotationKind) {
        switch kind {
        case .rectangle: self = .rectangle
        case .roundedRectangle: self = .roundedRectangle
        case .oval: self = .oval
        case .triangle: self = .triangle
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .rectangle: return "Rectangle"
        case .roundedRectangle: return "Rounded Rectangle"
        case .oval: return "Oval"
        case .triangle: return "Triangle"
        }
    }

    var symbolName: String {
        switch self {
        case .rectangle: return "rectangle"
        case .roundedRectangle: return "app"
        case .oval: return "circle"
        case .triangle: return "triangle"
        }
    }

    /// Picks the Shape tool in this kind. Only the two most common have one.
    var shortcut: String? {
        switch self {
        case .rectangle: return "R"
        case .oval: return "O"
        case .roundedRectangle, .triangle: return nil
        }
    }
}

nonisolated enum CaptureViewerAnnotationKind: String, Sendable {
    case arrow, line, rectangle, roundedRectangle, oval, triangle, text, freehand, highlight

    init(_ style: CaptureViewerLineStyle) {
        self = style == .arrow ? .arrow : .line
    }

    init(_ shape: CaptureViewerShapeKind) {
        switch shape {
        case .rectangle: self = .rectangle
        case .roundedRectangle: self = .roundedRectangle
        case .oval: self = .oval
        case .triangle: self = .triangle
        }
    }

    var title: String {
        switch self {
        case .arrow: return "Arrow"
        case .line: return "Line"
        case .text: return "Text"
        case .freehand: return "Drawing"
        case .highlight: return "Highlight"
        default: return CaptureViewerShapeKind(self)?.title ?? "Shape"
        }
    }

    var isStroke: Bool { self == .arrow || self == .line }
    var isShape: Bool { CaptureViewerShapeKind(self) != nil }
    /// Drawn by hand: a pen drawing or a highlighter stroke, points in a box.
    var isFreehand: Bool { self == .freehand || self == .highlight }

    /// Its icon, on the timeline.
    var symbolName: String {
        switch self {
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .text: return "character.cursor.ibeam"
        case .freehand: return "scribble.variable"
        case .highlight: return "highlighter"
        default: return CaptureViewerShapeKind(self)?.symbolName ?? "square.on.circle"
        }
    }
    var lineStyle: CaptureViewerLineStyle { self == .arrow ? .arrow : .line }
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

/// One piece of markup. Strokes run from `start` to `end`; shapes fill the
/// box with those two opposite corners; text hangs from `start` as its
/// top-left corner.
nonisolated struct CaptureViewerAnnotation: Equatable, Sendable {
    var kind: CaptureViewerAnnotationKind
    var color: CaptureViewerAnnotationColor
    /// Stroke width in media points (strokes and shape outlines).
    var thickness: CGFloat
    var start: CGPoint
    var end: CGPoint
    /// Arrow head size in media points; `nil` follows the thickness.
    var headLength: CGFloat? = nil
    var headHalfWidth: CGFloat? = nil
    /// Shapes only.
    var isFilled = false
    /// Text only; `fontSize` is in media points.
    var text = ""
    var fontSize: CGFloat = 20
    var isBold = false
    /// Text only: when set, the text sits in a rounded rectangle of this colour.
    var textBackground: CaptureViewerAnnotationColor? = nil
    /// Shapes, text and drawings turn about their centre; radians, anticlockwise.
    var rotation: CGFloat = 0
    /// Drawings and highlights only: the stroke's points in unit
    /// coordinates of the box from `start` to `end`, so moving, resizing
    /// and rotating it work like a shape's.
    var points: [CGPoint] = []
    /// On a video: when it shows, and how it moves. `nil` on photos.
    var timing: CaptureViewerMarkupTiming? = nil
    /// How opaque it shows right now (fading in or out on a video).
    var opacity: CGFloat = 1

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

    /// Box with `start` and `end` as opposite corners.
    static func box(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }

    /// Outline of a shape filling `box`. The triangle points up.
    static func shapePath(_ kind: CaptureViewerAnnotationKind, in box: CGRect) -> CGPath {
        switch kind {
        case .oval:
            return CGPath(ellipseIn: box, transform: nil)
        case .roundedRectangle:
            let radius = min(box.width, box.height) * 0.2
            return CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case .triangle:
            let path = CGMutablePath()
            path.addLines(between: [
                CGPoint(x: box.minX, y: box.minY),
                CGPoint(x: box.maxX, y: box.minY),
                CGPoint(x: box.midX, y: box.maxY),
            ])
            path.closeSubpath()
            return path
        default:
            return CGPath(rect: box, transform: nil)
        }
    }

    /// A drawing's box and its points inside it, from points in any space.
    /// A flat stroke keeps a zero-size side, with its points on its edge.
    static func freehandBox(for points: [CGPoint]) -> (box: CGRect, local: [CGPoint]) {
        guard let first = points.first else { return (.zero, []) }
        var box = CGRect(origin: first, size: .zero)
        for point in points.dropFirst() {
            box = box.union(CGRect(origin: point, size: .zero))
        }
        let local = points.map { point in
            CGPoint(
                x: box.width > 0 ? (point.x - box.minX) / box.width : 0.5,
                y: box.height > 0 ? (point.y - box.minY) / box.height : 0.5
            )
        }
        return (box, local)
    }

    /// A smooth path through `points`: straight to the first midpoint, then
    /// curves through each midpoint with the points as controls.
    static func smoothPath(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else {
            path.addLine(to: points.count == 2 ? points[1] : first)
            return path
        }
        for index in 1..<(points.count - 1) {
            let control = points[index]
            let next = points[index + 1]
            path.addQuadCurve(
                to: CGPoint(x: (control.x + next.x) / 2, y: (control.y + next.y) / 2),
                control: control
            )
        }
        path.addLine(to: points[points.count - 1])
        return path
    }

    /// Rotation lands on the nearest 45° when within `threshold` of it, so
    /// straight and diagonal angles are easy to hit; `step` forces a grid.
    static func snappedRotation(_ angle: CGFloat, step: CGFloat? = nil, threshold: CGFloat = .pi / 45) -> CGFloat {
        if let step {
            return (angle / step).rounded() * step
        }
        let quarter = CGFloat.pi / 4
        let nearest = (angle / quarter).rounded() * quarter
        return abs(angle - nearest) <= threshold ? nearest : angle
    }

    /// Shift-drag for shapes: the corner that makes a square box, keeping the
    /// drag's direction and its longer side.
    static func squared(_ end: CGPoint, from start: CGPoint) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let side = max(abs(dx), abs(dy))
        return CGPoint(x: start.x + (dx < 0 ? -side : side), y: start.y + (dy < 0 ? -side : side))
    }

    static func rotate(_ point: CGPoint, around center: CGPoint, by angle: CGFloat) -> CGPoint {
        let dx = point.x - center.x
        let dy = point.y - center.y
        return CGPoint(
            x: center.x + dx * cos(angle) - dy * sin(angle),
            y: center.y + dx * sin(angle) + dy * cos(angle)
        )
    }

    /// Corners of `box` turned about its centre, anticlockwise from bottom-left.
    static func rotatedCorners(of box: CGRect, by angle: CGFloat) -> [CGPoint] {
        let center = CGPoint(x: box.midX, y: box.midY)
        return [
            CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
            CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY),
        ].map { rotate($0, around: center, by: angle) }
    }

    /// Whether a closed polygon's outline or inside touches `rect`.
    static func polygon(_ points: [CGPoint], intersects rect: CGRect) -> Bool {
        guard points.count > 1 else { return false }
        for index in points.indices where segment(
            from: points[index],
            to: points[(index + 1) % points.count],
            intersects: rect
        ) {
            return true
        }
        let path = CGMutablePath()
        path.addLines(between: points)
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
