import CoreGraphics
import Foundation

@main
private enum MeasureInteractionTests {
    static func main() {
        axisHoldMapping()
        axisSpecificPinning()
        guideCaptureGeometry()
        measurementEditHistory()
        measurementSessionPolicy()
        postSelectionShortcutPolicy()
        menuSuspendsEscapeHotKey()
        print("Measure interaction tests passed")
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
