//
//  CropEdgeDetection.swift
//  snap
//
//  Measure mode's tightening for the capture viewer's Measure crop: a
//  drawn crop closes in around the edges inside it, found the same way a
//  measure-mode selection finds them, on the photo's own pixels.
//

import CoreGraphics
import Foundation

actor CropEdgeDetection {
    static let shared = CropEdgeDetection()

    /// The photo last measured, kept ready for the next crop on it.
    private var cached: (image: CGImage, buffer: PixelBuffer)?

    /// `unitRect` (y up, as a share of the image) tightened around the
    /// edges inside it, or `nil` if there are none.
    func shrinkWrap(_ unitRect: CGRect, in image: CGImage, tolerance: MeasurementTolerance) -> CGRect? {
        let size = CGSize(width: image.width, height: image.height)
        guard size.width > 0, size.height > 0 else { return nil }
        let buffer: PixelBuffer
        if let cached, cached.image === image {
            buffer = cached.buffer
        } else {
            // One point a pixel, with the image's bottom-left at the origin.
            guard let made = PixelBuffer(
                cgImage: image,
                scale: 1,
                globalOrigin: .zero,
                displayBounds: CGRect(origin: .zero, size: size),
                displayID: 0
            ) else { return nil }
            buffer = made
            cached = (image, made)
        }
        let selection = CGRect(
            x: unitRect.minX * size.width,
            y: unitRect.minY * size.height,
            width: unitRect.width * size.width,
            height: unitRect.height * size.height
        )
        guard let wrapped = EdgeDetector.shrinkWrap(selectionGlobal: selection, in: buffer, tolerance: tolerance) else {
            return nil
        }
        return CGRect(
            x: wrapped.rect.minX / size.width,
            y: wrapped.rect.minY / size.height,
            width: wrapped.rect.width / size.width,
            height: wrapped.rect.height / size.height
        )
    }
}
