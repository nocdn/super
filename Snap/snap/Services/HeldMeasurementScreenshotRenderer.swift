//
//  HeldMeasurementScreenshotRenderer.swift
//  snap
//
//  Burns only static orange measurements into clean ScreenCaptureKit output.
//

import AppKit
import CoreGraphics

@MainActor
enum HeldMeasurementScreenshotRenderer {
    private enum Layer {
        case linework
        case labels
    }

    private static let heldColor = MeasurementChromeRenderer.heldColor
    private static let rayLineWidth = MeasurementChromeRenderer.rayLineWidth

    /// The base capture contains no Snap windows. Draw the static held state
    /// back in using AppKit points while retaining the source image's native
    /// pixel dimensions (including Retina scale).
    static func composite(
        _ image: CGImage,
        captureFrame: CGRect,
        displayFrame: CGRect,
        measurements: [HeldMeasurement]
    ) -> CGImage {
        let captureFrame = captureFrame.standardized
        let displayFrame = displayFrame.standardized
        let relevantMeasurements = measurements.filter {
            if !AppSettings.shared.allowMeasurementsAcrossDisplays,
               !displayFrame.contains(anchor(for: $0)) {
                return false
            }
            return footprint(for: $0, displayFrame: displayFrame).intersects(captureFrame)
        }
        guard !relevantMeasurements.isEmpty,
              captureFrame.width > 0,
              captureFrame.height > 0,
              let bitmap = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: image.width,
                  pixelsHigh: image.height,
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  // ScreenCaptureKit already supplies sRGB pixels. Device RGB
                  // avoids an extra color-conversion pass during compositing.
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ) else {
            return image
        }

        // NSGraphicsContext derives the point-to-pixel CTM from this logical
        // size, so a 2× capture remains 2× after annotations are added.
        bitmap.size = captureFrame.size
        guard let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else {
            return image
        }

        let canvas = CGRect(origin: .zero, size: captureFrame.size)
        let base = NSImage(cgImage: image, size: captureFrame.size)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        graphics.imageInterpolation = NSImageInterpolation.high
        base.draw(
            in: canvas,
            from: CGRect(origin: .zero, size: base.size),
            operation: .copy,
            fraction: 1
        )
        NSBezierPath(rect: canvas).addClip()

        for measurement in relevantMeasurements {
            draw(
                measurement,
                layer: .linework,
                captureFrame: captureFrame,
                displayFrame: displayFrame
            )
        }
        for measurement in relevantMeasurements {
            draw(
                measurement,
                layer: .labels,
                captureFrame: captureFrame,
                displayFrame: displayFrame
            )
        }

