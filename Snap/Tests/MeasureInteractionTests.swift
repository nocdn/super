import CoreGraphics
import Foundation

// This standalone runner never reads or initializes the app's preferences.
enum SnapPreferenceKey {
    static let lenientTolerance = "snap.tests.tolerance.lenient"
    static let mediumTolerance = "snap.tests.tolerance.medium"
    static let strictTolerance = "snap.tests.tolerance.strict"
}

@main
private enum MeasureInteractionTests {
    static func main() {
        axisHoldMapping()
        axisSpecificPinning()
        heldMeasurementRemeasurement()
        heldOptionPressToggle()
        heldMeasurementFollowsGap()
        guideCaptureGeometry()
        measurementEditHistory()
        measurementSessionPolicy()
        postSelectionShortcutPolicy()
        menuSuspendsEscapeHotKey()
        selectionActionBarPlacement()
        print("Measure interaction tests passed")
    }

    private static func selectionActionBarPlacement() {
        let visible = CGRect(x: -1440, y: 40, width: 1440, height: 860)
        let size = CGSize(width: 300, height: 52)
        let middle = CGRect(x: -800, y: 300, width: 400, height: 200)
        let below = SelectionActionBarLayout(size: size, selection: middle, visibleFrame: visible)
        expect(below.isAboveSelection, equals: false)
        expect(below.frame.maxY, equals: middle.minY - 10)
        expect(below.frame.midX, equals: middle.midX)

        // Near the bottom-right edge, including space reserved for the Dock:
        // go above the capture, not inside its mouse-intercepting selection.
        let bottom = CGRect(x: -220, y: 42, width: 200, height: 380)
        let above = SelectionActionBarLayout(size: size, selection: bottom, visibleFrame: visible)
        expect(above.isAboveSelection, equals: true)
        expect(above.frame.minY, equals: bottom.maxY + 10)
        expect(above.frame.intersects(bottom), equals: false)
        expect(above.frame.maxX, equals: visible.maxX - 8)

        let fullScreen = SelectionActionBarLayout(size: size, selection: visible, visibleFrame: visible)
        expect(visible.contains(fullScreen.frame), equals: true)
    }

    private static func postSelectionShortcutPolicy() {
        expect(
            PostSelectionShortcutPolicy.enablesRecordShortcut(
                postSelectionShortcutsEnabled: true,
                isSelectionRecordingActive: false
            ),
            equals: true
        )
        expect(
            PostSelectionShortcutPolicy.enablesRecordShortcut(
                postSelectionShortcutsEnabled: true,
                isSelectionRecordingActive: true
            ),
            equals: false
        )
        expect(
            PostSelectionShortcutPolicy.enablesRecordShortcut(
                postSelectionShortcutsEnabled: false,
                isSelectionRecordingActive: false
            ),
            equals: false
        )
    }

    private static func guideCaptureGeometry() {
        let displayID: CGDirectDisplayID = 42
        let displayFrame = CGRect(x: -100, y: 50, width: 800, height: 600)
        let captureFrame = CGRect(x: 20, y: 100, width: 200, height: 150)

        let horizontal = Guide(
            orientation: .horizontal,
            position: 175,
            displayID: displayID
        )
        let horizontalSegment = GuideCaptureGeometry.segment(
            for: horizontal,
            captureFrame: captureFrame,
            displayFrame: displayFrame,
            displayID: displayID
        )
        expect(horizontalSegment?.start, equals: CGPoint(x: -100, y: 175))
        expect(horizontalSegment?.end, equals: CGPoint(x: 700, y: 175))

        let vertical = Guide(
            orientation: .vertical,
            position: 120,
            displayID: displayID
        )
        let verticalSegment = GuideCaptureGeometry.segment(
            for: vertical,
            captureFrame: captureFrame,
            displayFrame: displayFrame,
            displayID: displayID
        )
        expect(verticalSegment?.start, equals: CGPoint(x: 120, y: 50))
        expect(verticalSegment?.end, equals: CGPoint(x: 120, y: 650))

        expect(
            GuideCaptureGeometry.segment(
                for: horizontal,
                captureFrame: captureFrame,
                displayFrame: displayFrame,
                displayID: 99
            ),
            equals: nil
        )

        let outside = Guide(
            orientation: .vertical,
            position: 500,
            displayID: displayID
        )
        expect(
            GuideCaptureGeometry.segment(
                for: outside,
                captureFrame: captureFrame,
                displayFrame: displayFrame,
                displayID: displayID
            ),
            equals: nil
        )
    }

