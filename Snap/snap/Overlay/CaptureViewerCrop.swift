//
//  CaptureViewerCrop.swift
//  snap
//
//  Crop maths. The crop is a rectangle in unit coordinates of the whole
//  image (origin bottom-left); the maths works in media points so aspect
//  ratios are true to the image whatever its shape.
//

import CoreGraphics
import Foundation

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

    var accessibilityTitle: String {
        switch self {
        case .widescreen: return "16:9 (Widescreen)"
        default: return title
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

/// The last crop applied in any viewer, so the next image can be cropped
/// the same way. Kept as a share of the image (it fits images of other
/// sizes in proportion), with its aspect setting. Survives relaunches.
nonisolated struct CaptureViewerLastCrop: Equatable, Sendable {
    var rect: CGRect
    var aspect: CaptureViewerCropAspect

    private static let rectKey = "snap.viewer.crop.last.rect"
    private static let aspectKey = "snap.viewer.crop.last.aspect"

    static func load(from defaults: UserDefaults = .standard) -> CaptureViewerLastCrop? {
        guard let values = defaults.array(forKey: rectKey) as? [Double], values.count == 4 else { return nil }
        let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        guard rect.width > 0, rect.height > 0, CaptureViewerCropGeometry.full.insetBy(dx: -0.000_1, dy: -0.000_1).contains(rect) else {
            return nil
        }
        let aspect = defaults.string(forKey: aspectKey).flatMap(CaptureViewerCropAspect.init) ?? .free
        return CaptureViewerLastCrop(rect: rect, aspect: aspect)
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set([rect.minX, rect.minY, rect.width, rect.height].map(Double.init), forKey: Self.rectKey)
        defaults.set(aspect.rawValue, forKey: Self.aspectKey)
    }

    /// The aspect to pick with it on an image of `mediaSize`: its own, if
    /// the crop still has that shape there, else free.
    func aspect(onMediaOfSize mediaSize: CGSize) -> CaptureViewerCropAspect {
        guard let ratio = aspect.ratio(mediaSize: mediaSize, current: rect) else { return .free }
        let shape = rect.width * mediaSize.width / max(.ulpOfOne, rect.height * mediaSize.height)
        return abs(shape / ratio - 1) < 0.01 ? aspect : .free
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

    /// ⇧ on a handle: `rect` resized about its centre, so the opposite side
    /// moves by as much (unit coordinates in and out), kept inside the
    /// image, at least `minimumSize` media points, and in `ratio` if set.
    static func resizedSymmetrically(
        _ rect: CGRect,
        handle: CaptureViewerCropHandle,
        to point: CGPoint,
        ratio: CGFloat?,
        minimumSize: CGFloat,
        mediaSize: CGSize
    ) -> CGRect {
        let original = toPoints(rect, mediaSize)
        return toUnit(centered(
            at: CGPoint(x: original.midX, y: original.midY),
            reaching: CGPoint(x: point.x * mediaSize.width, y: point.y * mediaSize.height),
            axes: (handle.x != 0, handle.y != 0),
            size: original.size,
            ratio: ratio,
            minimumSize: minimumSize,
            bounds: CGRect(origin: .zero, size: mediaSize)
        ), mediaSize)
    }

    /// A rectangle centred on `center` reaching `target` on the given
    /// axes (the others keep `size`), in media points, kept inside `bounds`.
    static func centered(
        at center: CGPoint,
        reaching target: CGPoint,
        axes: (x: Bool, y: Bool),
        size: CGSize,
        ratio: CGFloat?,
        minimumSize: CGFloat,
        bounds: CGRect
    ) -> CGRect {
        let room = CGSize(
            width: min(center.x - bounds.minX, bounds.maxX - center.x),
            height: min(center.y - bounds.minY, bounds.maxY - center.y)
        )
        let minimum = minimumSize / 2
        var halfWidth = axes.x ? abs(target.x - center.x) : size.width / 2
        var halfHeight = axes.y ? abs(target.y - center.y) : size.height / 2
        if let ratio {
            if axes.x, axes.y {
                halfWidth = max(halfWidth, halfHeight * ratio)
            } else if axes.y {
                halfWidth = halfHeight * ratio
            }
            halfWidth = max(halfWidth, minimum * max(1, ratio))
            halfWidth = min(halfWidth, room.width, room.height * ratio)
            halfHeight = halfWidth / ratio
        } else {
            halfWidth = min(max(halfWidth, minimum), room.width)
            halfHeight = min(max(halfHeight, minimum), room.height)
        }
        return CGRect(x: center.x - halfWidth, y: center.y - halfHeight, width: halfWidth * 2, height: halfHeight * 2)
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

    /// ⌥ held while cropping, as in measure mode (the same expansion): the
    /// pointer's move across grows (or shrinks) its half-width, up and down
    /// its half-height, about `center`, never below `minimumHalf` nor past
    /// the image's edges (unit sizes). A set shape holds, led by the width.
    static func expanded(
        center: CGPoint,
        baseHalf: CGSize,
        by delta: CGSize,
        minimumHalf: CGSize,
        ratio: CGFloat?,
        mediaSize: CGSize
    ) -> CGRect {
        let limit = CGSize(width: min(center.x, 1 - center.x), height: min(center.y, 1 - center.y))
        var half = SymmetricExpansion.halfSize(base: baseHalf, delta: delta, minimum: minimumHalf)
        half = CGSize(width: min(half.width, limit.width), height: min(half.height, limit.height))
        if let ratio, ratio > 0, mediaSize.width > 0, mediaSize.height > 0 {
            // Width over height in unit terms.
            let unitRatio = ratio * mediaSize.height / mediaSize.width
            half.width = min(half.width, limit.height * unitRatio)
            half.height = half.width / unitRatio
        }
        return CGRect(x: center.x - half.width, y: center.y - half.height, width: half.width * 2, height: half.height * 2)
    }

    /// `delta` kept to one way, once it has gone `distance` (else none).
    /// `axis` is the way already picked, if any: true across, false up/down.
    static func axisLocked(_ delta: CGPoint, axis: Bool?, distance: CGFloat) -> (delta: CGPoint, axis: Bool?) {
        var axis = axis
        if axis == nil, hypot(delta.x, delta.y) >= distance {
            axis = abs(delta.x) >= abs(delta.y)
        }
        switch axis {
        case true?: return (CGPoint(x: delta.x, y: 0), axis)
        case false?: return (CGPoint(x: 0, y: delta.y), axis)
        case nil: return (.zero, nil)
        }
    }

    /// `rect` with its middle on the image's along each axis it's within
    /// `reach` (unit) of it, and which axes snapped.
    static func snappedToMiddle(_ rect: CGRect, reach: CGSize, axes: (x: Bool, y: Bool)) -> (rect: CGRect, x: Bool, y: Bool) {
        var result = rect
        let x = axes.x && abs(rect.midX - 0.5) <= reach.width
        let y = axes.y && abs(rect.midY - 0.5) <= reach.height
        if x { result.origin.x = 0.5 - rect.width / 2 }
        if y { result.origin.y = 0.5 - rect.height / 2 }
        return (result, x, y)
    }

    /// Whether two unit rects have the same shape (on any image).
    static func hasSameShape(_ a: CGRect, _ b: CGRect) -> Bool {
        guard a.height > 0, b.height > 0 else { return a.size == b.size }
        return abs((a.width / a.height) / max(.ulpOfOne, b.width / b.height) - 1) < 0.001
    }

    /// `rect` in the shape of `model` (unit rects), about its middle and
    /// about as big, kept inside the image.
    static func reshaped(_ rect: CGRect, like model: CGRect) -> CGRect {
        guard model.width > 0, model.height > 0, !hasSameShape(rect, model) else { return rect }
        let ratio = model.width / model.height
        var height = (rect.width * rect.height / ratio).squareRoot()
        var width = height * ratio
        let fit = min(1, 1 / max(width, .ulpOfOne), 1 / max(height, .ulpOfOne))
        width *= fit
        height *= fit
        return inside(CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
    }

    /// The smallest rect in the shape of `model` holding `rect` (unit
    /// rects), about its middle, as far as the image allows.
    static func containing(_ rect: CGRect, like model: CGRect) -> CGRect {
        guard model.width > 0, model.height > 0, rect.height > 0 else { return rect }
        let ratio = model.width / model.height
        var width = max(rect.width, rect.height * ratio)
        var height = width / ratio
        let fit = min(1, 1 / width, 1 / height)
        width *= fit
        height *= fit
        return inside(CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
    }

    /// `rect` moved (no bigger than the image) to lie inside it.
    private static func inside(_ rect: CGRect) -> CGRect {
        var result = rect
        result.size.width = min(result.width, 1)
        result.size.height = min(result.height, 1)
        result.origin.x = min(max(result.minX, 0), 1 - result.width)
        result.origin.y = min(max(result.minY, 0), 1 - result.height)
        return result
    }

    /// The pixels of a `width` × `height` image (origin top-left) inside
    /// the unit `rect` (origin bottom-left).
    static func pixelRect(of rect: CGRect, width: Int, height: Int) -> CGRect {
        let size = CGSize(width: width, height: height)
        return CGRect(
            x: rect.minX * size.width,
            y: (1 - rect.maxY) * size.height,
            width: rect.width * size.width,
            height: rect.height * size.height
        ).integral.intersection(CGRect(origin: .zero, size: size))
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
