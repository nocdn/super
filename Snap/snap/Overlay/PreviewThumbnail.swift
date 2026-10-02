//
//  PreviewThumbnail.swift
//  snap
//
//  What a corner preview draws for a capture far taller than the view it
//  came from (a full page): the top of it, the shape of that view, small.
//  The whole capture is still what the preview opens, saves and drags.
//

import CoreGraphics

nonisolated enum PreviewThumbnail {
    /// Widest the thumbnail is drawn at, in pixels (twice the widest preview).
    static let maximumPixelWidth = 640
    /// A page counts as long once it's this much taller than its view.
    static let longPageFactor: CGFloat = 1.5

    /// The top of `image` at the shape of `sourceFrame` (the view it was
    /// captured through), scaled down, or `nil` when it isn't a long page.
    static func topOfPage(_ image: CGImage, viewedThrough sourceFrame: CGRect) -> CGImage? {
        guard let crop = topCrop(imageSize: CGSize(width: image.width, height: image.height), viewSize: sourceFrame.size) else {
            return nil
        }
        // CGImage rows run top first, so the top of the page is y = 0.
        guard let top = image.cropping(to: crop) else { return nil }
        let width = min(maximumPixelWidth, Int(crop.width))
        let height = max(1, Int((CGFloat(width) * crop.height / crop.width).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(top, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Pixels at the top of an image this size to show, the view's shape,
    /// or `nil` when the image isn't much taller than the view.
    static func topCrop(imageSize: CGSize, viewSize: CGSize) -> CGRect? {
        guard imageSize.width > 0, imageSize.height > 0, viewSize.width > 0, viewSize.height > 0 else { return nil }
        let viewHeightInPixels = imageSize.width * viewSize.height / viewSize.width
        guard imageSize.height > viewHeightInPixels * longPageFactor else { return nil }
        return CGRect(x: 0, y: 0, width: imageSize.width, height: viewHeightInPixels.rounded())
    }
}