    private static func axisHoldMapping() {
        expect(MeasurementRayAxes(xKeyHeld: false, yKeyHeld: false), equals: .both)
        expect(MeasurementRayAxes(xKeyHeld: true, yKeyHeld: false), equals: .horizontal)
        expect(MeasurementRayAxes(xKeyHeld: false, yKeyHeld: true), equals: .vertical)
        expect(MeasurementRayAxes(xKeyHeld: true, yKeyHeld: true), equals: .both)
        expect(MeasurementRayAxes.horizontal.dimensionLabel(width: 120, height: 80), equals: "120 px")
        expect(MeasurementRayAxes.vertical.dimensionLabel(width: 120, height: 80), equals: "80 px")
    }

    private static func axisSpecificPinning() {
        let bounds = MeasurementBounds(
            rect: CGRect(x: 10, y: 20, width: 120, height: 80),
            pixelWidth: 240,
            pixelHeight: 160
        )
        let frame = OverlayFrame(
            cursorGlobal: CGPoint(x: 70, y: 60),
            bounds: bounds,
            leftDistance: nil,
            rightDistance: nil,
            topDistance: nil,
            bottomDistance: nil,
            objectBox: nil,
            displayScale: 2,
            includesRayCaps: false
        )

        let horizontal = HeldMeasurement.pinned(from: frame, visibleAxes: .horizontal)
        expect(
            horizontal?.kind,
            equals: .horizontal(y: 60, x1: 10, x2: 130, drawsCaps: false)
        )
        expect(horizontal?.label, equals: "240 px")

        let vertical = HeldMeasurement.pinned(from: frame, visibleAxes: .vertical)
        expect(
            vertical?.kind,
            equals: .vertical(x: 70, y1: 20, y2: 100, drawsCaps: false)
        )
        expect(vertical?.label, equals: "160 px")

        let both = HeldMeasurement.pinned(from: frame, visibleAxes: .both)
        expect(
            both?.kind,
            equals: .pinnedSnap(cursor: frame.cursorGlobal, bounds: bounds, drawsRayCaps: false)
        )
        expect(both?.label, equals: bounds.dimensionString)
    }

    private static func measurementEditHistory() {
        var history = MeasurementEditHistory<Int>()
        expect(history.recordChange(from: 0, to: 1), equals: true)
        expect(history.recordChange(from: 1, to: 2), equals: true)
        expect(history.undo(current: 2), equals: 1)
        expect(history.undo(current: 1), equals: 0)
        expect(history.redo(current: 0), equals: 1)
        expect(history.recordChange(from: 1, to: 3), equals: true)
        expect(history.redo(current: 3), equals: nil)
    }