        NSGraphicsContext.restoreGraphicsState()
        return bitmap.cgImage ?? image
    }

    private static func draw(
        _ measurement: HeldMeasurement,
        layer: Layer,
        captureFrame: CGRect,
        displayFrame: CGRect
    ) {
        func local(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: point.x - captureFrame.minX,
                y: point.y - captureFrame.minY
            )
        }
        func localRect(_ rect: CGRect) -> CGRect {
            rect.offsetBy(dx: -captureFrame.minX, dy: -captureFrame.minY)
        }

        switch measurement.kind {
        case .horizontal(let y, let x1, let x2):
            let globalLine = CGRect(
                x: min(x1, x2),
                y: y - 1.5,
                width: max(1, abs(x2 - x1)),
                height: 3
            )
            guard globalLine.intersects(displayFrame) else { return }

            let p1 = local(CGPoint(x: x1, y: y))
            let p2 = local(CGPoint(x: x2, y: y))
            switch layer {
            case .linework:
                MeasurementChromeRenderer.strokeLine(from: p1, to: p2, color: heldColor)
                MeasurementChromeRenderer.strokeVerticalCap(at: p1, half: 6, color: heldColor)
                MeasurementChromeRenderer.strokeVerticalCap(at: p2, half: 6, color: heldColor)
            case .labels:
                drawLabel(
                    measurement.label,
                    nearGlobal: CGPoint(x: (x1 + x2) / 2, y: y + 8),
                    captureFrame: captureFrame,
                    displayFrame: displayFrame
                )
            }

        case .vertical(let x, let y1, let y2):
            let globalLine = CGRect(
                x: x - 1.5,
                y: min(y1, y2),
                width: 3,
                height: max(1, abs(y2 - y1))
            )
            guard globalLine.intersects(displayFrame) else { return }

            let p1 = local(CGPoint(x: x, y: y1))
            let p2 = local(CGPoint(x: x, y: y2))
            switch layer {
            case .linework:
                MeasurementChromeRenderer.strokeLine(from: p1, to: p2, color: heldColor)
                MeasurementChromeRenderer.strokeHorizontalCap(at: p1, half: 6, color: heldColor)
                MeasurementChromeRenderer.strokeHorizontalCap(at: p2, half: 6, color: heldColor)
            case .labels:
                drawLabel(
                    measurement.label,
                    nearGlobal: CGPoint(x: x + 10, y: (y1 + y2) / 2),
                    captureFrame: captureFrame,
                    displayFrame: displayFrame
                )
            }

        case .box(let bounds):
            guard bounds.rect.intersects(displayFrame) else { return }
            let cursor = CGPoint(x: bounds.rect.midX, y: bounds.rect.midY)
            drawSnapCross(
                cursorGlobal: cursor,
                measurementBounds: bounds,
                captureFrame: captureFrame,
                displayFrame: displayFrame,
                local: local,
                localRect: localRect,
                layer: layer
            )

        case .pinnedSnap(let cursor, let bounds, let drawsRayCaps):
            guard bounds.rect.intersects(displayFrame) else { return }
            drawSnapCross(
                cursorGlobal: cursor,
                measurementBounds: bounds,
                captureFrame: captureFrame,
                displayFrame: displayFrame,
                local: local,
                localRect: localRect,
                drawCaps: drawsRayCaps,
                layer: layer
            )
        }
    }

    private static func drawSnapCross(
        cursorGlobal: CGPoint,
        measurementBounds: MeasurementBounds,
        captureFrame: CGRect,
        displayFrame: CGRect,
        local: (CGPoint) -> CGPoint,
        localRect: (CGRect) -> CGRect,
        drawCaps: Bool = true,
        layer: Layer
    ) {
        let cursor = local(cursorGlobal)
        let box = localRect(measurementBounds.rect)
        switch layer {
        case .linework:
            MeasurementChromeRenderer.drawSnapCross(
                cursor: cursor,
                box: box,
                color: heldColor,
                lineWidth: rayLineWidth,
                drawCaps: drawCaps
            )
        case .labels:
            drawMeasurementPill(
                measurementBounds.dimensionString,
                nearGlobal: CGPoint(x: cursorGlobal.x + 14, y: cursorGlobal.y + 14),
                captureFrame: captureFrame,
                displayFrame: displayFrame
            )
        }
    }

    private static func drawMeasurementPill(
        _ text: String,
        nearGlobal point: CGPoint,
        captureFrame: CGRect,
        displayFrame: CGRect
    ) {
        let globalBox = MeasurementPillLayout.measurementPillFrame(
            for: text,
            near: point,
            clampTo: displayFrame
        )
        guard globalBox.intersects(captureFrame) else { return }
        let box = globalBox.offsetBy(
            dx: -captureFrame.minX,
            dy: -captureFrame.minY
        )

        PillChrome.drawCapsule(in: box)
        (text as NSString).draw(
            at: CGPoint(
                x: box.minX + MeasurementPillLayout.padX,
                y: box.minY + MeasurementPillLayout.padY
            ),
            withAttributes: MeasurementPillLayout.textAttributes
        )
    }

    private static func drawLabel(
        _ text: String,
        nearGlobal point: CGPoint,
        captureFrame: CGRect,
        displayFrame: CGRect
    ) {
        let globalBox = labelFrame(
            text,
            nearGlobal: point,
            displayFrame: displayFrame
        )
        guard globalBox.intersects(captureFrame) else { return }

        let box = globalBox.offsetBy(
            dx: -captureFrame.minX,
            dy: -captureFrame.minY
        )
        MeasurementChromeRenderer.drawLabel(text, in: box, color: heldColor)
    }

    /// Conservative global footprint used to avoid allocating a new full-size
    /// bitmap when none of the static chrome intersects this screenshot.
    private static func footprint(
        for measurement: HeldMeasurement,
        displayFrame: CGRect
    ) -> CGRect {
        switch measurement.kind {
        case .horizontal(let y, let x1, let x2):
            let line = CGRect(
                x: min(x1, x2) - 6,
                y: y - 6,
                width: max(1, abs(x2 - x1)) + 12,
                height: 12
            )
            let label = labelFrame(
                measurement.label,
                nearGlobal: CGPoint(x: (x1 + x2) / 2, y: y + 8),
                displayFrame: displayFrame
            )
            return line.union(label).intersection(displayFrame)

        case .vertical(let x, let y1, let y2):
            let line = CGRect(
                x: x - 6,
                y: min(y1, y2) - 6,
                width: 12,
                height: max(1, abs(y2 - y1)) + 12
            )
            let label = labelFrame(
                measurement.label,
                nearGlobal: CGPoint(x: x + 10, y: (y1 + y2) / 2),
                displayFrame: displayFrame
            )
            return line.union(label).intersection(displayFrame)

        case .box(let bounds):
            return snapFootprint(
                cursor: CGPoint(x: bounds.rect.midX, y: bounds.rect.midY),
                bounds: bounds,
                displayFrame: displayFrame
            )

        case .pinnedSnap(let cursor, let bounds, _):
            return snapFootprint(
                cursor: cursor,
                bounds: bounds,
                displayFrame: displayFrame
            )
        }
    }

    private static func anchor(for measurement: HeldMeasurement) -> CGPoint {
        switch measurement.kind {
        case .horizontal(let y, let x1, let x2):
            return CGPoint(x: (x1 + x2) / 2, y: y)
        case .vertical(let x, let y1, let y2):
            return CGPoint(x: x, y: (y1 + y2) / 2)
        case .box(let bounds):
            return CGPoint(x: bounds.rect.midX, y: bounds.rect.midY)
        case .pinnedSnap(let cursor, _, _):
            return cursor
        }
    }

    private static func snapFootprint(
        cursor: CGPoint,
        bounds: MeasurementBounds,
        displayFrame: CGRect
    ) -> CGRect {
        let strokePadding = rayLineWidth / 2 + 1
        let cap = MeasurementRayStyle.capHalfLength
        let horizontal = CGRect(
            x: bounds.rect.minX - strokePadding,
            y: cursor.y - cap - strokePadding,
            width: bounds.rect.width + strokePadding * 2,
            height: cap * 2 + strokePadding * 2
        )
        let vertical = CGRect(
            x: cursor.x - cap - strokePadding,
            y: bounds.rect.minY - strokePadding,
            width: cap * 2 + strokePadding * 2,
            height: bounds.rect.height + strokePadding * 2
        )
        let pill = MeasurementPillLayout.measurementPillFrame(
            for: bounds.dimensionString,
            near: CGPoint(x: cursor.x + 14, y: cursor.y + 14),
            clampTo: displayFrame
        )
        return horizontal.union(vertical).union(pill).intersection(displayFrame)
    }

    private static func labelFrame(
        _ text: String,
        nearGlobal point: CGPoint,
        displayFrame: CGRect
    ) -> CGRect {
        MeasurementChromeRenderer.labelFrame(text, near: point, clampTo: displayFrame)
    }
}
