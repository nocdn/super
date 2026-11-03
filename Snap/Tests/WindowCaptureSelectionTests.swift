import CoreGraphics
import Foundation

@main
private enum WindowCaptureSelectionTests {
    private static let targetPID: pid_t = 42
    private static let display = CGRect(x: 0, y: 0, width: 1_728, height: 1_117)
    private static let normalFrame = CGRect(x: 100, y: 100, width: 1_200, height: 800)

    static func main() {
        focusedWindowWinsOverTopmostHelper()
        oversizedAndTransparentHelpersAreRejected()
        incoherentSnapshotsAreRejected()
        frontmostWindowWinsWithoutAccessibility()
        foreignWindowsAreNeverUsedAsFallback()
        windowCaptureUsesHostingDisplayScale()
        malformedCaptureDimensionsAreRejected()
        print("Window capture selection tests passed")
    }

    private static func focusedWindowWinsOverTopmostHelper() {
        let helper = candidate(
            id: 1,
            frame: CGRect(x: 20, y: 20, width: 800, height: 500),
            isActive: true,
            hasTitle: false,
            zOrder: 0
        )
        let document = candidate(id: 2, frame: normalFrame, isActive: true, zOrder: 1)

        expect(
            selectedID([helper, document], focusedWindowFrame: normalFrame),
            equals: document.windowID
        )
    }

    private static func oversizedAndTransparentHelpersAreRejected() {
        let oversized = candidate(
            id: 1,
            frame: CGRect(x: 0, y: 0, width: 4_000, height: 1_000),
            zOrder: 0
        )
        let transparent = candidate(id: 2, frame: normalFrame, alpha: 0, zOrder: 1)
        let document = candidate(id: 3, frame: normalFrame, zOrder: 2)

        expect(selectedID([oversized, transparent, document]), equals: document.windowID)
    }

    private static func incoherentSnapshotsAreRejected() {
        let stale = candidate(
            id: 1,
            frame: normalFrame,
            shareableFrame: CGRect(x: 100, y: 100, width: 3_000, height: 800),
            zOrder: 0
        )
        let document = candidate(id: 2, frame: normalFrame, zOrder: 1)

        expect(selectedID([stale, document]), equals: document.windowID)
    }

    private static func foreignWindowsAreNeverUsedAsFallback() {
        let foreign = candidate(id: 1, frame: normalFrame, ownerPID: 99)
        expect(selectedID([foreign]), equals: nil)
    }

    private static func frontmostWindowWinsWithoutAccessibility() {
        let frontmost = candidate(
            id: 1,
            frame: normalFrame,
            isActive: false,
            hasTitle: false,
            zOrder: 0
        )
        let background = candidate(
            id: 2,
            frame: CGRect(x: 150, y: 150, width: 1_000, height: 700),
            isActive: true,
            hasTitle: true,
            zOrder: 1
        )

        expect(selectedID([frontmost, background]), equals: frontmost.windowID)
    }

    private static func windowCaptureUsesHostingDisplayScale() {
        // DisplayLink: a 1× display can expose a stale 2× window filter.
        expect(WindowCaptureGeometry.outputScale(displayScale: 1, filterScale: 2), equals: 1)
        // Keep Retina captures sharp, and retain the filter as an off-screen fallback.
        expect(WindowCaptureGeometry.outputScale(displayScale: 2, filterScale: 2), equals: 2)
        expect(WindowCaptureGeometry.outputScale(displayScale: nil, filterScale: 2), equals: 2)
    }

    private static func malformedCaptureDimensionsAreRejected() {
        expect(
            WindowCaptureGeometry.hasExpectedImageSize(
                actualWidth: 2_402,
                actualHeight: 1_598,
                expectedWidth: 2_400,
                expectedHeight: 1_600
            ),
            equals: true
        )
        expect(
            WindowCaptureGeometry.hasExpectedImageSize(
                actualWidth: 6_000,
                actualHeight: 1_600,
                expectedWidth: 2_400,
                expectedHeight: 1_600
            ),
            equals: false
        )
    }

    private static func selectedID(
        _ candidates: [WindowCaptureCandidate],
        focusedWindowFrame: CGRect? = nil
    ) -> CGWindowID? {
        WindowCaptureSelection.select(
            targetPID: targetPID,
            candidates: candidates,
            focusedWindowFrame: focusedWindowFrame,
            displayFrames: [display]
        )?.windowID
    }

    private static func candidate(
        id: CGWindowID,
        frame: CGRect,
        shareableFrame: CGRect? = nil,
        ownerPID: pid_t = targetPID,
        alpha: CGFloat = 1,
        isActive: Bool = false,
        hasTitle: Bool = true,
        zOrder: Int = 0
    ) -> WindowCaptureCandidate {
        WindowCaptureCandidate(
            windowID: id,
            ownerPID: ownerPID,
            cgLayer: 0,
            shareableOwnerPID: ownerPID,
            shareableLayer: 0,
            alpha: alpha,
            cgFrame: frame,
            shareableFrame: shareableFrame ?? frame,
            isOnScreen: true,
            isActive: isActive,
            hasTitle: hasTitle,
            zOrder: zOrder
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
