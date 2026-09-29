//
//  CaptureViewerZoom.swift
//  snap
//
//  Zoom and pan state for an image shown aspect-filled in a view. `focus` is
//  the point of the image, in unit coordinates, that sits at the view's
//  centre. Storing the focus rather than a point offset keeps the same part
//  of the image in view while the window resizes.
//

import CoreGraphics

nonisolated struct CaptureViewerZoom: Equatable, Sendable {
    static let maximumScale: CGFloat = 10

    private(set) var scale: CGFloat = 1
    private(set) var focus = CGPoint(x: 0.5, y: 0.5)

    var isZoomed: Bool { scale > 1.001 }

    /// Image frame inside a view with `bounds` (origin bottom-left).
    func imageFrame(in bounds: CGRect) -> CGRect {
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        return CGRect(
            x: bounds.midX - focus.x * size.width,
            y: bounds.midY - focus.y * size.height,
            width: size.width,
            height: size.height
        )
    }

    /// Zooms to `newScale`, keeping the image point under `anchor` still.
    mutating func zoom(to newScale: CGFloat, around anchor: CGPoint, in bounds: CGRect) {
        let frame = imageFrame(in: bounds)
        guard frame.width > 0, frame.height > 0 else { return }
        let newScale = min(max(newScale, 1), Self.maximumScale)
        let anchorInImage = CGPoint(
            x: (anchor.x - frame.minX) / frame.width,
            y: (anchor.y - frame.minY) / frame.height
        )
        scale = newScale
        focus = clamped(
            CGPoint(
                x: anchorInImage.x + (bounds.midX - anchor.x) / (bounds.width * newScale),
                y: anchorInImage.y + (bounds.midY - anchor.y) / (bounds.height * newScale)
            )
        )
    }

    /// Moves the image by `delta` points, never uncovering the view.
    mutating func pan(by delta: CGVector, in bounds: CGRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        focus = clamped(
            CGPoint(
                x: focus.x - delta.dx / (bounds.width * scale),
                y: focus.y - delta.dy / (bounds.height * scale)
            )
        )
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        let margin = 0.5 / scale
        return CGPoint(
            x: min(max(point.x, margin), 1 - margin),
            y: min(max(point.y, margin), 1 - margin)
        )
    }
}
