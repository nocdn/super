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

nonisolated enum VerticalImageStitcher {
    /// Maximum vertical search window for overlap, in pixels.
    private static let absoluteMaxOverlap = 900
    /// Reject matches whose mean absolute channel error exceeds this (0…255).
    private static let maxAcceptableMeanError: Double = 18
    /// Fallback overlap when matching fails (assumes ~75% scroll step).
    private static let fallbackOverlapFraction = 0.28
    /// Sampling for the final score: every 6th column, every 2nd row.
    private static let fine = Stride(columns: 6, rows: 2)
    /// A quick first look at every candidate overlap.
    private static let coarse = Stride(columns: 12, rows: 8)
    /// Candidates from the quick look that get the full score.
    private static let refinedCandidates = 4

    private struct Stride {
        let columns: Int
        let rows: Int
    }

    // MARK: - Public

    /// Stitches top→bottom strips in the background, keeping the main
    /// thread free (a long page is millions of comparisons).
    static func stitchInBackground(_ images: [CGImage], maxHeight: Int = 20_000) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            stitch(images, maxHeight: maxHeight)
        }.value
    }

    /// `nearlyIdentical`, in the background.
    static func nearlyIdenticalInBackground(_ a: CGImage, _ b: CGImage) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            nearlyIdentical(a, b)
        }.value
    }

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
        // Each strip is read once, then compared with the one after.
        var previousBitmap = Bitmap(cgImage: first)

        for index in 1..<images.count {
            let next = images[index]
            width = min(width, next.width)
            let nextBitmap = Bitmap(cgImage: next)
            let skipTop: Int
            if let previousBitmap, let nextBitmap {
                skipTop = overlapRows(previous: previousBitmap, next: nextBitmap)
            } else {
                skipTop = Int(Double(next.height) * fallbackOverlapFraction)
            }
            previousBitmap = nextBitmap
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
            width: ba.width,
            stride: fine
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
        return overlapRows(previous: prev, next: nxt)
    }

    private static func overlapRows(previous prev: Bitmap, next nxt: Bitmap) -> Int {
        let maxOverlap = min(
            absoluteMaxOverlap,
            prev.height - 4,
            nxt.height - 4,
            Int(Double(min(prev.height, nxt.height)) * 0.55)
        )
        let minOverlap = min(20, maxOverlap)
        guard maxOverlap >= minOverlap else {
            return Int(Double(nxt.height) * fallbackOverlapFraction)
        }
        let width = min(prev.width, nxt.width)
        func score(_ h: Int, _ stride: Stride) -> Double {
            let error = meanAbsoluteError(
                left: prev,
                leftY: prev.height - h,
                right: nxt,
                rightY: 0,
                rows: h,
                width: width,
                stride: stride
            )
            // Slight preference for larger h when errors are similar.
            return error - Double(h) * 0.001
        }

        // A quick look at every third candidate, then the full score for
        // the closest few and the rows either side of them.
        var candidates: [(h: Int, error: Double)] = []
        var h = maxOverlap
        while h >= minOverlap {
            candidates.append((h, score(h, coarse)))
            h -= 3
        }
        candidates.sort { $0.error < $1.error }
        var bestH = min(max(Int(Double(nxt.height) * fallbackOverlapFraction), minOverlap), maxOverlap)
        var bestError = Double.greatestFiniteMagnitude
        var scored = Set<Int>()
        for candidate in candidates.prefix(refinedCandidates) {
            for h in max(minOverlap, candidate.h - 2)...min(maxOverlap, candidate.h + 2) where scored.insert(h).inserted {
                let error = score(h, fine)
                if error < bestError || (error == bestError && h > bestH) {
                    bestError = error
                    bestH = h
                }
            }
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

    /// BGRA bytes, top row first.
    private struct Bitmap {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let bytes: [UInt8]

        init?(cgImage: CGImage) {
            let w = cgImage.width
            let h = cgImage.height
            guard w > 0, h > 0 else { return nil }
            let bpr = w * 4
            var buffer = [UInt8](repeating: 0, count: bpr * h)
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
            bytes = buffer
        }
    }

    /// Mean absolute difference of the colour channels over `rows` rows,
    /// sampled at `stride`, reading the pixels directly.
    private static func meanAbsoluteError(
        left: Bitmap,
        leftY: Int,
        right: Bitmap,
        rightY: Int,
        rows: Int,
        width: Int,
        stride: Stride
    ) -> Double {
        guard rows > 0, width > 0 else { return Double.greatestFiniteMagnitude }
        let width = min(width, left.width, right.width)
        var sum = 0
        var count = 0
        left.bytes.withUnsafeBufferPointer { l in
            right.bytes.withUnsafeBufferPointer { r in
                var row = 0
                while row < rows {
                    let ly = min(max(0, leftY + row), left.height - 1)
                    let ry = min(max(0, rightY + row), right.height - 1)
                    var lo = ly * left.bytesPerRow
                    var ro = ry * right.bytesPerRow
                    let step = stride.columns * 4
                    var x = 0
                    while x < width {
                        // B, G, R (alpha ignored).
                        sum &+= abs(Int(l[lo]) - Int(r[ro]))
                        sum &+= abs(Int(l[lo + 1]) - Int(r[ro + 1]))
                        sum &+= abs(Int(l[lo + 2]) - Int(r[ro + 2]))
                        count &+= 3
                        lo += step
                        ro += step
                        x += stride.columns
                    }
                    row += stride.rows
                }
            }
        }
        guard count > 0 else { return Double.greatestFiniteMagnitude }
        return Double(sum) / Double(count)
    }
}
