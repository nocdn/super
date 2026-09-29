//
//  CaptureViewerLayout.swift
//  snap
//
//  Geometry for the capture viewer window. The media sits between the
//  titlebar on top and an equally tall bottom bar, with an even padding on
//  the sides. Parts inset from a window corner stay concentric with it:
//  outer = inner + padding.
//

import CoreGraphics

nonisolated struct CaptureViewerLayout: Equatable, Sendable {
    static let contentPadding: CGFloat = 8

    // Tool keys in the bottom bar.
    static let toolButtonCount = 7
    static let toolButtonWidth: CGFloat = 40
    static let toolButtonSpacing: CGFloat = 6
    static let toolButtonCornerRadius: CGFloat = 8
    static let toolStripWidth = CGFloat(toolButtonCount) * toolButtonWidth
        + CGFloat(toolButtonCount - 1) * toolButtonSpacing

    /// Smallest media well. Keeps the traffic lights, the tool keys and a
    /// usable drag surface available for tiny captures.
    static let minimumMediaAreaSize = CGSize(width: max(180, toolStripWidth), height: 100)
    /// Space kept between an initially opened window and the screen edges.
    static let screenMargin: CGFloat = 80

    let windowCornerRadius: CGFloat
    let titlebarHeight: CGFloat
    /// Matches the titlebar so the top and bottom bars read as a pair.
    var bottomBarHeight: CGFloat { titlebarHeight }
    let naturalMediaSize: CGSize
    let padding: CGFloat

    init(
        windowCornerRadius: CGFloat,
        titlebarHeight: CGFloat,
        naturalMediaSize: CGSize,
        padding: CGFloat = CaptureViewerLayout.contentPadding
    ) {
        self.windowCornerRadius = windowCornerRadius
        self.titlebarHeight = titlebarHeight
        self.naturalMediaSize = CGSize(
            width: max(1, naturalMediaSize.width),
            height: max(1, naturalMediaSize.height)
        )
        self.padding = padding
    }

    /// Radius for anything inset `padding` from a window corner, so the two
    /// stay concentric: the window radius minus the padding between them.
    var concentricInnerCornerRadius: CGFloat { max(0, windowCornerRadius - padding) }

    /// The media sits between the bars rather than in a window corner, so it
    /// uses a slightly tighter radius than the concentric one.
    static let mediaCornerRadiusReduction: CGFloat = 4
    var mediaCornerRadius: CGFloat {
        max(0, concentricInnerCornerRadius - Self.mediaCornerRadiusReduction)
    }

    /// Media smaller than the minimum well is shown at its natural size
    /// instead of being upscaled to fill the window.
    var showsMediaAtNaturalSize: Bool {
        naturalMediaSize.width < Self.minimumMediaAreaSize.width
            || naturalMediaSize.height < Self.minimumMediaAreaSize.height
    }

    var minimumWindowSize: CGSize {
        windowSize(forMediaAreaSize: Self.minimumMediaAreaSize)
    }

    func windowSize(forMediaAreaSize areaSize: CGSize) -> CGSize {
        CGSize(
            width: areaSize.width + padding * 2,
            height: areaSize.height + titlebarHeight + bottomBarHeight
        )
    }

    func mediaArea(inWindowOfSize size: CGSize) -> CGRect {
        CGRect(
            x: padding,
            y: bottomBarHeight,
            width: max(0, size.width - padding * 2),
            height: max(0, size.height - titlebarHeight - bottomBarHeight)
        )
    }

    /// Natural point size, scaled down only when it would not fit on screen.
    func initialWindowSize(fitting visibleSize: CGSize) -> CGSize {
        let maximumArea = CGSize(
            width: max(
                Self.minimumMediaAreaSize.width,
                visibleSize.width - Self.screenMargin * 2 - padding * 2
            ),
            height: max(
                Self.minimumMediaAreaSize.height,
                visibleSize.height - Self.screenMargin * 2 - titlebarHeight - bottomBarHeight
            )
        )
        let scale = min(
            1,
            maximumArea.width / naturalMediaSize.width,
            maximumArea.height / naturalMediaSize.height
        )
        let areaSize = CGSize(
            width: max(
                Self.minimumMediaAreaSize.width,
                (naturalMediaSize.width * scale).rounded()
            ),
            height: max(
                Self.minimumMediaAreaSize.height,
                (naturalMediaSize.height * scale).rounded()
            )
        )
        return windowSize(forMediaAreaSize: areaSize)
    }

    /// Aspect-fit media frame in window coordinates (origin bottom-left).
    func mediaFrame(inWindowOfSize size: CGSize) -> CGRect {
        let area = mediaArea(inWindowOfSize: size)
        guard area.width > 0, area.height > 0 else {
            return CGRect(origin: CGPoint(x: area.midX, y: area.midY), size: .zero)
        }
        var scale = min(
            area.width / naturalMediaSize.width,
            area.height / naturalMediaSize.height
        )
        if showsMediaAtNaturalSize {
            scale = min(scale, 1)
        }
        let mediaSize = CGSize(
            width: naturalMediaSize.width * scale,
            height: naturalMediaSize.height * scale
        )
        return CGRect(
            x: area.midX - mediaSize.width / 2,
            y: area.midY - mediaSize.height / 2,
            width: mediaSize.width,
            height: mediaSize.height
        )
    }

    func mediaCornerRadius(forMediaSize size: CGSize) -> CGFloat {
        min(mediaCornerRadius, min(size.width, size.height) / 2)
    }

    struct CornerRadii: Equatable, Sendable {
        var topLeft: CGFloat
        var topRight: CGFloat
        var bottomRight: CGFloat
        var bottomLeft: CGFloat
    }

    /// Tool key frames in window coordinates (origin bottom-left), inset by
    /// the padding inside the bottom bar and left-aligned.
    var toolButtonFrames: [CGRect] {
        let height = max(0, bottomBarHeight - padding * 2)
        return (0..<Self.toolButtonCount).map { index in
            CGRect(
                x: padding + CGFloat(index) * (Self.toolButtonWidth + Self.toolButtonSpacing),
                y: padding,
                width: Self.toolButtonWidth,
                height: height
            )
        }
    }

    /// The first key sits `padding` in from the window's bottom-left corner,
    /// so that corner stays concentric with it: outer = inner + padding.
    func toolButtonCornerRadii(at index: Int) -> CornerRadii {
        let radius = Self.toolButtonCornerRadius
        return CornerRadii(
            topLeft: radius,
            topRight: radius,
            bottomRight: radius,
            bottomLeft: index == 0 ? max(radius, concentricInnerCornerRadius) : radius
        )
    }

    /// Keeps the media filling its padded well while the user resizes.
    func constrainedWindowSize(from currentSize: CGSize, proposed: CGSize) -> CGSize {
        guard !showsMediaAtNaturalSize else {
            return CGSize(
                width: max(minimumWindowSize.width, proposed.width),
                height: max(minimumWindowSize.height, proposed.height)
            )
        }
        let aspectRatio = naturalMediaSize.width / naturalMediaSize.height
        var area = mediaArea(inWindowOfSize: proposed).size
        let widthChange = abs(proposed.width - currentSize.width)
        let heightChange = abs(proposed.height - currentSize.height)
        if widthChange * (1 / aspectRatio) >= heightChange {
            area.height = area.width / aspectRatio
        } else {
            area.width = area.height * aspectRatio
        }
        let minimumScale = max(
            1,
            Self.minimumMediaAreaSize.width / max(1, area.width),
            Self.minimumMediaAreaSize.height / max(1, area.height)
        )
        area.width *= minimumScale
        area.height *= minimumScale
        let size = windowSize(forMediaAreaSize: area)
        return CGSize(width: size.width.rounded(), height: size.height.rounded())
    }
}
