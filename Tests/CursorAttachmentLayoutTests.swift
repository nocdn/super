import AppKit

@main
private enum CursorAttachmentLayoutTests {
    @MainActor
    static func main() {
        defaultConfigurationIsStable()
        panelRetainsOverlayLevelWithoutTakingFocus()
        bottomPlacementCentersOnScreenIgnoringCursor()
        let screen = CGRect(x: 0, y: 0, width: 500, height: 400)
        let size = CGSize(width: 100, height: 40)

        expect(
            CursorAttachmentLayout.frame(
                size: size,
                cursor: CGPoint(x: 100, y: 100),
                screenFrame: screen
            ),
            equals: CGRect(x: 110, y: 50, width: 100, height: 40)
        )
        expect(
            CursorAttachmentLayout.frame(
                size: size,
                cursor: CGPoint(x: 100, y: 100),
                screenFrame: screen,
                cursorOffset: CGVector(dx: 18, dy: -18)
            ),
            equals: CGRect(x: 118, y: 42, width: 100, height: 40)
        )
        expect(
            CursorAttachmentLayout.frame(
                size: size,
                cursor: CGPoint(x: 495, y: 5),
                screenFrame: screen
            ),
            equals: CGRect(x: 388, y: 12, width: 100, height: 40)
        )
        let clampedWideFrame = CursorAttachmentLayout.frame(
            size: size,
            cursor: CGPoint(x: 495, y: 100),
            screenFrame: screen
        )
        expect(
            CursorAttachmentLayout.frame(
                size: CGSize(width: 40, height: 40),
                cursor: CGPoint(x: 495, y: 100),
                screenFrame: screen,
                leadingEdgeOffset: clampedWideFrame.minX - 495
            ).minX,
            equals: clampedWideFrame.minX
        )
        print("Cursor attachment layout tests passed")
    }

    private static func defaultConfigurationIsStable() {
        let configuration = CursorFollowingPanelConfiguration.standard
        expect(configuration.cursorOffset.dx, equals: 14)
        expect(configuration.cursorOffset.dy, equals: -12)
        expect(configuration.screenInset, equals: 12)
        expect(configuration.contentMargin, equals: 8)
        expect(configuration.followResponse, equals: 0.075)
        expect(configuration.fadeInDuration, equals: 0.12)
        expect(configuration.fadeOutDuration, equals: 0.16)
        guard configuration.fadeInCurve == .easeOut,
              configuration.fadeOutCurve == .easeIn else {
            fatalError("Expected the default cursor pill animation curves")
        }
        expect(configuration.blurRadius, equals: 0.15)
        guard configuration.followsDuringFadeOut else {
            fatalError("Expected the default cursor pill to follow during fade-out")
        }
    }

    @MainActor
    private static func panelRetainsOverlayLevelWithoutTakingFocus() {
        let panel = CursorFollowingPanel(
            hostedView: NSView(),
            contentSize: CGSize(width: 66, height: 29),
            cursor: CGPoint(x: 100, y: 100),
            screenFrame: CGRect(x: 0, y: 0, width: 500, height: 400)
        )
        precondition(panel.isFloatingPanel)
        precondition(panel.level == .screenSaver)
        precondition(!panel.canBecomeKey && !panel.canBecomeMain)
        precondition(panel.ignoresMouseEvents && !panel.hidesOnDeactivate)
        expect(panel.frame.minX + panel.hostedView.frame.minX, equals: 114)
        expect(panel.frame.minY + panel.hostedView.frame.maxY, equals: 88)
    }

    @MainActor
    private static func bottomPlacementCentersOnScreenIgnoringCursor() {
        let panel = CursorFollowingPanel(
            hostedView: NSView(),
            contentSize: CGSize(width: 120, height: 36),
            cursor: CGPoint(x: 1_450, y: 700),
            screenFrame: CGRect(x: 1_000, y: 0, width: 500, height: 400),
            configuration: CursorFollowingPanelConfiguration(
                placement: .screenBottomCenter(bottomOffset: 150),
                contentMargin: 0
            )
        )
        expect(panel.frame, equals: CGRect(x: 1_190, y: 150, width: 120, height: 36))
    }

    private static func expect(
        _ actual: CGRect,
        equals expected: CGRect,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard actual == expected else {
            fatalError("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }

    private static func expect<T: BinaryFloatingPoint>(
        _ actual: T,
        equals expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard abs(actual - expected) < 0.000_001 else {
            fatalError("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }
}