    private static func heldOptionPressToggle() {
        let first = UUID()
        let second = UUID()
        var key = HeldMeasurementOptionKeyState()
        // A tap toggles the caps of the pill hovered as Option went down,
        // once it's let go.
        expect(key.update(isPressed: true, hoveredMeasurementID: first), equals: nil)
        expect(key.targetsHeldMeasurement, equals: true)
        // Holding Option, moving to another pill, or changing another modifier
        // must not change which.
        expect(key.update(isPressed: true, hoveredMeasurementID: second), equals: nil)
        expect(key.update(isPressed: false, hoveredMeasurementID: second), equals: first)
        expect(key.targetsHeldMeasurement, equals: false)
        // ⌥-click (freezing a pill): the press was for the click.
        expect(key.update(isPressed: true, hoveredMeasurementID: first), equals: nil)
        key.optionClickDidHappen()
        expect(key.targetsHeldMeasurement, equals: true)
        expect(key.update(isPressed: false, hoveredMeasurementID: first), equals: nil)
        // Pressed away from every pill: nothing toggles.
        expect(key.update(isPressed: true, hoveredMeasurementID: nil), equals: nil)
        expect(key.update(isPressed: true, hoveredMeasurementID: first), equals: nil)
        expect(key.targetsHeldMeasurement, equals: false)
        expect(key.update(isPressed: false, hoveredMeasurementID: first), equals: nil)
    }

    /// A placed distance measured again on a changed screen follows its gap
    /// (here, the right block dragged closer), and measures from the gap's
    /// new middle next; a cross keeps where it was clicked.
    private static func heldMeasurementFollowsGap() {
        let display = CGRect(x: 0, y: 0, width: 120, height: 100)
        func screen(rightBlockAt x: CGFloat) -> PixelBuffer {
            let context = CGContext(
                data: nil, width: 120, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(display)
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 10, y: 20, width: 20, height: 60))
            context.fill(CGRect(x: x, y: 20, width: 20, height: 60))
            return PixelBuffer(
                cgImage: context.makeImage()!, scale: 1, globalOrigin: .zero,
                displayBounds: display, displayID: 42
            )!
        }
        let origin = CGPoint(x: 55, y: 50)
        let before = EdgeDetector.measure(
            atGlobal: origin, in: screen(rightBlockAt: 80), guides: [],
            tolerance: .continuous(10), includeRayCaps: false
        )
        let placed = HeldMeasurement.pinned(from: before, visibleAxes: .horizontal, tolerance: .continuous(10))!
        expect(placed.followsScreen, equals: true)
        let after = EdgeDetector.measure(
            atGlobal: placed.detectionOrigin, in: screen(rightBlockAt: 60), guides: [],
            tolerance: placed.tolerance, includeRayCaps: placed.drawsRayCaps
        )
        let followed = placed.remeasured(with: after)!.centeredOnSpan()
        // 20 px narrower, as far as the block moved.
        expect(after.bounds!.pixelWidth, equals: before.bounds!.pixelWidth - 20)
        expect(followed.label, equals: "\(after.bounds!.pixelWidth) px")
        expect(followed.detectionOrigin, equals: CGPoint(x: after.bounds!.rect.midX, y: 50))
        expect(followed.detectionOrigin.x < origin.x, equals: true)
        expect(followed.pillOrigin, equals: placed.pillOrigin)

        var frozen = followed
        frozen.isFrozen = true
        expect(frozen.followsScreen, equals: false)
        expect(frozen.remeasured(with: before)!.isFrozen, equals: true)

