//
//  CaptureViewerLayout.swift
//  snap
//
//  Geometry for the capture viewer window. The media sits between the
//  titlebar on top and an equally tall bottom bar, with an even padding on
//  the sides. Parts inset from a window corner stay concentric with it:
//  outer = inner + padding. Sound alone has no media: just the bars and
//  the timeline between them, as wide as the window is.
//

import CoreGraphics

nonisolated struct CaptureViewerLayout: Equatable, Sendable {
    static let contentPadding: CGFloat = 8

    // Tool keys in the bottom bar: seven for photos, up to eight for videos.
    static let toolButtonCount = 7
    /// Keys share the bar's width evenly but never get narrower than this.
    static let minimumToolButtonWidth: CGFloat = 40
    static let toolButtonSpacing: CGFloat = 6
    static let toolButtonCornerRadius: CGFloat = 8
    static let selectedToolCornerReduction: CGFloat = 2
    /// Extra width the selected key takes. Its neighbours take a share that
    /// halves (roughly) with each step away, and the whole row compresses to
    /// pay for it, so the keys farthest from the selection end up narrowest.
    static let selectedToolWidthGrowth: CGFloat = 14
    static let toolWidthFalloff: CGFloat = 0.45

    static func toolWidthWeight(at index: Int, selectedIndex: Int) -> CGFloat {
        pow(toolWidthFalloff, CGFloat(abs(index - selectedIndex)))
    }

    /// Wide enough for `count` keys at their narrowest, plus the most extra
    /// width any selection hands out.
    static func toolStripWidth(count: Int) -> CGFloat {
        let bonus = (0..<count).map { selected in
            (0..<count).reduce(0) { total, index in
                total + selectedToolWidthGrowth * toolWidthWeight(at: index, selectedIndex: selected)
            }
        }.max() ?? 0
        return CGFloat(count) * minimumToolButtonWidth + CGFloat(count - 1) * toolButtonSpacing + bonus
    }
    static let toolStripWidth = toolStripWidth(count: toolButtonCount)

    /// Smallest media well. Keeps the traffic lights, the tool keys and a
    /// usable drag surface available for tiny captures.
    static let minimumMediaAreaSize = minimumMediaAreaSize(toolCount: toolButtonCount)

    static func minimumMediaAreaSize(toolCount: Int) -> CGSize {
        CGSize(width: max(180, toolStripWidth(count: toolCount)), height: 100)
    }
    /// Space kept between an initially opened window and the screen edges.
    static let screenMargin: CGFloat = 80
    /// How wide a window for sound alone opens.
    static let audioWindowWidth: CGFloat = 760

    let windowCornerRadius: CGFloat
    let titlebarHeight: CGFloat
    /// Matches the titlebar so the top and bottom bars read as a pair.
    var bottomBarHeight: CGFloat { titlebarHeight }
    let naturalMediaSize: CGSize
    let padding: CGFloat
    /// Videos (and sound) have a timeline row between the media and the
    /// tool keys: a 48pt track (taller with a lane for each sound track,
    /// and for markup), plus the gap above it.
    let timelineHeight: CGFloat
    static let timelineRowHeight = timelineRowHeight(audioTracks: 0)
    static let timelineRowHeightWithAudio = timelineRowHeight(audioTracks: 1)

    /// The frames' lane (unless it's sound alone) and a lane for each sound
    /// track below it, plus the gap above them.
    static func timelineRowHeight(audioTracks: Int, showsFrames: Bool = true) -> CGFloat {
        let audioLane = showsFrames ? CaptureViewerTimelineMetrics.audioLaneHeight : CaptureViewerTimelineMetrics.audioOnlyLaneHeight
        let lanes = (showsFrames ? [CaptureViewerTimelineMetrics.videoLaneHeight] : [])
            + Array(repeating: audioLane, count: max(0, audioTracks))
        guard !lanes.isEmpty else { return 0 }
        return lanes.reduce(0, +) + CGFloat(lanes.count - 1) * CaptureViewerTimelineMetrics.laneGap + contentPadding
    }

    /// How much taller `count` more sound lanes make the timeline, each
    /// with its gap.
    static func soundLanesHeight(_ count: Int, showsFrames: Bool = true) -> CGFloat {
        let audioLane = showsFrames ? CaptureViewerTimelineMetrics.audioLaneHeight : CaptureViewerTimelineMetrics.audioOnlyLaneHeight
        return CGFloat(max(0, count)) * (audioLane + CaptureViewerTimelineMetrics.laneGap)
    }
    /// The most keys the bottom bar holds, which sets the narrowest window.
    let toolCount: Int
    /// A row of tabs under the top bar, while the window holds several.
    let tabBarHeight: CGFloat
    static let tabBarRowHeight: CGFloat = 36
    /// The top bar and the tabs under it, if any.
    var topBarHeight: CGFloat { titlebarHeight + tabBarHeight }
    /// A well for the media; sound alone has none, and its window keeps the
    /// height of its bars and timeline.
    let showsMedia: Bool

    /// Room for `rows` rows of markup above a video's frames.
    static func markupLaneHeight(rows: Int) -> CGFloat {
        guard rows > 0 else { return 0 }
        return CaptureViewerTimelineMetrics.laneGap
            + CGFloat(rows) * CaptureViewerTimelineMetrics.markupRowHeight
            + CGFloat(rows - 1) * CaptureViewerTimelineMetrics.markupRowGap
    }

    init(
        windowCornerRadius: CGFloat,
        titlebarHeight: CGFloat,
        naturalMediaSize: CGSize,
        padding: CGFloat = CaptureViewerLayout.contentPadding,
        timelineHeight: CGFloat = 0,
        toolCount: Int = CaptureViewerLayout.toolButtonCount,
        tabBarHeight: CGFloat = 0,
        showsMedia: Bool = true
    ) {
        self.windowCornerRadius = windowCornerRadius
        self.titlebarHeight = titlebarHeight
        self.naturalMediaSize = CGSize(
            width: max(1, naturalMediaSize.width),
            height: max(1, naturalMediaSize.height)
        )
        self.padding = padding
        self.timelineHeight = timelineHeight
        self.toolCount = toolCount
        self.tabBarHeight = tabBarHeight
        self.showsMedia = showsMedia
    }

    /// The same window chrome around media of another size, e.g. a crop.
    func withNaturalMediaSize(_ size: CGSize) -> CaptureViewerLayout {
        CaptureViewerLayout(
            windowCornerRadius: windowCornerRadius,
            titlebarHeight: titlebarHeight,
            naturalMediaSize: size,
            padding: padding,
            timelineHeight: timelineHeight,
            toolCount: toolCount,
            tabBarHeight: tabBarHeight,
            showsMedia: showsMedia
        )
    }

    /// The same, with or without a row of tabs.
    func withTabBarHeight(_ height: CGFloat) -> CaptureViewerLayout {
        CaptureViewerLayout(
            windowCornerRadius: windowCornerRadius,
            titlebarHeight: titlebarHeight,
            naturalMediaSize: naturalMediaSize,
            padding: padding,
            timelineHeight: timelineHeight,
            toolCount: toolCount,
            tabBarHeight: height,
            showsMedia: showsMedia
        )
    }

    /// The same, with a taller or shorter timeline (markup rows coming and going).
    func withTimelineHeight(_ height: CGFloat) -> CaptureViewerLayout {
        CaptureViewerLayout(
            windowCornerRadius: windowCornerRadius,
            titlebarHeight: titlebarHeight,
            naturalMediaSize: naturalMediaSize,
            padding: padding,
            timelineHeight: height,
            toolCount: toolCount,
            tabBarHeight: tabBarHeight,
            showsMedia: showsMedia
        )
    }

    /// The smallest well for this many tool keys (no taller than nothing,
    /// without media).
    var minimumAreaSize: CGSize {
        let size = Self.minimumMediaAreaSize(toolCount: toolCount)
        return showsMedia ? size : CGSize(width: size.width, height: 0)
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
        naturalMediaSize.width < minimumAreaSize.width
            || naturalMediaSize.height < minimumAreaSize.height
    }

    var minimumWindowSize: CGSize {
        windowSize(forMediaAreaSize: minimumAreaSize)
    }

    func windowSize(forMediaAreaSize areaSize: CGSize) -> CGSize {
        CGSize(
            width: areaSize.width + padding * 2,
            height: areaSize.height + topBarHeight + bottomBarHeight + timelineHeight
        )
    }

    func mediaArea(inWindowOfSize size: CGSize) -> CGRect {
        CGRect(
            x: padding,
            y: bottomBarHeight + timelineHeight,
            width: max(0, size.width - padding * 2),
            height: max(0, size.height - topBarHeight - bottomBarHeight - timelineHeight)
        )
    }

    /// Natural point size, scaled down only when it would not fit on screen.
    /// Sound alone opens `audioWindowWidth` wide, as far as the screen allows.
    func initialWindowSize(fitting visibleSize: CGSize) -> CGSize {
        guard showsMedia else {
            let fitted = min(Self.audioWindowWidth, visibleSize.width - Self.screenMargin * 2)
            return CGSize(width: max(minimumWindowSize.width, fitted.rounded()), height: minimumWindowSize.height)
        }
        let maximumArea = CGSize(
            width: max(
                minimumAreaSize.width,
                visibleSize.width - Self.screenMargin * 2 - padding * 2
            ),
            height: max(
                minimumAreaSize.height,
                visibleSize.height - Self.screenMargin * 2 - topBarHeight - bottomBarHeight - timelineHeight
            )
        )
        let scale = min(
            1,
            maximumArea.width / naturalMediaSize.width,
            maximumArea.height / naturalMediaSize.height
        )
        let areaSize = CGSize(
            width: max(
                minimumAreaSize.width,
                (naturalMediaSize.width * scale).rounded()
            ),
            height: max(
                minimumAreaSize.height,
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

    /// Tool key frames in window coordinates (origin bottom-left). The keys
    /// fill the bottom bar, inset by the padding on every side.
    ///
    /// With a selection, the selected key widens symmetrically around the
    /// centre it has when nothing is selected, and the keys on each side
    /// share what is left of their side, wider the closer they are to it.
    /// Only when a side cannot fit its keys does the selected key shift
    /// inwards, as little as possible.
    ///
    /// `allowsCompression` lets keys shrink below the minimum width, so the
    /// opening transition can scale them linearly with a still-small window.
    func toolButtonFrames(
        inWindowOfWidth windowWidth: CGFloat,
        selectedIndex: Int? = nil,
        allowsCompression: Bool = false,
        count: Int = CaptureViewerLayout.toolButtonCount
    ) -> [CGRect] {
        let spacing = Self.toolButtonSpacing
        let minimumWidth = allowsCompression ? 0 : Self.minimumToolButtonWidth
        let height = max(0, bottomBarHeight - padding * 2)
        let available = windowWidth - padding * 2 - spacing * CGFloat(count - 1)
        let evenWidth = max(minimumWidth, available / CGFloat(count))

        func row(from startX: CGFloat, widths: [CGFloat]) -> [CGRect] {
            var x = startX
            return widths.map { width in
                defer { x += width + spacing }
                return CGRect(x: x, y: padding, width: width, height: height)
            }
        }

        guard let selectedIndex, (0..<count).contains(selectedIndex) else {
            return row(from: padding, widths: Array(repeating: evenWidth, count: count))
        }

        let bonuses: [CGFloat] = (0..<count).map { index in
            Self.selectedToolWidthGrowth
                * Self.toolWidthWeight(at: index, selectedIndex: selectedIndex)
        }
        let sharedWidth = max(
            minimumWidth,
            (available - bonuses.reduce(0, +)) / CGFloat(count)
        )
        let selectedWidth = sharedWidth + bonuses[selectedIndex]
        let leftIndices = Array(0..<selectedIndex)
        let rightIndices = Array((selectedIndex + 1)..<count)

        /// Narrowest a side can be while each key keeps its minimum width
        /// plus its share of the bonus, including the gap to the selection.
        func minimumSpan(_ indices: [Int]) -> CGFloat {
            indices.reduce(0) { $0 + minimumWidth + bonuses[$1] + spacing }
        }

        let homeCenter = padding + CGFloat(selectedIndex) * (evenWidth + spacing) + evenWidth / 2
        let lowestX = padding + minimumSpan(leftIndices)
        let highestX = windowWidth - padding - minimumSpan(rightIndices) - selectedWidth
        var selectedX = homeCenter - selectedWidth / 2
        if leftIndices.isEmpty {
            selectedX = padding
        } else if rightIndices.isEmpty {
            selectedX = windowWidth - padding - selectedWidth
        } else {
            selectedX = min(max(selectedX, lowestX), max(lowestX, highestX))
        }

        /// Splits `span` across `indices`, keeping their falloff bonuses.
        func sideWidths(_ indices: [Int], span: CGFloat) -> [CGFloat] {
            guard !indices.isEmpty else { return [] }
            let keysWidth = span - spacing * CGFloat(indices.count - 1)
            let bonusTotal = indices.reduce(0) { $0 + bonuses[$1] }
            let base = max(0, (keysWidth - bonusTotal) / CGFloat(indices.count))
            return indices.map { base + bonuses[$0] }
        }

        let leftWidths = sideWidths(leftIndices, span: selectedX - spacing - padding)
        let rightStart = selectedX + selectedWidth + spacing
        let rightWidths = sideWidths(rightIndices, span: windowWidth - padding - rightStart)
        return row(from: padding, widths: leftWidths)
            + [CGRect(x: selectedX, y: padding, width: selectedWidth, height: height)]
            + row(from: rightStart, widths: rightWidths)
    }

    /// The first key sits `padding` in from the window's bottom-left corner,
    /// so that corner stays concentric with it: outer = inner + padding.
    ///
    /// The selected key tightens all its corners by
    /// `selectedToolCornerReduction`, and its neighbours tighten only the
    /// corners that face it. The outer keys' window corners stay concentric.
    func toolButtonCornerRadii(
        at index: Int,
        selectedIndex: Int? = nil,
        count: Int = CaptureViewerLayout.toolButtonCount
    ) -> CornerRadii {
        let radius = Self.toolButtonCornerRadius
        let windowCornerRadius = max(radius, concentricInnerCornerRadius)
        let isFirst = index == 0
        let isLast = index == count - 1
        var radii = CornerRadii(
            topLeft: radius,
            topRight: radius,
            bottomRight: isLast ? windowCornerRadius : radius,
            bottomLeft: isFirst ? windowCornerRadius : radius
        )
        guard let selectedIndex else { return radii }
        let reduction = Self.selectedToolCornerReduction
        func tighten(_ corner: inout CGFloat) { corner = max(0, corner - reduction) }
        if index == selectedIndex {
            tighten(&radii.topLeft)
            tighten(&radii.topRight)
            tighten(&radii.bottomRight)
            tighten(&radii.bottomLeft)
        } else if index == selectedIndex - 1 {
            tighten(&radii.topRight)
            tighten(&radii.bottomRight)
        } else if index == selectedIndex + 1 {
            tighten(&radii.topLeft)
            tighten(&radii.bottomLeft)
        }
        if isFirst {
            radii.bottomLeft = windowCornerRadius
        }
        if isLast {
            radii.bottomRight = windowCornerRadius
        }
        return radii
    }

    /// Keeps the media filling its padded well while the user resizes.
    /// Without media, only the width changes.
    func constrainedWindowSize(from currentSize: CGSize, proposed: CGSize) -> CGSize {
        guard showsMedia else {
            return CGSize(width: max(minimumWindowSize.width, proposed.width).rounded(), height: minimumWindowSize.height)
        }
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
            minimumAreaSize.width / max(1, area.width),
            minimumAreaSize.height / max(1, area.height)
        )
        area.width *= minimumScale
        area.height *= minimumScale
        let size = windowSize(forMediaAreaSize: area)
        return CGSize(width: size.width.rounded(), height: size.height.rounded())
    }
}

/// Sizes in the video timeline that the window's layout depends on.
nonisolated enum CaptureViewerTimelineMetrics {
    /// Between the lanes (frames, sound, markup).
    static let laneGap: CGFloat = 4
    /// The frames' lane, and each sound track's lane below it (taller with
    /// no frames above, for sound alone).
    static let videoLaneHeight: CGFloat = 48
    static let audioLaneHeight: CGFloat = 38
    static let audioOnlyLaneHeight: CGFloat = 80
    static let markupRowHeight: CGFloat = 26
    static let markupRowGap: CGFloat = 3
    /// Rows beyond this share the last one.
    static let maximumMarkupRows = 3
}
