//
//  VerticalImageStitcher.swift
//  snap
//
//  Vertically stitches overlapping page screenshots into one tall image.
//  Overlap is recovered by comparing the bottom of the previous strip with the
//  top of the next strip (row MAD on a column-subsampled BGRA bitmap).
//

import CoreGraphics
import Foundation

enum VerticalImageStitcher {
    /// Maximum vertical search window for overlap, in pixels.
    private static let absoluteMaxOverlap = 900
    /// Reject matches whose mean absolute channel error exceeds this (0…255).
    private static let maxAcceptableMeanError: Double = 18
    /// Fallback overlap when matching fails (assumes ~75% scroll step).
    private static let fallbackOverlapFraction = 0.28
    /// Subsample columns for speed.
    private static let columnStride = 6
    /// Subsample rows when scoring.
    private static let rowStride = 2

    // MARK: - Public

    /// Stitches top→bottom strips that share a vertical overlap.
    /// - Parameter maxHeight: Hard cap on output height (pixels).
    static func stitch(
        _ images: [CGImage],
        maxHeight: Int = 20_000
    ) -> CGImage? {
        guard let first = images.first else { return nil }
        if images.count == 1 { return first }

        var width = first.width
        var segments: [(image: CGImage, skipTop: Int)] = [(first, 0)]
        var totalHeight = first.height

        for index in 1..<images.count {
            let next = images[index]
            width = min(width, next.width)
            let previous = images[index - 1]
            let skipTop = overlapRows(previous: previous, next: next)
            let newRows = next.height - skipTop
            guard newRows > 0 else { continue }

            if totalHeight + newRows > maxHeight {
                let remaining = maxHeight - totalHeight
                if remaining <= 0 { break }
                // Crop next so we only take what fits.
                if let cropped = next.cropping(
                    to: CGRect(x: 0, y: skipTop, width: width, height: remaining)
                ) {
                    segments.append((cropped, 0))
                    totalHeight += remaining
                }
                break
            }

            segments.append((next, skipTop))
            totalHeight += newRows
        }

        guard totalHeight > 0, width > 0 else { return nil }
        return compose(segments: segments, width: width, totalHeight: totalHeight)
    }

    /// True when two same-size images look essentially identical (end-of-scroll stop).
    static func nearlyIdentical(_ a: CGImage, _ b: CGImage) -> Bool {
        guard a.width == b.width, a.height == b.height, a.width > 0, a.height > 0 else {
            return false
        }
        guard let ba = Bitmap(cgImage: a), let bb = Bitmap(cgImage: b) else {
            return false
        }
        let error = meanAbsoluteError(
            left: ba,
            leftY: 0,
            right: bb,
            rightY: 0,
            rows: ba.height,
            width: ba.width
        )
        return error < 3.5
    }

    // MARK: - Overlap

    /// Rows at the top of `next` that already appear at the bottom of `previous`.
    static func overlapRows(previous: CGImage, next: CGImage) -> Int {
        guard let prev = Bitmap(cgImage: previous),
              let nxt = Bitmap(cgImage: next) else {
            return Int(Double(next.height) * fallbackOverlapFraction)
        }

        let maxOverlap = min(
            absoluteMaxOverlap,
            prev.height - 4,
            nxt.height - 4,
            Int(Double(min(prev.height, nxt.height)) * 0.55)
        )
        let minOverlap = min(20, maxOverlap)
        guard maxOverlap >= minOverlap else {
            return Int(Double(next.height) * fallbackOverlapFraction)
        }

        var bestH = Int(Double(nxt.height) * fallbackOverlapFraction)
        bestH = min(max(bestH, minOverlap), maxOverlap)
        var bestError = Double.greatestFiniteMagnitude

        // Prefer larger overlaps when scores are close (more shared content).
        var h = maxOverlap
        while h >= minOverlap {
            let error = meanAbsoluteError(
                left: prev,
                leftY: prev.height - h,
                right: nxt,
                rightY: 0,
                rows: h,
                width: min(prev.width, nxt.width)
            )
            // Slight preference for larger h when errors are similar.
            let adjusted = error - Double(h) * 0.001
            if adjusted < bestError {
                bestError = adjusted
                bestH = h
            }
            h -= 3
        }

        if bestError > maxAcceptableMeanError {
            SnapLog.debug(
                .capture,
                "stitch: weak overlap match error=\(String(format: "%.1f", bestError)) "
                    + "— using fallback"
            )
            return Int(Double(nxt.height) * fallbackOverlapFraction)
        }

        SnapLog.debug(
            .capture,
            "stitch: overlap=\(bestH)px error=\(String(format: "%.2f", bestError))"
        )
        return bestH
    }

    // MARK: - Compose

    private static func compose(
        segments: [(image: CGImage, skipTop: Int)],
        width: Int,
        totalHeight: Int
    ) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        // CGContext origin is bottom-left; draw top strip at the top of the canvas.
        var yFromTop = 0
        for (image, skipTop) in segments {
            let drawHeight = image.height - skipTop
            guard drawHeight > 0 else { continue }
            let drawWidth = min(width, image.width)
            let src = CGRect(x: 0, y: skipTop, width: drawWidth, height: drawHeight)
            guard let piece = image.cropping(to: src) else { continue }
            // Convert top-origin placement to bottom-origin CGContext coords.
            let destY = totalHeight - yFromTop - drawHeight
            context.draw(
                piece,
                in: CGRect(x: 0, y: destY, width: drawWidth, height: drawHeight)
            )
            yFromTop += drawHeight
        }

        return context.makeImage()
    }

    // MARK: - Bitmap scoring

    private struct Bitmap {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let data: Data

        init?(cgImage: CGImage) {
            let w = cgImage.width
            let h = cgImage.height
            let bpr = w * 4
            var buffer = Data(count: bpr * h)
            let filled = buffer.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                guard let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: bpr,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                        | CGBitmapInfo.byteOrder32Little.rawValue
                ) else {
                    return false
                }
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard filled else { return nil }
            width = w
            height = h
            bytesPerRow = bpr
            data = buffer
        }

        func sample(x: Int, y: Int) -> (UInt8, UInt8, UInt8) {
            let safeX = min(max(0, x), width - 1)
            let safeY = min(max(0, y), height - 1)
            let offset = safeY * bytesPerRow + safeX * 4
            // BGRA (byteOrder32Little + premultipliedFirst)
            let b = data[offset]
            let g = data[offset + 1]
            let r = data[offset + 2]
            return (r, g, b)
        }
    }

    private static func meanAbsoluteError(
        left: Bitmap,
        leftY: Int,
        right: Bitmap,
        rightY: Int,
        rows: Int,
        width: Int
    ) -> Double {
        guard rows > 0, width > 0 else { return Double.greatestFiniteMagnitude }
        var sum = 0.0
        var count = 0.0
        var row = 0
        while row < rows {
            let ly = leftY + row
            let ry = rightY + row
            var x = 0
            while x < width {
                let (lr, lg, lb) = left.sample(x: x, y: ly)
                let (rr, rg, rb) = right.sample(x: x, y: ry)
                sum += Double(abs(Int(lr) - Int(rr)))
                sum += Double(abs(Int(lg) - Int(rg)))
                sum += Double(abs(Int(lb) - Int(rb)))
                count += 3
                x += columnStride
            }
            row += rowStride
        }
        guard count > 0 else { return Double.greatestFiniteMagnitude }
        return sum / count
    }
}