        let cross = HeldMeasurement.pinned(from: before, visibleAxes: .both, tolerance: .continuous(10))!
        expect(cross.remeasured(with: after)!.centeredOnSpan().detectionOrigin, equals: origin)
    }

    private static func heldMeasurementRemeasurement() {
        let display = CGRect(x: 0, y: 0, width: 120, height: 100)
        let context = CGContext(
            data: nil, width: 120, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(display)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 10, y: 10, width: 100, height: 80))
        context.setFillColor(gray: 0.95, alpha: 1)
        context.fill(CGRect(x: 30, y: 30, width: 60, height: 40))
        // This mark is beside the horizontal ray, inside its T-cap span.
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 40, y: 54, width: 2, height: 2))
        let buffer = PixelBuffer(
            cgImage: context.makeImage()!, scale: 1, globalOrigin: .zero,
            displayBounds: display, displayID: 42
        )!
        let origin = CGPoint(x: 47, y: 50)
        let initialFrame = EdgeDetector.measure(
            atGlobal: origin, in: buffer, guides: [],
            tolerance: .continuous(10), includeRayCaps: false
        )
        for axes: MeasurementRayAxes in [.horizontal, .vertical, .both] {
            let original = HeldMeasurement.pinned(
                from: initialFrame, visibleAxes: axes, tolerance: .continuous(10)
            )!
            var desired = original
            desired.tolerance = .continuous(100)
            let widerFrame = EdgeDetector.measure(
                atGlobal: desired.detectionOrigin, in: buffer, guides: [],
                tolerance: desired.tolerance, includeRayCaps: desired.drawsRayCaps
            )
            let updated = desired.remeasured(with: widerFrame)!
            expect(updated.id, equals: original.id)
            expect(updated.detectionOrigin, equals: origin)
            expect(updated.pillOrigin, equals: original.pillOrigin)
            expect(updated.tolerance, equals: .continuous(100))
            expect(updated.label == original.label, equals: false)
            expect(original.tolerance, equals: .continuous(10))
            expect(widerFrame.bounds!.pixelWidth > initialFrame.bounds!.pixelWidth, equals: true)

            desired = updated
            desired.toggleRayCaps()
            let cappedFrame = EdgeDetector.measure(
                atGlobal: desired.detectionOrigin, in: buffer, guides: [],
                tolerance: desired.tolerance, includeRayCaps: desired.drawsRayCaps
            )
            let capped = desired.remeasured(with: cappedFrame)!
            expect(capped.drawsRayCaps, equals: true)
            expect(cappedFrame.bounds!.pixelWidth < widerFrame.bounds!.pixelWidth, equals: true)
            expect(capped.pillOrigin, equals: original.pillOrigin)
            desired = capped
            desired.toggleRayCaps()
            expect(desired.remeasured(with: widerFrame), equals: updated)

            var history = MeasurementEditHistory<HeldMeasurement>()
            _ = history.recordChange(from: original, to: updated)
            _ = history.recordChange(from: updated, to: capped)
            expect(history.undo(current: capped), equals: updated)
            expect(history.undo(current: updated), equals: original)
            expect(history.redo(current: original), equals: updated)
        }
    }

    private static func measurementSessionPolicy() {
        expect(
            MeasurementSessionPolicy.shouldHandleManualRefresh(
                isLiveMeasurementActive: true
            ),
            equals: true
        )
        expect(
            MeasurementSessionPolicy.shouldHandleManualRefresh(
                isLiveMeasurementActive: false
            ),
            equals: false
        )
        expect(
            MeasurementSessionPolicy.shouldStopAfterEdit(
                isLiveMeasurementActive: false,
                isRestoredSelectionMode: false,
                isEscapeTransitioning: false,
                hasHeldMeasurements: false,
                hasGuides: false,
                hasRetiringHeldMeasurements: false
            ),
            equals: true
        )
        expect(
            MeasurementSessionPolicy.shouldStopAfterEdit(
                isLiveMeasurementActive: false,
                isRestoredSelectionMode: false,
                isEscapeTransitioning: false,
                hasHeldMeasurements: false,
                hasGuides: false,
                hasRetiringHeldMeasurements: true
            ),
            equals: false
        )
    }

    private static func menuSuspendsEscapeHotKey() {
        expect(
            EscapeHotKeyPolicy.shouldRegister(
                nativeSystemSelectorDepth: 0,
                nativeFileDragActive: false,
                nativeMenuActive: false,
                measurementNeedsEscape: true,
                previewNeedsEscape: false
            ),
            equals: true
        )
        expect(
            EscapeHotKeyPolicy.shouldRegister(
                nativeSystemSelectorDepth: 0,
                nativeFileDragActive: false,
                nativeMenuActive: true,
                measurementNeedsEscape: true,
                previewNeedsEscape: false
            ),
            equals: false
        )
    }

    private static func expect<T: Equatable>(
        _ actual: T,
        equals expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard actual == expected else {
            fatalError("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }
}
