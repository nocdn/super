import CoreGraphics

@main
private enum CaptureViewerLayoutTests {
    static func main() {
        // A capture that fits opens at its natural size plus the side padding
        // and equal top and bottom bars. Corner-inset parts stay concentric:
        // window radius = inner radius + padding; the media is a bit tighter.
        let layout = CaptureViewerLayout(
            windowCornerRadius: 16,
            titlebarHeight: 32,
            naturalMediaSize: CGSize(width: 600, height: 400)
        )
        let size = layout.initialWindowSize(fitting: CGSize(width: 1440, height: 900))
        precondition(size == CGSize(width: 616, height: 464))
        precondition(layout.mediaFrame(inWindowOfSize: size) == CGRect(x: 8, y: 32, width: 600, height: 400))
        precondition(layout.concentricInnerCornerRadius + layout.padding == layout.windowCornerRadius)
        precondition(layout.mediaCornerRadius < layout.concentricInnerCornerRadius)

        // A capture larger than the screen is scaled down and still fills its well.
        let large = CaptureViewerLayout(
            windowCornerRadius: 16,
            titlebarHeight: 32,
            naturalMediaSize: CGSize(width: 3000, height: 2000)
        )
        let visible = CGSize(width: 1440, height: 900)
        let largeSize = large.initialWindowSize(fitting: visible)
        precondition(largeSize.width <= visible.width - CaptureViewerLayout.screenMargin * 2)
        precondition(largeSize.height <= visible.height - CaptureViewerLayout.screenMargin * 2)
        let largeMedia = large.mediaFrame(inWindowOfSize: largeSize)
        precondition(abs(largeMedia.width / largeMedia.height - 1.5) < 0.01)
        precondition(abs(largeMedia.minX - 8) < 1 && abs(largeMedia.minY - 32) < 1)

        // Resizing keeps the media filling the padded well.
        let resized = layout.constrainedWindowSize(
            from: size,
            proposed: CGSize(width: 916, height: 464)
        )
        let resizedMedia = layout.mediaFrame(inWindowOfSize: resized)
        precondition(abs(resizedMedia.width - 900) < 1 && abs(resizedMedia.height - 600) < 1)
        precondition(abs(resizedMedia.minY - 32) < 1)

        // The first tool key's bottom-left corner is concentric with the
        // window's, and every key sits inside the padded bottom bar.
        let keys = layout.toolButtonFrames
        precondition(keys.first?.origin == CGPoint(x: 8, y: 8))
        precondition(layout.toolButtonCornerRadii(at: 0).bottomLeft + layout.padding == layout.windowCornerRadius)
        precondition(keys.allSatisfy { $0.maxY + layout.padding <= layout.bottomBarHeight })
        precondition(layout.minimumWindowSize.width >= keys.last!.maxX + layout.padding)

        print("Capture viewer layout tests passed")
    }
}
