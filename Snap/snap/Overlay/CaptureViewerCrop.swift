//
//  CaptureViewerCrop.swift
//  snap
//
//  Crop maths. The crop is a rectangle in unit coordinates of the whole
//  image (origin bottom-left); the maths works in media points so aspect
//  ratios are true to the image whatever its shape.
//

import CoreGraphics

nonisolated enum CaptureViewerCropAspect: String, CaseIterable, Sendable {
    case free, original, square, widescreen

    var title: String {
        switch self {
        case .free: return "Free"
        case .original: return "Original"
        case .square: return "Square"
        case .widescreen: return "16:9"
        }
    }

    /// Width over height in media points, for an image of `mediaSize`.
    /// Widescreen turns portrait when the crop is taller than it is wide.
    func ratio(mediaSize: CGSize, current: CGRect) -> CGFloat? {
        switch self {
        case .free: return nil
        case .original: return mediaSize.width / max(1, mediaSize.height)
        case .square: return 1
        case .widescreen:
            let portrait = current.height * mediaSize.height > current.width * mediaSize.width
            return portrait ? 9.0 / 16.0 : 16.0 / 9.0
        }
    }
}

/// Which part of the crop a drag holds: -1, 0 or 1 per axis for the
/// minimum edge, neither, or the maximum edge. (0, 0) moves the whole crop.
nonisolated struct CaptureViewerCropHandle: Equatable, Sendable {
    var x: Int
    var y: Int

    var isCorner: Bool { x != 0 && y != 0 }
}

nonisolated enum CaptureViewerCropGeometry {
    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// The largest rectangle of `ratio` inside `rect`, centred on it.
    static func fitted(ratio: CGFloat, inside rect: CGRect, mediaSize: CGSize) -> CGRect {
        let points = toPoints(rect, mediaSize)
        var size = points.size
        if size.width / max(size.height, .ulpOfOne) > ratio {
            size.width = size.height * ratio
        } else {
            size.height = size.width / ratio
        }
        return toUnit(
            CGRect(x: points.midX - size.width / 2, y: points.midY - size.height / 2, width: size.width, height: size.height),
            mediaSize
        )
    }

    /// `rect` with `handle` dragged to `point` (unit coordinates), kept
    /// inside the image and at least `minimumSize` media points on each
    /// side. With a `ratio`, it keeps that shape: corners grow from the
    /// opposite corner and edges grow about the middle of their side.
    static func resized(
        _ rect: CGRect,
        handle: CaptureViewerCropHandle,
        to point: CGPoint,
        ratio: CGFloat?,
        minimumSize: CGFloat,
        mediaSize: CGSize
    ) -> CGRect {
        let original = toPoints(rect, mediaSize)
        let target = CGPoint(x: point.x * mediaSize.width, y: point.y * mediaSize.height)
        let bounds = CGRect(origin: .zero, size: mediaSize)
        if handle.isCorner {
            let anchor = CGPoint(
                x: handle.x > 0 ? original.minX : original.maxX,
                y: handle.y > 0 ? original.minY : original.maxY
            )
            return toUnit(corner(from: anchor, to: target, ratio: ratio, minimumSize: minimumSize, bounds: bounds), mediaSize)
        }
        var result = original
        if handle.x != 0 {
            let anchor = handle.x > 0 ? original.minX : original.maxX
            let limit = handle.x > 0 ? bounds.maxX - anchor : anchor
            var width = min(max(abs(target.x - anchor), minimumSize), limit)
            if let ratio {
                width = min(width, bounds.height * ratio)
                width = max(width, minimumSize * max(1, ratio))
                width = min(width, limit)
                let height = width / ratio
                result.origin.y = min(max(original.midY - height / 2, bounds.minY), bounds.maxY - height)
                result.size.height = height
            }
            result.origin.x = handle.x > 0 ? anchor : anchor - width
            result.size.width = width
        } else if handle.y != 0 {
            let anchor = handle.y > 0 ? original.minY : original.maxY
            let limit = handle.y > 0 ? bounds.maxY - anchor : anchor
            var height = min(max(abs(target.y - anchor), minimumSize), limit)
            if let ratio {
                height = min(height, bounds.width / ratio)
                height = max(height, minimumSize * max(1, 1 / ratio))
                height = min(height, limit)
                let width = height * ratio
                result.origin.x = min(max(original.midX - width / 2, bounds.minX), bounds.maxX - width)
                result.size.width = width
            }
            result.origin.y = handle.y > 0 ? anchor : anchor - height
            result.size.height = height
        }
        return toUnit(result, mediaSize)
    }

    /// A rectangle from `anchor` towards `target` (media points), in
    /// whichever direction the pointer went.
    static func corner(
        from anchor: CGPoint,
        to target: CGPoint,
        ratio: CGFloat?,
        minimumSize: CGFloat,
        bounds: CGRect
    ) -> CGRect {
        let directionX: CGFloat = target.x >= anchor.x ? 1 : -1
        let directionY: CGFloat = target.y >= anchor.y ? 1 : -1
        let availableWidth = directionX > 0 ? bounds.maxX - anchor.x : anchor.x - bounds.minX
        let availableHeight = directionY > 0 ? bounds.maxY - anchor.y : anchor.y - bounds.minY
        var width = abs(target.x - anchor.x)
        var height = abs(target.y - anchor.y)
        if let ratio {
            width = max(width, height * ratio)
            width = max(width, minimumSize * max(1, ratio))
            width = min(width, availableWidth, availableHeight * ratio)
            height = width / ratio
        } else {
            width = min(max(width, minimumSize), availableWidth)
            height = min(max(height, minimumSize), availableHeight)
        }
        return CGRect(
            x: directionX > 0 ? anchor.x : anchor.x - width,
            y: directionY > 0 ? anchor.y : anchor.y - height,
            width: width,
            height: height
        )
    }

    /// Where the whole image goes when its `shown` part fills `frame`.
    static func imageFrame(showing shown: CGRect, in frame: CGRect) -> CGRect {
        let width = frame.width / max(shown.width, .ulpOfOne)
        let height = frame.height / max(shown.height, .ulpOfOne)
        return CGRect(x: frame.minX - shown.minX * width, y: frame.minY - shown.minY * height, width: width, height: height)
    }

    static func interpolate(_ from: CGRect, _ to: CGRect, _ fraction: CGFloat) -> CGRect {
        CGRect(
            x: from.minX + (to.minX - from.minX) * fraction,
            y: from.minY + (to.minY - from.minY) * fraction,
            width: from.width + (to.width - from.width) * fraction,
            height: from.height + (to.height - from.height) * fraction
        )
    }

    /// `rect` moved by `delta` (unit), stopping at the image's edges.
    static func moved(_ rect: CGRect, by delta: CGPoint) -> CGRect {
        var result = rect
        result.origin.x = min(max(rect.minX + delta.x, 0), 1 - rect.width)
        result.origin.y = min(max(rect.minY + delta.y, 0), 1 - rect.height)
        return result
    }

    private static func toPoints(_ rect: CGRect, _ size: CGSize) -> CGRect {
        CGRect(x: rect.minX * size.width, y: rect.minY * size.height, width: rect.width * size.width, height: rect.height * size.height)
    }

    private static func toUnit(_ rect: CGRect, _ size: CGSize) -> CGRect {
        CGRect(
            x: rect.minX / max(1, size.width),
            y: rect.minY / max(1, size.height),
            width: rect.width / max(1, size.width),
            height: rect.height / max(1, size.height)
        )
    }
}
