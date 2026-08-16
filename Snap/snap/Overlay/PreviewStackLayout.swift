//
//  PreviewStackLayout.swift
//  snap
//
//  Corner-anchored layout for multiple screenshot previews.
//

import CoreGraphics
import Foundation

struct PreviewStackLayoutItem {
    let id: UUID
    let size: CGSize
}

enum PreviewStackCorner: CaseIterable {
    case bottomLeft
    case bottomRight
    case topLeft
    case topRight

    func frame(for size: CGSize, in visibleFrame: CGRect, inset: CGFloat) -> CGRect {
        let x: CGFloat
        let y: CGFloat
        switch self {
        case .bottomLeft, .topLeft:
            x = visibleFrame.minX + inset
        case .bottomRight, .topRight:
            x = visibleFrame.maxX - inset - size.width
        }
        switch self {
        case .bottomLeft, .bottomRight:
            y = visibleFrame.minY + inset
        case .topLeft, .topRight:
            y = visibleFrame.maxY - inset - size.height
        }
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    func alignedFrame(for size: CGSize, behind primaryFrame: CGRect) -> CGRect {
        let x: CGFloat
        let y: CGFloat
        switch self {
        case .bottomLeft, .topLeft:
            x = primaryFrame.minX
        case .bottomRight, .topRight:
            x = primaryFrame.maxX - size.width
        }
        switch self {
        case .bottomLeft, .bottomRight:
            y = primaryFrame.minY
        case .topLeft, .topRight:
            y = primaryFrame.maxY - size.height
        }
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    static func nearest(to frame: CGRect, in visibleFrame: CGRect) -> Self {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let horizontalLeft = center.x < visibleFrame.midX
        let verticalBottom = center.y < visibleFrame.midY
        switch (horizontalLeft, verticalBottom) {
        case (true, true): return .bottomLeft
        case (false, true): return .bottomRight
        case (true, false): return .topLeft
        case (false, false): return .topRight
        }
    }
}

extension PreviewPlacement {
    var stackCorner: PreviewStackCorner? {
        switch self {
        case .bottomRight: return .bottomRight
        case .bottomLeft: return .bottomLeft
        case .topRight: return .topRight
        case .topLeft: return .topLeft
        case .disabled: return nil
        }
    }
}

enum PreviewStackLayout {
    private struct PackingItem {
        let outputIndex: Int
        let size: CGSize
        let gap: CGFloat

        var paddedSize: CGSize {
            CGSize(width: size.width + gap, height: size.height + gap)
        }
    }

    private struct PackingResult {
        let frames: [CGRect]
        let bounds: CGRect
    }

    static func frames(
        for items: [PreviewStackLayoutItem],
        in visibleFrame: CGRect,
        expanded: Bool,
        inset: CGFloat,
        gap: CGFloat,
        preferredMaximumWidthRatio: CGFloat,
        targetAspectRatio: CGFloat,
        corner: PreviewStackCorner
    ) -> [UUID: CGRect] {
        guard !items.isEmpty else { return [:] }
        if !expanded {
            return collapsedFrames(
                for: items,
                in: visibleFrame,
                inset: inset,
                corner: corner
            )
        }

        return expandedFrames(
            for: items,
            in: visibleFrame,
            inset: inset,
            gap: gap,
            preferredMaximumWidthRatio: preferredMaximumWidthRatio,
            targetAspectRatio: targetAspectRatio,
            corner: corner
        ) ?? collapsedFrames(
            for: items,
            in: visibleFrame,
            inset: inset,
            corner: corner
        )
    }

    private static func collapsedFrames(
        for items: [PreviewStackLayoutItem],
        in visibleFrame: CGRect,
        inset: CGFloat,
        corner: PreviewStackCorner
    ) -> [UUID: CGRect] {
        Dictionary(uniqueKeysWithValues: items.map { item in
            (
                item.id,
                corner.frame(for: item.size, in: visibleFrame, inset: inset)
            )
        })
    }

    private static func expandedFrames(
        for items: [PreviewStackLayoutItem],
        in visibleFrame: CGRect,
        inset: CGFloat,
        gap: CGFloat,
        preferredMaximumWidthRatio: CGFloat,
        targetAspectRatio: CGFloat,
        corner: PreviewStackCorner
    ) -> [UUID: CGRect]? {
        let maximumSize = CGSize(
            width: max(1, visibleFrame.width - inset * 2),
            height: max(1, visibleFrame.height - inset * 2)
        )
        let packingItems = items.enumerated().map {
            PackingItem(outputIndex: $0.offset, size: $0.element.size, gap: gap)
        }
        let preferredMaximumWidth = min(
            maximumSize.width,
            max(
                packingItems.map(\.paddedSize.width).max() ?? 1,
                visibleFrame.width * preferredMaximumWidthRatio
            )
        )

        // Keep the cluster compact near its corner. If an unusually large set
        // cannot fit there, progressively permit the whole visible screen
        // before falling back to the collapsed stack.
        let result = bestPacking(
            packingItems,
            maximumSize: CGSize(
                width: preferredMaximumWidth,
                height: maximumSize.height
            ),
            targetAspectRatio: targetAspectRatio
        ) ?? bestPacking(
            packingItems,
            maximumSize: maximumSize,
            targetAspectRatio: targetAspectRatio
        )
        guard let result else { return nil }

        return Dictionary(uniqueKeysWithValues: items.enumerated().map { index, item in
            let localFrame = result.frames[index]
            let frame = positionedFrame(
                localFrame,
                packedBounds: result.bounds,
                in: visibleFrame,
                inset: inset,
                corner: corner
            )
            return (item.id, frame)
        })
    }

    private static func positionedFrame(
        _ localFrame: CGRect,
        packedBounds: CGRect,
        in visibleFrame: CGRect,
        inset: CGFloat,
        corner: PreviewStackCorner
    ) -> CGRect {
        let x: CGFloat
        let y: CGFloat
        switch corner {
        case .bottomLeft, .topLeft:
            x = visibleFrame.minX + inset
                + localFrame.minX - packedBounds.minX
        case .bottomRight, .topRight:
            x = visibleFrame.maxX - inset
                - (localFrame.maxX - packedBounds.minX)
        }
        switch corner {
        case .bottomLeft, .bottomRight:
            y = visibleFrame.minY + inset
                + localFrame.minY - packedBounds.minY
        case .topLeft, .topRight:
            y = visibleFrame.maxY - inset
                - (localFrame.maxY - packedBounds.minY)
        }
        return CGRect(origin: CGPoint(x: x, y: y), size: localFrame.size)
    }

    private static func bestPacking(
        _ items: [PackingItem],
        maximumSize: CGSize,
        targetAspectRatio: CGFloat
    ) -> PackingResult? {
        guard !items.isEmpty else { return nil }
        let minimumWidth = items.map(\.paddedSize.width).max() ?? 1
        let minimumHeight = items.map(\.paddedSize.height).max() ?? 1
        guard minimumWidth <= maximumSize.width + 0.5,
              minimumHeight <= maximumSize.height + 0.5 else { return nil }

        let totalArea = items.reduce(CGFloat.zero) {
            $0 + $1.paddedSize.width * $1.paddedSize.height
        }
        var best: PackingResult?
        var bestScore = CGFloat.greatestFiniteMagnitude

        for candidateWidth in candidateWidths(
            from: minimumWidth,
            through: maximumSize.width
        ) {
            var low = max(minimumHeight, totalArea / candidateWidth)
            var high = maximumSize.height
            guard low <= high,
                  packUsingBestOrder(
                    items,
                    in: CGSize(width: candidateWidth, height: high)
                  ) != nil else { continue }

            for _ in 0..<8 {
                let middle = (low + high) / 2
                if packUsingBestOrder(
                    items,
                    in: CGSize(width: candidateWidth, height: middle)
                ) != nil {
                    high = middle
                } else {
                    low = middle
                }
            }
            guard let result = packUsingBestOrder(
                items,
                in: CGSize(width: candidateWidth, height: high)
            ) else { continue }

            let packedArea = result.bounds.width * result.bounds.height
            let wastedArea = max(0, packedArea - totalArea)
            let aspect = result.bounds.width / max(1, result.bounds.height)
            let balancePenalty = abs(log(aspect / targetAspectRatio))
                * totalArea * 0.18
            let score = packedArea + wastedArea * 0.35 + balancePenalty
            if score < bestScore {
                bestScore = score
                best = result
            }
        }
        return best
    }

    private static func candidateWidths(
        from minimum: CGFloat,
        through maximum: CGFloat
    ) -> [CGFloat] {
        let step: CGFloat = 14
        var result: [CGFloat] = []
        var width = minimum
        while width < maximum - 0.5 {
            result.append(width)
            width += step
        }
        result.append(maximum)
        return result
    }

    private static func packUsingBestOrder(
        _ items: [PackingItem],
        in binSize: CGSize
    ) -> PackingResult? {
        // Every ordering starts with the primary/front item. This keeps it at
        // the fixed corner anchor while trying several heuristics for the
        // remaining free-space packing.
        let anchor = items[items.count - 1]
        let remainder = Array(items.dropLast())
        let orders = [
            [anchor] + remainder.sorted {
                $0.paddedSize.width * $0.paddedSize.height
                    > $1.paddedSize.width * $1.paddedSize.height
            },
            [anchor] + remainder.sorted {
                max($0.paddedSize.width, $0.paddedSize.height)
                    > max($1.paddedSize.width, $1.paddedSize.height)
            },
            [anchor] + remainder.reversed(),
        ].map(Array.init)

        return orders.compactMap { pack($0, in: binSize) }.min {
            $0.bounds.width * $0.bounds.height
                < $1.bounds.width * $1.bounds.height
        }
    }

    private static func pack(
        _ items: [PackingItem],
        in binSize: CGSize
    ) -> PackingResult? {
        var freeRectangles = [CGRect(origin: .zero, size: binSize)]
        var frames = Array(repeating: CGRect.zero, count: items.count)

        for item in items {
            let paddedSize = item.paddedSize
            let candidate = freeRectangles.compactMap { free -> (
                shortSide: CGFloat,
                longSide: CGFloat,
                free: CGRect
            )? in
                guard paddedSize.width <= free.width + 0.5,
                      paddedSize.height <= free.height + 0.5 else { return nil }
                let horizontalRemainder = free.width - paddedSize.width
                let verticalRemainder = free.height - paddedSize.height
                return (
                    min(horizontalRemainder, verticalRemainder),
                    max(horizontalRemainder, verticalRemainder),
                    free
                )
            }.min {
                if $0.shortSide != $1.shortSide {
                    return $0.shortSide < $1.shortSide
                }
                if $0.longSide != $1.longSide {
                    return $0.longSide < $1.longSide
                }
                if $0.free.minY != $1.free.minY {
                    return $0.free.minY < $1.free.minY
                }
                return $0.free.minX < $1.free.minX
            }
            guard let candidate else { return nil }

            let used = CGRect(origin: candidate.free.origin, size: paddedSize)
            frames[item.outputIndex] = CGRect(origin: used.origin, size: item.size)
            freeRectangles = freeRectangles.flatMap { split($0, around: used) }
            pruneContainedRectangles(&freeRectangles)
        }

        guard let firstFrame = frames.first else { return nil }
        let bounds = frames.dropFirst().reduce(firstFrame) { $0.union($1) }
        return PackingResult(frames: frames, bounds: bounds)
    }

    private static func split(_ free: CGRect, around used: CGRect) -> [CGRect] {
        guard free.intersects(used) else { return [free] }
        var result: [CGRect] = []
        if used.minX > free.minX {
            result.append(
                CGRect(
                    x: free.minX,
                    y: free.minY,
                    width: used.minX - free.minX,
                    height: free.height
                )
            )
        }
        if used.maxX < free.maxX {
            result.append(
                CGRect(
                    x: used.maxX,
                    y: free.minY,
                    width: free.maxX - used.maxX,
                    height: free.height
                )
            )
        }
        if used.minY > free.minY {
            result.append(
                CGRect(
                    x: free.minX,
                    y: free.minY,
                    width: free.width,
                    height: used.minY - free.minY
                )
            )
        }
        if used.maxY < free.maxY {
            result.append(
                CGRect(
                    x: free.minX,
                    y: used.maxY,
                    width: free.width,
                    height: free.maxY - used.maxY
                )
            )
        }
        return result.filter { $0.width > 0.5 && $0.height > 0.5 }
    }

    private static func pruneContainedRectangles(_ rectangles: inout [CGRect]) {
        rectangles = rectangles.enumerated().filter { index, rectangle in
            !rectangles.enumerated().contains { otherIndex, other in
                index != otherIndex && other.contains(rectangle)
            }
        }.map(\.element)
    }
}
