//
//  EdgeDetector.swift
//  snap
//
//  Directional nearest-edge detection for the live measurement crosshair.
//  Rays stop at the first sufficiently large contrast change in their
//  endpoint footprint. Option can temporarily select the legacy one-pixel
//  footprint instead of the normal perpendicular T-cap span.
//

import CoreGraphics
import Foundation

nonisolated enum EdgeDetector {
    // MARK: - Crosshair snap

    /// Scan independently left, right, up, and down from the cursor.
    /// Each ray is one pixel wide and stops at its own first qualifying edge.
    static func measure(
        atGlobal point: CGPoint,
        in buffer: PixelBuffer,
        guides: [Guide],
        tolerance: MeasurementTolerance = .defaultLevel,
        includeRayCaps: Bool = true
    ) -> OverlayFrame {
        let scale = buffer.scale
        let minimumEdgeStrength = integerThresholdSquared(for: tolerance)
        let perpendicularRadius = includeRayCaps
            ? Int((MeasurementRayStyle.capHalfLength * scale).rounded(.up))
            : 0

        guard let px = buffer.pixelPoint(fromGlobal: point) else {
            return OverlayFrame(
                cursorGlobal: point,
                bounds: nil,
                leftDistance: nil,
                rightDistance: nil,
                topDistance: nil,
                bottomDistance: nil,
                objectBox: nil,
                displayScale: scale,
                includesRayCaps: includeRayCaps
            )
        }

        let left = scanGradient(
            buffer: buffer,
            startX: px.x,
            startY: px.y,
            dx: -1,
            dy: 0,
            perpendicularRadius: perpendicularRadius,
            minimumEdgeStrength: minimumEdgeStrength
        )
        let right = scanGradient(
            buffer: buffer,
            startX: px.x,
            startY: px.y,
            dx: 1,
            dy: 0,
            perpendicularRadius: perpendicularRadius,
            minimumEdgeStrength: minimumEdgeStrength
        )
        let up = scanGradient(
            buffer: buffer,
            startX: px.x,
            startY: px.y,
            dx: 0,
            dy: -1,
            perpendicularRadius: perpendicularRadius,
            minimumEdgeStrength: minimumEdgeStrength
        )
        let down = scanGradient(
            buffer: buffer,
            startX: px.x,
            startY: px.y,
            dx: 0,
            dy: 1,
            perpendicularRadius: perpendicularRadius,
            minimumEdgeStrength: minimumEdgeStrength
        )

        // User guides override the detected edge only when they are closer in
        // the relevant direction.
        let guideLeft = nearestGuidePosition(
            guides: guides,
            orientation: .vertical,
            displayID: buffer.displayID,
            from: point.x,
            toward: -1
        )
        let guideRight = nearestGuidePosition(
            guides: guides,
            orientation: .vertical,
            displayID: buffer.displayID,
            from: point.x,
            toward: 1
        )
        let guideTop = nearestGuidePosition(
            guides: guides,
            orientation: .horizontal,
            displayID: buffer.displayID,
            from: point.y,
            toward: 1
        )
        let guideBottom = nearestGuidePosition(
            guides: guides,
            orientation: .horizontal,
            displayID: buffer.displayID,
            from: point.y,
            toward: -1
        )

        func xPixel(_ globalX: CGFloat?) -> Int? {
            guard let globalX else { return nil }
            return Int(((globalX - buffer.displayBounds.minX) * scale).rounded())
        }

        func yPixelFromTop(_ globalY: CGFloat?) -> Int? {
            guard let globalY else { return nil }
            return Int(((buffer.displayBounds.maxY - globalY) * scale).rounded())
        }

        let leftEdge = max(left, xPixel(guideLeft) ?? left)
        let rightEdge = min(right, xPixel(guideRight) ?? right)
        let topEdge = max(up, yPixelFromTop(guideTop) ?? up)
        let bottomEdge = min(down, yPixelFromTop(guideBottom) ?? down)

        let leftBound = min(leftEdge, px.x)
        let rightBound = max(rightEdge, px.x)
        let topBound = min(topEdge, px.y)
        let bottomBound = max(bottomEdge, px.y)

        let pixelWidth = max(1, rightBound - leftBound)
        let pixelHeight = max(1, bottomBound - topBound)

        let rect = buffer.globalRect(
            pixelX: leftBound,
            pixelY: topBound,
            pixelW: pixelWidth,
            pixelH: pixelHeight
        )

        let bounds = MeasurementBounds(
            rect: rect,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )

        return OverlayFrame(
            cursorGlobal: point,
            bounds: bounds,
            leftDistance: max(0, px.x - leftBound),
            rightDistance: max(0, rightBound - px.x),
            topDistance: max(0, px.y - topBound),
            bottomDistance: max(0, bottomBound - px.y),
            objectBox: nil,
            displayScale: scale,
            includesRayCaps: includeRayCaps
        )
    }

    // MARK: - Drag-selection shrink wrap

    /// Move each complete side of a loose selection inward until any point on
    /// that side encounters a qualifying edge. Full bars naturally find the
    /// outer union of disconnected content such as text plus an icon.
    static func shrinkWrap(
        selectionGlobal selection: CGRect,
        in buffer: PixelBuffer,
        tolerance: MeasurementTolerance = .defaultLevel
    ) -> MeasurementBounds? {
        let clipped = selection.standardized.intersection(buffer.displayBounds)
        guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else {
            return nil
        }

        let scale = buffer.scale
        let minimumEdgeStrength = integerThresholdSquared(for: tolerance)
        let minX = max(0, min(buffer.width - 1, Int(
            ((clipped.minX - buffer.displayBounds.minX) * scale).rounded(.down)
        )))
        let maxX = max(minX + 1, min(buffer.width, Int(
            ((clipped.maxX - buffer.displayBounds.minX) * scale).rounded(.up)
        )))
        let minY = max(0, min(buffer.height - 1, Int(
            ((buffer.displayBounds.maxY - clipped.maxY) * scale).rounded(.down)
        )))
        let maxY = max(minY + 1, min(buffer.height, Int(
            ((buffer.displayBounds.maxY - clipped.minY) * scale).rounded(.up)
        )))

        // Scan each candidate boundary once. The previous implementation walked
        // all four sides independently, so a uniform selection traversed the
        // complete pixel area four times. Positive-direction edge strength is
        // symmetric with the corresponding reverse scan, letting one horizontal
        // and one vertical pass preserve the same outer-boundary semantics.
        var left: Int?
        var right: Int?
        for x in (minX + 1)..<maxX {
            if Task.isCancelled { return nil }
            let hit = (minY..<maxY).contains { y in
                integerEdgeStrength(
                    buffer: buffer,
                    boundaryX: x,
                    boundaryY: y,
                    dx: 1,
                    dy: 0
                ) >= minimumEdgeStrength
            }
            if hit {
                if left == nil { left = x }
                right = x
            }
        }

        var top: Int?
        var bottom: Int?
        for y in (minY + 1)..<maxY {
            if Task.isCancelled { return nil }
            let hit = (minX..<maxX).contains { x in
                integerEdgeStrength(
                    buffer: buffer,
                    boundaryX: x,
                    boundaryY: y,
                    dx: 0,
                    dy: 1
                ) >= minimumEdgeStrength
            }
            if hit {
                if top == nil { top = y }
                bottom = y
            }
        }

        guard let left, let right, let top, let bottom else {
            return nil
        }

        guard left < right, top < bottom else { return nil }
        let pixelWidth = right - left
        let pixelHeight = bottom - top
        return MeasurementBounds(
            rect: buffer.globalRect(
                pixelX: left,
                pixelY: top,
                pixelW: pixelWidth,
                pixelH: pixelHeight
            ),
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
    }

    // MARK: - Object bounding box

    /// Grow a region around the cursor whose pixels remain within the same
    /// single tolerance of the original seed color.
    static func detectObject(
        atGlobal point: CGPoint,
        in buffer: PixelBuffer,
        tolerance: MeasurementTolerance = .defaultLevel
    ) -> MeasurementBounds? {
        guard let start = buffer.pixelPoint(fromGlobal: point) else {
            return nil
        }

        let seed = buffer.color(x: start.x, y: start.y)
        let toleranceSquared = tolerance.edgeThreshold * tolerance.edgeThreshold
        let maxPixels = 400_000

        var minX = start.x
        var maxX = start.x
        var minY = start.y
        var maxY = start.y

        var visited = Set<Int>()
        visited.reserveCapacity(4096)

        func key(_ x: Int, _ y: Int) -> Int {
            y * buffer.width + x
        }

        var stack: [(x: Int, y: Int)] = [(start.x, start.y)]
        visited.insert(key(start.x, start.y))

        var count = 0

        while let pixel = stack.popLast() {
            count += 1
            if count > maxPixels {
                break
            }

            minX = min(minX, pixel.x)
            maxX = max(maxX, pixel.x)
            minY = min(minY, pixel.y)
            maxY = max(maxY, pixel.y)

            for (x, y) in [
                (pixel.x - 1, pixel.y),
                (pixel.x + 1, pixel.y),
                (pixel.x, pixel.y - 1),
                (pixel.x, pixel.y + 1)
            ] {
                guard x >= 0,
                      y >= 0,
                      x < buffer.width,
                      y < buffer.height else {
                    continue
                }

                let pixelKey = key(x, y)
                guard !visited.contains(pixelKey) else {
                    continue
                }

                visited.insert(pixelKey)

                let color = buffer.color(x: x, y: y)
                if PixelBuffer.squaredDistance(color, seed) <= toleranceSquared {
                    stack.append((x, y))
                }
            }
        }

        let pixelWidth = maxX - minX + 1
        let pixelHeight = maxY - minY + 1

        if pixelWidth < 2 && pixelHeight < 2 {
            return nil
        }

        if pixelWidth >= buffer.width - 2 && pixelHeight >= buffer.height - 2 {
            return nil
        }

        let rect = buffer.globalRect(
            pixelX: minX,
            pixelY: minY,
            pixelW: pixelWidth,
            pixelH: pixelHeight
        )

        return MeasurementBounds(
            rect: rect,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
    }

    // MARK: - Ray scan

    /// Walk one pixel at a time away from the cursor. At each candidate
    /// endpoint, test the complete perpendicular cap span and stop when any
    /// part of that footprint meets a sufficiently large local edge. A zero
    /// radius preserves the original one-pixel ray behavior.
    ///
    /// Each candidate boundary is scored using both:
    /// 1. the direct adjacent-pixel contrast, and
    /// 2. a tiny two-pixel average on each side of the boundary.
    ///
    /// That preserves the user's requested one-pixel ray model, while letting
    /// the detector stop on softened / anti-aliased borders such as the top of
    /// the settings window or the top of the search field.
    private static func scanGradient(
        buffer: PixelBuffer,
        startX: Int,
        startY: Int,
        dx: Int,
        dy: Int,
        perpendicularRadius: Int,
        minimumEdgeStrength: Int32
    ) -> Int {
        var x = startX
        var y = startY

        while true {
            let previousX = x
            let previousY = y

            x += dx
            y += dy

            if x < 0 || y < 0 || x >= buffer.width || y >= buffer.height {
                return dx != 0 ? previousX : previousY
            }

            if hasQualifyingEdge(
                acrossPerpendicularSpanIn: buffer,
                boundaryX: x,
                boundaryY: y,
                dx: dx,
                dy: dy,
                radius: perpendicularRadius,
                minimumEdgeStrength: minimumEdgeStrength
            ) {
                // Measurement bounds are half-open. For left/up, keep the last
                // pixel still on the cursor side of the boundary. For right/down,
                // use the first pixel after the boundary.
                if dx < 0 {
                    return previousX
                }
                if dx > 0 {
                    return x
                }
                if dy < 0 {
                    return previousY
                }
                return y
            }
        }
    }

    /// Short-circuits as soon as one sample across the rendered T-cap span
    /// finds an edge. Samples outside the display are ignored because the cap
    /// is visually clipped there too.
    @inline(__always)
    private static func hasQualifyingEdge(
        acrossPerpendicularSpanIn buffer: PixelBuffer,
        boundaryX: Int,
        boundaryY: Int,
        dx: Int,
        dy: Int,
        radius: Int,
        minimumEdgeStrength: Int32
    ) -> Bool {
        for offset in (-radius)...radius {
            let sampleX = boundaryX + dy * offset
            let sampleY = boundaryY + dx * offset
            guard sampleX >= 0,
                  sampleY >= 0,
                  sampleX < buffer.width,
                  sampleY < buffer.height else {
                continue
            }
            if integerEdgeStrength(
                buffer: buffer,
                boundaryX: sampleX,
                boundaryY: sampleY,
                dx: dx,
                dy: dy
            ) >= minimumEdgeStrength {
                return true
            }
        }
        return false
    }

    /// Returns the local contrast strength at the candidate boundary between
    /// the pixel at offset -1 and the pixel at offset 0 along the ray.
    private static func integerEdgeStrength(
        buffer: PixelBuffer,
        boundaryX: Int,
        boundaryY: Int,
        dx: Int,
        dy: Int
    ) -> Int32 {
        guard let beforeNear = sampleIntegerAlongRay(
            buffer: buffer,
            x: boundaryX,
            y: boundaryY,
            dx: dx,
            dy: dy,
            offset: -1
        ), let afterNear = sampleIntegerAlongRay(
            buffer: buffer,
            x: boundaryX,
            y: boundaryY,
            dx: dx,
            dy: dy,
            offset: 0
        ) else {
            return 0
        }

        let nearDelta = beforeNear &- afterNear
        var strongest = 4 * (
            nearDelta.x * nearDelta.x
                + nearDelta.y * nearDelta.y
                + nearDelta.z * nearDelta.z
        )

        if let beforeFar = sampleIntegerAlongRay(
            buffer: buffer,
            x: boundaryX,
            y: boundaryY,
            dx: dx,
            dy: dy,
            offset: -2
        ), let afterFar = sampleIntegerAlongRay(
            buffer: buffer,
            x: boundaryX,
            y: boundaryY,
            dx: dx,
            dy: dy,
            offset: 1
        ) {
            let averageDeltaTimesTwo = beforeFar &+ beforeNear &- afterNear &- afterFar
            let averagedStrengthTimesFour = (
                averageDeltaTimesTwo.x * averageDeltaTimesTwo.x
                    + averageDeltaTimesTwo.y * averageDeltaTimesTwo.y
                    + averageDeltaTimesTwo.z * averageDeltaTimesTwo.z
            )
            strongest = max(strongest, averagedStrengthTimesFour)
        }

        return strongest
    }

    /// Integer edge strength is scaled by four so two-pixel averages can be
    /// compared without division or floating-point conversion.
    private static func integerThresholdSquared(
        for tolerance: MeasurementTolerance
    ) -> Int32 {
        let threshold = tolerance.edgeThreshold
        return Int32(threshold * threshold * 4)
    }

    private static func sampleIntegerAlongRay(
        buffer: PixelBuffer,
        x: Int,
        y: Int,
        dx: Int,
        dy: Int,
        offset: Int
    ) -> SIMD3<Int32>? {
        let sampleX = x + dx * offset
        let sampleY = y + dy * offset

        guard sampleX >= 0,
              sampleY >= 0,
              sampleX < buffer.width,
              sampleY < buffer.height else {
            return nil
        }

        return buffer.integerColor(x: sampleX, y: sampleY)
    }

    private static func nearestGuidePosition(
        guides: [Guide],
        orientation: GuideOrientation,
        displayID: CGDirectDisplayID,
        from value: CGFloat,
        toward: CGFloat
    ) -> CGFloat? {
        var nearest: CGFloat?
        var nearestDistance = CGFloat.greatestFiniteMagnitude

        for guide in guides where guide.orientation == orientation && guide.displayID == displayID {
            let delta = guide.position - value
            guard toward < 0 ? delta < -0.5 : delta > 0.5 else { continue }
            let distance = abs(delta)
            if distance < nearestDistance {
                nearestDistance = distance
                nearest = guide.position
            }
        }
        return nearest
    }
}
