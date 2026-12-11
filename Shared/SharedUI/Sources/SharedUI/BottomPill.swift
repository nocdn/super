import AppKit
import CoreImage
import QuartzCore

/// Super's dictation pill, shared with Snap: a light (or dark) capsule
/// centred near the bottom of the screen, its sizes, colours and shadows,
/// the curves it moves with, and the panel it fades in and out on.
public enum BottomPill {
    public static let height: CGFloat = 36
    /// Room around the capsule for its drop shadow.
    public static let shadowMargin: CGFloat = 40
    /// Distance from the screen bottom to the capsule's bottom edge.
    public static let screenBottomOffset: CGFloat = 150

    // MARK: Bars

    public static let barCount = 16
    public static let barSpacing: CGFloat = 2
    /// Retina bar width; the pill width is derived from it so the side
    /// padding stays the same whatever the bar count.
    public static let referenceBarWidth: CGFloat = 1.5
    public static let waveformSidePadding: CGFloat = 22.5
    public static let minimumBarHeight = 2.0
    /// Opacity of the outermost bars on each side, outermost first.
    public static let edgeOpacitySteps = [0.25, 0.5, 0.75]
    /// The pill as it records, and as it scans while processing.
    public static let barsPillWidth = waveformWidth(barCount: barCount, barWidth: referenceBarWidth)
        + waveformSidePadding * 2

    // MARK: Label

    public static var labelFont: NSFont { .systemFont(ofSize: 13, weight: .medium) }
    public static let labelSidePadding: CGFloat = 16
    public static let symbolPointSize: CGFloat = 12
    public static let symbolSpacing: CGFloat = 4

    // MARK: Controls

    /// The cancel and confirm circles sit with equal inset from the pill's
    /// top, bottom, and ends.
    public static let controlDiameter: CGFloat = 24
    public static let controlInset = (height - controlDiameter) / 2
    /// Between a circle and a label beside it.
    public static let controlLabelSpacing: CGFloat = 8

    // MARK: Motion

    public static let widthTransitionDuration: CFTimeInterval = 0.22
    /// The circles appearing as the pill widens for them.
    public static let controlRevealDuration: CFTimeInterval = 0.22
    /// A change of what the pill says: the old content blurs out while the
    /// pill resizes and the new content blurs in, overlapping so it reads
    /// as one motion.
    public static let contentOutDuration: CFTimeInterval = 0.14
    public static let contentInDelay: CFTimeInterval = 0.06
    public static let contentInDuration: CFTimeInterval = 0.18
    public static let contentMorphDuration = max(widthTransitionDuration, contentInDelay + contentInDuration)
    public static let contentBlurRadius: CGFloat = 1
    /// How long a message (such as "Copied text") stays readable once its
    /// morph has settled, before the pill fades out.
    public static let messageHoldDuration: CFTimeInterval = 0.8
    public static let settleDuration: CFTimeInterval = 0.15
    public static let scanDuration: CFTimeInterval = 1.15
    public static let scanHighlightRadius = 4.0

    /// The panel's placement and fades, as dictation's.
    public static var panelConfiguration: CursorFollowingPanelConfiguration {
        CursorFollowingPanelConfiguration(
            placement: .screenBottomCenter(bottomOffset: screenBottomOffset - shadowMargin),
            // The view already reserves room for its own shadow.
            contentMargin: 0,
            fadeInDuration: 0.10,
            fadeOutDuration: 0.13,
            fadeInCurve: .easeInOut,
            fadeOutCurve: .easeInOut
        )
    }

    public static func waveformWidth(barCount: Int, barWidth: CGFloat) -> CGFloat {
        CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barSpacing
    }

    public static func edgeOpacity(index: Int, count: Int) -> Double {
        let distance = min(index, count - 1 - index)
        return distance < edgeOpacitySteps.count ? edgeOpacitySteps[distance] : 1
    }

    /// Opacities for `barCount` bars with `activeCount` centred ones
    /// carrying the waveform; the rest are hidden.
    public static func edgeOpacities(activeCount: Int) -> [Double] {
        let offset = (barCount - activeCount) / 2
        return (0..<barCount).map { index in
            let activeIndex = index - offset
            guard activeIndex >= 0, activeIndex < activeCount else { return 0 }
            return edgeOpacity(index: activeIndex, count: activeCount)
        }
    }

    /// Raycast's spotlight path (center → right → left → center), scaled
    /// to the bar count, sped up, and started immediately.
    public static func scanPosition(elapsed: CFTimeInterval) -> Double {
        let center = Double(barCount - 1) / 2
        let amplitude = max(0, center - 2.5)
        let phase = elapsed.truncatingRemainder(dividingBy: scanDuration) / scanDuration
        let wave: Double
        if phase < 0.25 {
            wave = phase / 0.25
        } else if phase < 0.75 {
            wave = 1 - 2 * ((phase - 0.25) / 0.5)
        } else {
            wave = -1 + (phase - 0.75) / 0.25
        }
        return center + amplitude * wave
    }

    /// The bars' heights and opacities `elapsed` into the processing scan.
    public static func scanFrame(elapsed: CFTimeInterval) -> (heights: [Double], opacities: [Double]) {
        let position = scanPosition(elapsed: elapsed)
        let edges = edgeOpacities(activeCount: barCount)
        var heights: [Double] = []
        var opacities: [Double] = []
        for index in 0..<barCount {
            let highlight = min(1, max(0, 1 - abs(Double(index) - position) / scanHighlightRadius))
            heights.append(2 + highlight * 8)
            opacities.append((0.35 + highlight * 0.65) * edges[index])
        }
        return (heights, opacities)
    }

    // MARK: Curves

    /// How far the circles have popped in, `progress` (0–1) into their
    /// reveal: they wait until the pill has mostly made room.
    public static func controlReveal(_ progress: Double) -> Double {
        easeOut(min(1, max(0, (progress - 0.25) / 0.75)))
    }

    /// CSS `ease-out`, cubic-bezier(0, 0, 0.58, 1).
    public static func easeOut(_ progress: Double) -> Double {
        cubicBezier(progress, x1: 0, y1: 0, x2: 0.58, y2: 1)
    }

    /// Quick start with a soft landing, cubic-bezier(0.22, 1, 0.36, 1).
    public static func swiftEase(_ progress: Double) -> Double {
        cubicBezier(progress, x1: 0.22, y1: 1, x2: 0.36, y2: 1)
    }

    public static func cubicBezier(
        _ progress: Double,
        x1: Double,
        y1: Double,
        x2: Double,
        y2: Double
    ) -> Double {
        guard progress > 0 else { return 0 }
        guard progress < 1 else { return 1 }
        func component(_ parameter: Double, _ first: Double, _ second: Double) -> Double {
            let inverse = 1 - parameter
            return 3 * inverse * inverse * parameter * first
                + 3 * inverse * parameter * parameter * second
                + parameter * parameter * parameter
        }
        var lower = 0.0
        var upper = 1.0
        for _ in 0..<16 {
            let parameter = (lower + upper) / 2
            if component(parameter, x1, x2) < progress {
                lower = parameter
            } else {
                upper = parameter
            }
        }
        return component((lower + upper) / 2, y1, y2)
    }

    /// A Gaussian blur named "blur", for `filters.blur.inputRadius`.
    public static func blurFilter() -> CIFilter {
        let filter = CIFilter(name: "CIGaussianBlur")!
        filter.name = "blur"
        filter.setValue(0, forKey: kCIInputRadiusKey)
        return filter
    }
}

/// The pill's colours in light or dark appearance.
public struct BottomPillPalette: Sendable {
    public let fill: NSColor
    public let border: NSColor
    /// Bars, text and the controls' glyphs.
    public let foreground: NSColor
    public let ambientShadowOpacity: Float
    public let isDark: Bool

    private static let lightFill = NSColor(srgbRed: 0xF7 / 255, green: 0xF7 / 255, blue: 0xF6 / 255, alpha: 1)
    private static let lightBorder = NSColor(srgbRed: 0xB2 / 255, green: 0xB3 / 255, blue: 0xB2 / 255, alpha: 1)
    private static let lightForeground = NSColor(srgbRed: 0x01 / 255, green: 0x01 / 255, blue: 0x00 / 255, alpha: 1)
    private static let darkFill = NSColor(srgbRed: 0x1C / 255, green: 0x1C / 255, blue: 0x1B / 255, alpha: 1)
    private static let darkBorder = NSColor(srgbRed: 0x4A / 255, green: 0x4A / 255, blue: 0x48 / 255, alpha: 1)

    public init(appearance: NSAppearance) {
        isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        fill = isDark ? Self.darkFill : Self.lightFill
        border = isDark ? Self.darkBorder : Self.lightBorder
        foreground = isDark ? Self.lightFill : Self.lightForeground
        ambientShadowOpacity = isDark ? 0.35 : 0.12
    }
}

/// The capsule itself: its fill, hairline border and two shadows.
@MainActor
public final class BottomPillChrome {
    private let ambientShadowLayer = CALayer()
    private let pillLayer = CAShapeLayer()

    public init() {
        ambientShadowLayer.shadowColor = NSColor.black.cgColor
        ambientShadowLayer.shadowOpacity = 0.12
        ambientShadowLayer.shadowRadius = 14
        ambientShadowLayer.shadowOffset = CGSize(width: 0, height: -7)
        pillLayer.shadowColor = NSColor.black.cgColor
        pillLayer.shadowOpacity = 0.06
        pillLayer.shadowRadius = 1.5
        pillLayer.shadowOffset = CGSize(width: 0, height: -0.5)
    }

    /// Adds the capsule beneath whatever `root` holds next.
    public func install(in root: CALayer) {
        root.addSublayer(ambientShadowLayer)
        root.addSublayer(pillLayer)
    }

    public func layout(pillRect rect: CGRect, in bounds: CGRect, backingScale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // A single device-pixel hairline, as in Raycast's HUD.
        let borderWidth = 1 / backingScale
        let capsule = CursorPillChrome.capsuleCGPath(in: rect)
        ambientShadowLayer.frame = bounds
        ambientShadowLayer.shadowPath = capsule
        pillLayer.frame = bounds
        pillLayer.shadowPath = capsule
        pillLayer.lineWidth = borderWidth
        let strokeRect = rect.insetBy(dx: borderWidth / 2, dy: borderWidth / 2)
        pillLayer.path = CursorPillChrome.capsuleCGPath(in: strokeRect)
        CATransaction.commit()
    }

    public func apply(_ palette: BottomPillPalette) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.fillColor = palette.fill.cgColor
        pillLayer.strokeColor = palette.border.cgColor
        ambientShadowLayer.shadowOpacity = palette.ambientShadowOpacity
        CATransaction.commit()
    }
}

/// The pill's bars, as dictation draws its waveform and processing scan.
@MainActor
public final class BottomPillBars {
    /// Holds the bars so a morph can fade and blur them as one.
    public let layer = CALayer()
    private var barLayers: [CALayer] = []

    public init() {
        layer.actions = BottomPillLabel.containerActions
        layer.masksToBounds = false
        for _ in 0..<BottomPill.barCount {
            let bar = CALayer()
            bar.actions = ["bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
            layer.addSublayer(bar)
            barLayers.append(bar)
        }
    }

    public func layout(
        heights: [Double],
        opacities: [Double],
        in bounds: CGRect,
        midY: CGFloat,
        backingScale scale: CGFloat
    ) {
        // Raycast uses 1.5 pt bars on Retina and 2 pt bars on 1x displays.
        let barWidth: CGFloat = scale >= 2 ? BottomPill.referenceBarWidth : 2
        let waveformWidth = BottomPill.waveformWidth(barCount: BottomPill.barCount, barWidth: barWidth)
        var x = ((bounds.midX - waveformWidth / 2) * scale).rounded() / scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = bounds
        for (index, bar) in barLayers.enumerated() {
            // Even device-pixel heights keep square bars crisp and centered.
            let pixelPairs = (CGFloat(heights[index]) * scale / 2).rounded()
            let height = max(2, pixelPairs * 2 / scale)
            bar.frame = CGRect(x: x, y: midY - height / 2, width: barWidth, height: height)
            bar.opacity = Float(opacities[index])
            x += barWidth + BottomPill.barSpacing
        }
        CATransaction.commit()
    }

    public func apply(_ palette: BottomPillPalette) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in barLayers {
            bar.backgroundColor = palette.foreground.cgColor
        }
        CATransaction.commit()
    }
}

/// A round button in the pill: dictation's cancel and confirm circles, and
/// the cancel circle of anything else the pill says it's working on.
@MainActor
public final class BottomPillControl {
    public enum Kind { case cancel, confirm }

    public let kind: Kind
    public let layer = CALayer()
    private let circle = CAShapeLayer()
    private let glyph = CAShapeLayer()

    public init(_ kind: Kind) {
        self.kind = kind
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "opacity": NSNull(), "transform": NSNull()]
        circle.actions = ["path": NSNull(), "fillColor": NSNull()]
        glyph.actions = ["path": NSNull(), "strokeColor": NSNull()]
        glyph.fillColor = nil
        glyph.lineCap = .round
        glyph.lineJoin = .round
        layer.addSublayer(circle)
        layer.addSublayer(glyph)
        layer.opacity = 0

        let diameter = BottomPill.controlDiameter
        let rect = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        layer.bounds = rect
        circle.frame = rect
        circle.path = CGPath(ellipseIn: rect, transform: nil)
        glyph.frame = rect
        let path = CGMutablePath()
        switch kind {
        case .cancel:
            let half = diameter * 0.14
            let center = diameter / 2
            path.move(to: CGPoint(x: center - half, y: center - half))
            path.addLine(to: CGPoint(x: center + half, y: center + half))
            path.move(to: CGPoint(x: center - half, y: center + half))
            path.addLine(to: CGPoint(x: center + half, y: center - half))
            glyph.lineWidth = 1.5
        case .confirm:
            path.move(to: CGPoint(x: diameter * 0.31, y: diameter * 0.50))
            path.addLine(to: CGPoint(x: diameter * 0.44, y: diameter * 0.37))
            path.addLine(to: CGPoint(x: diameter * 0.69, y: diameter * 0.63))
            glyph.lineWidth = 1.75
        }
        glyph.path = path
    }

    /// Puts the circle at its end of `pillRect` (cancel left, confirm
    /// right), `progress` (0–1) of the way in.
    public func layout(pillRect rect: CGRect, progress: Double) {
        let offset = BottomPill.controlInset + BottomPill.controlDiameter / 2
        let scale = 0.72 + 0.28 * progress
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.position = CGPoint(x: kind == .cancel ? rect.minX + offset : rect.maxX - offset, y: rect.midY)
        layer.opacity = Float(progress)
        layer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
    }

    public func contains(_ point: CGPoint) -> Bool {
        hypot(point.x - layer.position.x, point.y - layer.position.y) <= BottomPill.controlDiameter / 2 + 2
    }

    /// Cancel is a quiet tinted circle; confirm is the solid primary. Hover
    /// darkens cancel a little and lightens confirm a little.
    public func apply(_ palette: BottomPillPalette, isHovered: Bool) {
        let foreground = palette.foreground
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch kind {
        case .cancel:
            let alpha: CGFloat = palette.isDark ? (isHovered ? 0.09 : 0.14) : (isHovered ? 0.13 : 0.08)
            circle.fillColor = foreground.withAlphaComponent(alpha).cgColor
            glyph.strokeColor = foreground.cgColor
        case .confirm:
            circle.fillColor = (isHovered
                ? foreground.blended(withFraction: palette.isDark ? 0.6 : 0.2, of: .white) ?? foreground
                : foreground).cgColor
            glyph.strokeColor = palette.fill.cgColor
        }
        CATransaction.commit()
    }
}

/// A line of text in the pill, with an optional count ("2 / 3") and symbol
/// after it, centred.
@MainActor
public final class BottomPillLabel {
    /// How far through several things the pill has got.
    public struct Count: Equatable, Sendable {
        public var value: Int
        public var total: Int

        public init(value: Int, total: Int) {
            self.value = value
            self.total = total
        }

        /// Thin spaces: the slash stands apart from the numbers by about
        /// half of a full space.
        fileprivate var suffix: String { "\u{2009}/\u{2009}\(total)" }
    }

    public struct Symbol: Equatable, Sendable {
        public var name: String
        public var color: NSColor
        public var weight: NSFont.Weight
        /// An optical nudge up, for symbols that sit low beside the text.
        public var yOffset: CGFloat

        public init(name: String, color: NSColor, weight: NSFont.Weight = .semibold, yOffset: CGFloat = 0) {
            self.name = name
            self.color = color
            self.weight = weight
            self.yOffset = yOffset
        }
    }

    static let containerActions: [String: CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "opacity": NSNull(),
        "transform": NSNull(), "filters": NSNull(),
    ]

    /// Fills the view, so a scale runs about the pill's centre.
    public let layer = CALayer()
    private let textLayer = CATextLayer()
    private let symbolLayer = CALayer()
    private let countLayer = CATextLayer()
    private let countSuffixLayer = CATextLayer()
    public let text: String
    public private(set) var count: Count?
    public private(set) var symbol: Symbol?
    /// In place of the palette's foreground (red for a failure, say).
    public let textColor: NSColor?
    private var palette: BottomPillPalette?

    public init(text: String, count: Count? = nil, symbol: Symbol? = nil, textColor: NSColor? = nil) {
        self.text = text
        self.count = count
        self.symbol = symbol
        self.textColor = textColor
        layer.actions = Self.containerActions
        layer.masksToBounds = false
        for (textLayer, string, font) in [
            (textLayer, text, BottomPill.labelFont),
            (countLayer, count.map { "\($0.value)" } ?? "", Self.countFont),
            (countSuffixLayer, count?.suffix ?? "", Self.countFont),
        ] {
            Self.configure(textLayer, string: string, font: font)
        }
        symbolLayer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "contentsScale": NSNull()]
        symbolLayer.contentsGravity = .resizeAspect
        layer.addSublayer(textLayer)
        layer.addSublayer(countLayer)
        layer.addSublayer(countSuffixLayer)
        layer.addSublayer(symbolLayer)
    }

    /// Digits of one width, so the count keeps its place as it goes up.
    private static var countFont: NSFont {
        .monospacedDigitSystemFont(ofSize: BottomPill.labelFont.pointSize, weight: .medium)
    }

    private static let countSpacing: CGFloat = 4

    private static func configure(_ layer: CATextLayer, string: String, font: NSFont) {
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "contentsScale": NSNull(), "foregroundColor": NSNull()]
        layer.string = string
        layer.font = font
        layer.fontSize = font.pointSize
        layer.alignmentMode = .center
    }

    private static func size(_ text: String, font: NSFont) -> CGSize {
        let size = (text as NSString).size(withAttributes: [.font: font])
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }

    private var textSize: CGSize { Self.size(text, font: BottomPill.labelFont) }
    private var countWidth: CGFloat { count.map { Self.size("\($0.value)", font: Self.countFont).width } ?? 0 }
    private var countSuffixWidth: CGFloat { count.map { Self.size($0.suffix, font: Self.countFont).width } ?? 0 }

    public var contentWidth: CGFloat {
        textSize.width
            + (count == nil ? 0 : Self.countSpacing + countWidth + countSuffixWidth)
            + (symbol == nil ? 0 : BottomPill.symbolSpacing + BottomPill.symbolPointSize)
    }

    /// Rolls the number on to `count`'s, leaving the rest of the label
    /// still. False when the label would change width, for the caller to
    /// change the whole label instead.
    func roll(to count: Count, animated: Bool) -> Bool {
        guard let old = self.count, old.total == count.total,
              "\(old.value)".count == "\(count.value)".count else { return false }
        self.count = count
        guard animated else {
            countLayer.string = "\(count.value)"
            return true
        }
        let outgoing = CATextLayer()
        Self.configure(outgoing, string: "\(old.value)", font: Self.countFont)
        outgoing.contentsScale = countLayer.contentsScale
        outgoing.foregroundColor = countLayer.foregroundColor
        outgoing.frame = countLayer.frame
        outgoing.opacity = 0
        layer.addSublayer(outgoing)
        countLayer.string = "\(count.value)"
        // Up and out as the next comes up from below; down when it falls.
        let travel: CGFloat = count.value >= old.value ? 9 : -9
        CATransaction.begin()
        CATransaction.setCompletionBlock { outgoing.removeFromSuperlayer() }
        Self.animateRoll(outgoing, fromY: 0, toY: travel, fromOpacity: 1, toOpacity: 0)
        Self.animateRoll(countLayer, fromY: -travel, toY: 0, fromOpacity: 0, toOpacity: 1)
        CATransaction.commit()
        return true
    }

    private static func animateRoll(_ layer: CALayer, fromY: CGFloat, toY: CGFloat, fromOpacity: Float, toOpacity: Float) {
        let move = CABasicAnimation(keyPath: "transform.translation.y")
        move.fromValue = fromY
        move.toValue = toY
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fromOpacity
        fade.toValue = toOpacity
        let group = CAAnimationGroup()
        group.animations = [move, fade]
        group.duration = BottomPill.widthTransitionDuration
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        layer.add(group, forKey: "roll")
    }

    /// The pill's width around this label.
    public var pillWidth: CGFloat { contentWidth + BottomPill.labelSidePadding * 2 }

    public func setSymbol(_ symbol: Symbol?) {
        guard symbol != self.symbol else { return }
        let changesWidth = (symbol == nil) != (self.symbol == nil)
        self.symbol = symbol
        renderSymbol(scale: symbolLayer.contentsScale)
        if changesWidth, let bounds = layer.superlayer?.bounds {
            layout(in: bounds, backingScale: symbolLayer.contentsScale)
        }
    }

    public func layout(in bounds: CGRect, backingScale scale: CGFloat) {
        let size = textSize
        let originX = ((bounds.midX - contentWidth / 2) * scale).rounded() / scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let transform = layer.transform
        layer.transform = CATransform3DIdentity
        layer.frame = bounds
        layer.transform = transform
        // The text layer puts the baseline one ascender below its top. Put
        // the baseline half a cap height below center so the label sits
        // optically mid-pill.
        let font = BottomPill.labelFont
        let baseline = bounds.midY - font.capHeight / 2
        let textTop = baseline + font.ascender
        let textY = (((textTop - size.height) * scale).rounded()) / scale
        var x = originX
        textLayer.contentsScale = scale
        textLayer.frame = CGRect(x: x, y: textY, width: size.width, height: size.height)
        x += size.width
        if count != nil {
            x += Self.countSpacing
            for (countLayer, width) in [(countLayer, countWidth), (countSuffixLayer, countSuffixWidth)] {
                countLayer.contentsScale = scale
                countLayer.frame = CGRect(x: x, y: textY, width: width, height: size.height)
                x += width
            }
        }
        if let symbol {
            let side = BottomPill.symbolPointSize
            symbolLayer.frame = CGRect(
                x: x + BottomPill.symbolSpacing,
                y: ((bounds.midY - side / 2 + symbol.yOffset) * scale).rounded() / scale,
                width: side,
                height: side
            )
        } else {
            symbolLayer.frame = .zero
        }
        if symbolLayer.contentsScale != scale || symbolLayer.contents == nil {
            renderSymbol(scale: scale)
        }
        CATransaction.commit()
    }

    public func apply(_ palette: BottomPillPalette) {
        self.palette = palette
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for textLayer in [textLayer, countLayer, countSuffixLayer] {
            textLayer.foregroundColor = (textColor ?? palette.foreground).cgColor
        }
        CATransaction.commit()
    }

    private func renderSymbol(scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        symbolLayer.contentsScale = scale
        guard let symbol,
              let image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: BottomPill.symbolPointSize, weight: symbol.weight)
                        .applying(NSImage.SymbolConfiguration(paletteColors: [symbol.color]))
                ) else {
            symbolLayer.contents = nil
            return
        }
        symbolLayer.contents = image.layerContents(forContentsScale: scale)
    }
}

/// The dictation pill saying something: a scan while it waits, then a
/// label (and on to another), morphing between them as dictation's pill
/// does when it says "Copied text". Host it on a CursorFollowingPanel with
/// `BottomPill.panelConfiguration`, sized as the view is (`preferredSize`,
/// or `preferredSize(fitting:)` for longer labels). Given an `onCancel`, it
/// widens under the pointer to show dictation's cancel circle.
@MainActor
public final class BottomPillMessageView: NSView {
    public enum Content: Equatable {
        /// The processing scan, at the recording pill's width.
        case scanning
        case label(
            text: String,
            count: BottomPillLabel.Count? = nil,
            symbol: BottomPillLabel.Symbol? = nil,
            textColor: NSColor? = nil
        )

        /// "Transcribing file", or "Transcribing files 2 / 3" while on the
        /// second (`index` 1) of three.
        public static func working(_ verb: String, onFile index: Int, of total: Int) -> Content {
            total == 1
                ? .label(text: "\(verb) file")
                : .label(text: "\(verb) files", count: .init(value: index + 1, total: total))
        }
    }

    /// Wide enough for most labels; `preferredSize(fitting:)` makes room
    /// for wider ones.
    nonisolated public static let maximumPillWidth: CGFloat = 320
    /// The widest any label is drawn; wider text is clipped to it.
    nonisolated public static let widestPillWidth: CGFloat = 640
    nonisolated public static let preferredSize = CGSize(
        width: maximumPillWidth + BottomPill.shadowMargin * 2,
        height: BottomPill.height + BottomPill.shadowMargin * 2
    )

    /// Room for each of `contents` without clipping (up to `widestPillWidth`).
    public static func preferredSize(fitting contents: [Content]) -> CGSize {
        let widest = contents.map(naturalWidth(for:)).max() ?? 0
        let pillWidth = min(widestPillWidth, max(maximumPillWidth, widest))
        return CGSize(width: pillWidth + BottomPill.shadowMargin * 2, height: preferredSize.height)
    }

    private let chrome = BottomPillChrome()
    private var bars: BottomPillBars?
    private var label: BottomPillLabel?
    /// What's fading out during a morph.
    private var outgoingLayer: CALayer?
    /// The capsule's width around its content, without the cancel circle.
    private var contentWidth: CGFloat
    /// The widest the capsule gets in this view.
    private let pillWidthLimit: CGFloat
    private var morph: (start: CFTimeInterval, fromWidth: CGFloat, toWidth: CGFloat, completion: (() -> Void)?)?
    private var scanStart: CFTimeInterval?
    private var displayLink: CADisplayLink?
    public private(set) var content: Content

    /// Cancels what the pill says is under way. While set, the pill takes
    /// the pointer: over it, it widens and shows the cancel circle.
    public var onCancel: (() -> Void)? {
        didSet {
            setAccessibilityCustomActions(onCancel == nil ? [] : [
                NSAccessibilityCustomAction(name: "Cancel") { [weak self] in
                    self?.onCancel?()
                    return self != nil
                },
            ])
            updatePointerTracking()
        }
    }
    /// Off while the pill is hidden or fading out; the circle stays as it is.
    public var isInteractive = true {
        didSet { updatePointerTracking() }
    }
    private let cancelControl = BottomPillControl(.cancel)
    private var isCancelHovered = false {
        didSet { if isCancelHovered != oldValue { applyColors() } }
    }
    private var pointerTimer: Timer?
    /// Where the pointer is on screen; tests put it elsewhere.
    var pointerLocation: () -> CGPoint = { NSEvent.mouseLocation }
    private var isCancelRevealed = false
    /// How far the pill has widened for the circle, and the circle popped in.
    private var cancelWidthProgress: Double = 0
    private var cancelControlProgress: Double = 0
    private var reveal: (start: CFTimeInterval, fromWidth: Double, fromControl: Double)?
    /// What the circle adds to the pill's width. The label moves over by
    /// half of it, so the whole stays centred on the screen.
    private static let cancelWidth = BottomPill.controlInset + BottomPill.controlDiameter
        + BottomPill.controlLabelSpacing - BottomPill.labelSidePadding

    public init(content: Content, size: CGSize = preferredSize) {
        self.content = content
        pillWidthLimit = max(BottomPill.height, size.width - BottomPill.shadowMargin * 2)
        contentWidth = min(pillWidthLimit, Self.naturalWidth(for: content))
        super.init(frame: CGRect(origin: .zero, size: size))
        wantsLayer = true
        // The morph blurs layers with a Core Image filter.
        layerUsesCoreImageFilters = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        if let root = layer { chrome.install(in: root) }
        install(content)
        layer?.addSublayer(cancelControl.layer)
        applyColors()
        layoutAll()
        setAccessibilityElement(true)
        updateAccessibility()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isFlipped: Bool { false }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutAll()
    }

    public override func layout() {
        super.layout()
        layoutAll()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, scanStart != nil { ensureDisplayLink() }
        updatePointerTracking()
    }

    /// Morphs to `content` (or just shows it, when `animated` is false or
    /// Reduce Motion is on), calling `completion` once it has settled.
    public func show(_ content: Content, animated: Bool = true, completion: (() -> Void)? = nil) {
        guard content != self.content else {
            completion?()
            return
        }
        // A symbol changing colour alone needn't morph.
        if case let .label(text, count, symbol, textColor) = content,
           case let .label(oldText, oldCount, oldSymbol, oldColor) = self.content,
           text == oldText, textColor == oldColor, symbol == oldSymbol,
           let count, oldCount != nil, let label,
           label.roll(to: count, animated: animated && canAnimate) {
            // Just the number changed: it rolls on, the rest stays still.
            self.content = content
            updateAccessibility()
            completion?()
            return
        }
        if case let .label(text, count, symbol, textColor) = content,
           case let .label(oldText, oldCount, oldSymbol, oldColor) = self.content,
           text == oldText, count == oldCount, textColor == oldColor,
           (symbol == nil) == (oldSymbol == nil), morph == nil {
            self.content = content
            label?.setSymbol(symbol)
            updateAccessibility()
            completion?()
            return
        }
        finishMorph()
        self.content = content
        let outgoing: CALayer? = label?.layer ?? bars?.layer
        let wasScanning = bars != nil
        install(content)
        applyColors()
        updateAccessibility()
        let toWidth = width(for: content)
        guard animated, canAnimate else {
            outgoing?.removeFromSuperlayer()
            outgoingBarsStorage = nil
            if wasScanning, bars == nil { scanStart = nil }
            contentWidth = toWidth
            layoutAll()
            completion?()
            return
        }
        outgoingLayer = outgoing
        outgoing?.filters = [BottomPill.blurFilter()]
        let incoming = label?.layer ?? bars?.layer
        incoming?.filters = [BottomPill.blurFilter()]
        incoming?.opacity = 0
        morph = (CACurrentMediaTime(), contentWidth, toWidth, completion)
        layoutAll()
        ensureDisplayLink()
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
        scanStart = nil
        morph = nil
        reveal = nil
        isInteractive = false
    }

    private var canAnimate: Bool {
        window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Whether `content` shows whole in this view.
    public func fits(_ content: Content) -> Bool {
        Self.naturalWidth(for: content) <= pillWidthLimit
    }

    // MARK: Content

    private func width(for content: Content) -> CGFloat {
        min(pillWidthLimit, Self.naturalWidth(for: content))
    }

    /// The capsule's width around `content`, however wide that is.
    private static func naturalWidth(for content: Content) -> CGFloat {
        switch content {
        case .scanning:
            return BottomPill.barsPillWidth
        case let .label(text, count, symbol, textColor):
            let width = BottomPillLabel(text: text, count: count, symbol: symbol, textColor: textColor).pillWidth
            return max(BottomPill.height, width)
        }
    }

    private func install(_ content: Content) {
        guard let root = layer else { return }
        switch content {
        case .scanning:
            label = nil
            let bars = BottomPillBars()
            root.addSublayer(bars.layer)
            self.bars = bars
            if scanStart == nil { scanStart = CACurrentMediaTime() }
            ensureDisplayLink()
        case let .label(text, count, symbol, textColor):
            // The scan keeps sweeping while it fades out.
            outgoingBarsStorage = bars
            bars = nil
            let label = BottomPillLabel(text: text, count: count, symbol: symbol, textColor: textColor)
            root.addSublayer(label.layer)
            self.label = label
        }
    }

    private func updateAccessibility() {
        switch content {
        case .scanning:
            setAccessibilityRole(.progressIndicator)
            setAccessibilityLabel("Working")
        case let .label(text, count, _, _):
            setAccessibilityRole(.staticText)
            setAccessibilityLabel(count.map { "\(text) \($0.value) of \($0.total)" } ?? text)
        }
    }

    // MARK: Cancel

    private var showsCancel: Bool { onCancel != nil && isInteractive && window != nil }

    /// The panel lets clicks through, so it isn't told where the pointer is;
    /// the pill looks for itself, only while it can be cancelled, and takes
    /// clicks only while the pointer is on the capsule.
    private func updatePointerTracking() {
        guard showsCancel else {
            pointerTimer?.invalidate()
            pointerTimer = nil
            isCancelHovered = false
            window?.ignoresMouseEvents = true
            // Nothing left to cancel: the circle goes. Merely fading out or
            // hidden, the pill keeps its shape.
            if onCancel == nil { setCancelRevealed(false) }
            return
        }
        guard pointerTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackPointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
        trackPointer()
    }

    private func trackPointer() {
        guard let window else { return }
        let point = convert(window.convertPoint(fromScreen: pointerLocation()), from: nil)
        let isOver = pillRect.contains(point)
        if window.ignoresMouseEvents == isOver { window.ignoresMouseEvents = !isOver }
        setCancelRevealed(isOver)
        isCancelHovered = isOver && isCancel(at: point)
    }

    private func isCancel(at point: CGPoint) -> Bool {
        showsCancel && cancelControlProgress > 0.5 && cancelControl.contains(point)
    }

    /// Widens as dictation's pill does when it latches, and narrows as that
    /// does when it starts processing.
    private func setCancelRevealed(_ isRevealed: Bool) {
        guard isRevealed != isCancelRevealed else { return }
        isCancelRevealed = isRevealed
        guard canAnimate else {
            reveal = nil
            cancelWidthProgress = isRevealed ? 1 : 0
            cancelControlProgress = cancelWidthProgress
            layoutAll()
            return
        }
        reveal = (CACurrentMediaTime(), cancelWidthProgress, cancelControlProgress)
        ensureDisplayLink()
    }

    private func updateReveal(at now: CFTimeInterval) {
        guard let reveal else { return }
        let elapsed = max(0, now - reveal.start)
        let target: Double = isCancelRevealed ? 1 : 0
        let width = BottomPill.swiftEase(min(1, elapsed / BottomPill.widthTransitionDuration))
        cancelWidthProgress = reveal.fromWidth + (target - reveal.fromWidth) * width
        let control = isCancelRevealed
            ? BottomPill.controlReveal(elapsed / BottomPill.controlRevealDuration)
            : BottomPill.easeOut(min(1, elapsed / BottomPill.settleDuration))
        cancelControlProgress = reveal.fromControl + (target - reveal.fromControl) * control
        if elapsed >= max(BottomPill.widthTransitionDuration, BottomPill.controlRevealDuration) {
            self.reveal = nil
        }
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        showsCancel && pillRect.contains(convert(point, from: superview)) ? self : nil
    }

    // The panel never becomes key, so the first click must act.
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Acts on press, as dictation's circles do.
    public override func mouseDown(with event: NSEvent) {
        guard isCancel(at: convert(event.locationInWindow, from: nil)) else { return }
        onCancel?()
    }

    // MARK: Frame loop

    private func ensureDisplayLink() {
        guard displayLink == nil, window != nil else { return }
        let link = displayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        let isResizing = morph != nil || reveal != nil
        if let morph {
            let elapsed = max(0, link.timestamp - morph.start)
            let out = BottomPill.easeOut(min(1, elapsed / BottomPill.contentOutDuration))
            let into = BottomPill.easeOut(
                min(1, max(0, (elapsed - BottomPill.contentInDelay) / BottomPill.contentInDuration))
            )
            let widthProgress = BottomPill.swiftEase(min(1, elapsed / BottomPill.widthTransitionDuration))
            contentWidth = morph.fromWidth + (morph.toWidth - morph.fromWidth) * widthProgress
            let scale = 0.97 + 0.03 * into
            let incoming = label?.layer ?? bars?.layer
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outgoingLayer?.opacity = Float(1 - out)
            outgoingLayer?.setValue(BottomPill.contentBlurRadius * out, forKeyPath: "filters.blur.inputRadius")
            incoming?.opacity = Float(into)
            incoming?.setValue(BottomPill.contentBlurRadius * (1 - into), forKeyPath: "filters.blur.inputRadius")
            if incoming === label?.layer {
                incoming?.transform = CATransform3DMakeScale(scale, scale, 1)
            }
            CATransaction.commit()
            if elapsed >= BottomPill.contentMorphDuration {
                finishMorph()
            }
        }
        updateReveal(at: link.timestamp)
        layoutScan(at: link.timestamp)
        if isResizing { layoutPill() }
        if morph == nil, bars == nil, reveal == nil {
            link.invalidate()
            displayLink = nil
        }
    }

    private func finishMorph() {
        guard let morph else { return }
        self.morph = nil
        outgoingLayer?.removeFromSuperlayer()
        outgoingLayer = nil
        outgoingBarsStorage = nil
        let incoming = label?.layer ?? bars?.layer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        incoming?.filters = nil
        incoming?.opacity = 1
        incoming?.transform = CATransform3DIdentity
        CATransaction.commit()
        if bars == nil { scanStart = nil }
        contentWidth = morph.toWidth
        layoutAll()
        morph.completion?()
    }

    // MARK: Layout

    private var pillRect: CGRect {
        let pillWidth = min(
            bounds.width - BottomPill.shadowMargin * 2,
            contentWidth + Self.cancelWidth * cancelWidthProgress
        )
        return CGRect(
            x: (bounds.width - pillWidth) / 2,
            y: (bounds.height - BottomPill.height) / 2,
            width: pillWidth,
            height: BottomPill.height
        )
    }

    private var backingScale: CGFloat {
        max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    private func layoutAll() {
        label?.layout(in: bounds, backingScale: backingScale)
        layoutScan(at: CACurrentMediaTime())
        layoutPill()
    }

    /// The capsule and its circle, with the content over to the circle's right.
    private func layoutPill() {
        let rect = pillRect
        chrome.layout(pillRect: rect, in: bounds, backingScale: backingScale)
        cancelControl.layout(pillRect: rect, progress: cancelControlProgress)
        centerContent()
    }

    private func centerContent() {
        let center = CGPoint(x: bounds.midX + Self.cancelWidth / 2 * cancelWidthProgress, y: bounds.midY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for content in [label?.layer, bars?.layer, outgoingLayer] {
            content?.position = center
        }
        CATransaction.commit()
    }

    /// The scan sweeps (and keeps sweeping as it fades out); a scan that
    /// takes over from a label settles in from resting bars.
    private func layoutScan(at now: CFTimeInterval) {
        guard let scanStart else { return }
        let scanning = bars ?? outgoingBars
        guard let scanning else { return }
        let elapsed = max(0, now - scanStart)
        var frame = BottomPill.scanFrame(elapsed: elapsed)
        let blend = 1 - BottomPill.easeOut(min(1, elapsed / BottomPill.settleDuration))
        if blend > 0 {
            let resting = BottomPill.edgeOpacities(activeCount: BottomPill.barCount)
            for index in frame.heights.indices {
                frame.heights[index] = BottomPill.minimumBarHeight * blend + frame.heights[index] * (1 - blend)
                frame.opacities[index] = resting[index] * blend + frame.opacities[index] * (1 - blend)
            }
        }
        scanning.layout(
            heights: frame.heights,
            opacities: frame.opacities,
            in: bounds,
            midY: pillRect.midY,
            backingScale: backingScale
        )
        centerContent()
    }

    /// The bars that were scanning, while they fade out.
    private var outgoingBarsStorage: BottomPillBars?
    private var outgoingBars: BottomPillBars? {
        guard let outgoingLayer, outgoingBarsStorage?.layer === outgoingLayer else { return nil }
        return outgoingBarsStorage
    }

    private func applyColors() {
        let palette = BottomPillPalette(appearance: effectiveAppearance)
        chrome.apply(palette)
        bars?.apply(palette)
        outgoingBars?.apply(palette)
        label?.apply(palette)
        cancelControl.apply(palette, isHovered: isCancelHovered)
    }
}

/// The place near the bottom of the screen that every pill shares, Super's
/// and Snap's alike: each app tells the other when one of its pills takes
/// the place. Dictation and passing messages just show; a pill for longer
/// work (`BottomPillMessagePresenter(stepsAside: true)`) hides while any of
/// them is up, or while newer work is, then comes back.
@MainActor
public final class BottomPillSlot {
    public static let shared = BottomPillSlot()

    private struct Claim {
        var isWork: Bool
        /// Seconds since startup, which both apps count alike.
        var time: TimeInterval

        func outranks(_ other: Claim) -> Bool {
            isWork == other.isWork ? time > other.time : !isWork
        }
    }

    /// The other app's are kept by its process, so they go if it quits.
    private struct Owner: Hashable {
        var process: pid_t
        var id: Int
    }

    private static let notification = Notification.Name("bartoszbak.org.bottom-pill-slot")
    private static let syncRequest = "sync"

    private let process = ProcessInfo.processInfo.processIdentifier
    private var claims: [Owner: Claim] = [:]
    private var observers: [() -> Void] = []
    /// Tells when the other app quits or crashes with a pill up. (The
    /// workspace doesn't, for menu bar apps.)
    private var exitWatchers: [pid_t: DispatchSourceProcess] = [:]

    private init() {
        DistributedNotificationCenter.default().addObserver(
            forName: Self.notification, object: nil, queue: .main
        ) { [weak self] notification in
            let message = notification.object as? String
            MainActor.assumeIsolated { self?.receive(message) }
        }
        // A pill may already be up in the other app.
        post(Self.syncRequest)
    }

    public func occupy(_ occupant: AnyObject, isWork: Bool = false) {
        let owner = owner(occupant)
        let claim = Claim(isWork: isWork, time: ProcessInfo.processInfo.systemUptime)
        claims[owner] = claim
        announce(owner, claim)
        observers.forEach { $0() }
    }

    public func vacate(_ occupant: AnyObject) {
        let owner = owner(occupant)
        guard claims.removeValue(forKey: owner) != nil else { return }
        announce(owner, nil)
        observers.forEach { $0() }
    }

    /// Whether another pill should show in place of `occupant`'s.
    func isTaken(from occupant: AnyObject) -> Bool {
        let owner = owner(occupant)
        guard let own = claims[owner] else { return false }
        return claims.contains { $0.key != owner && $0.value.outranks(own) }
    }

    func observe(_ observer: @escaping () -> Void) {
        observers.append(observer)
    }

    private func owner(_ occupant: AnyObject) -> Owner {
        Owner(process: process, id: Int(bitPattern: ObjectIdentifier(occupant)))
    }

    // MARK: The other app

    /// "process id", then "work time" or "passing time", or nothing more
    /// once the place is free.
    private func announce(_ owner: Owner, _ claim: Claim?) {
        post("\(owner.process) \(owner.id)" + (claim.map { " \($0.isWork ? "work" : "passing") \($0.time)" } ?? ""))
    }

    private func post(_ message: String) {
        DistributedNotificationCenter.default().postNotificationName(
            Self.notification, object: message, userInfo: nil, deliverImmediately: true
        )
    }

    private func receive(_ message: String?) {
        guard let message else { return }
        if message == Self.syncRequest {
            for (owner, claim) in claims where owner.process == process { announce(owner, claim) }
            return
        }
        let parts = message.split(separator: " ")
        guard parts.count >= 2, let sender = pid_t(parts[0]), sender != process, let id = Int(parts[1]) else { return }
        let owner = Owner(process: sender, id: id)
        if parts.count == 4, let time = TimeInterval(parts[3]), kill(sender, 0) == 0 {
            watchForExit(of: sender)
            claims[owner] = Claim(isWork: parts[2] == "work", time: time)
        } else {
            claims[owner] = nil
        }
        observers.forEach { $0() }
    }

    private func watchForExit(of process: pid_t) {
        guard exitWatchers[process] == nil else { return }
        let watcher = DispatchSource.makeProcessSource(identifier: process, eventMask: .exit, queue: .main)
        watcher.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.exitWatchers.removeValue(forKey: process)?.cancel()
                self.claims = self.claims.filter { $0.key.process != process }
                self.observers.forEach { $0() }
            }
        }
        exitWatchers[process] = watcher
        watcher.activate()
    }
}

/// A message in the dictation pill near the bottom of the screen, which
/// fades in, holds, then fades out as dictation's pill does. A new message
/// while one shows morphs the pill to it. Super's dictionary feedback and
/// file transcriptions, and Snap's colour and copy feedback and Finder
/// conversions, use it.
@MainActor
public final class BottomPillMessagePresenter {
    private let stepsAside: Bool
    private let configureWindow: @MainActor (NSPanel) -> Void
    private var panel: CursorFollowingPanel?
    private var pillView: BottomPillMessageView?
    /// How long the pill stays once settled; nil until something replaces it.
    private var hold: Duration?
    private var holdTask: Task<Void, Never>?
    private var isDismissing = false
    /// Hidden while another pill has the place.
    private var isAside = false
    private var generation = 0

    /// `stepsAside` is for work that may outlast other pills: it hides while
    /// another has the `BottomPillSlot`. `configureWindow` lets an app set
    /// its panels up its own way (Snap keeps them out of its captures).
    public init(
        stepsAside: Bool = false,
        configureWindow: @escaping @MainActor (NSPanel) -> Void = { _ in }
    ) {
        self.stepsAside = stepsAside
        self.configureWindow = configureWindow
        if stepsAside {
            BottomPillSlot.shared.observe { [weak self] in self?.slotDidChange() }
        }
    }

    public func show(_ text: String, holdFor hold: Duration = .seconds(BottomPill.messageHoldDuration)) {
        guard !text.isEmpty else { return }
        show(.label(text: text), holdFor: hold)
    }

    public func show(
        _ content: BottomPillMessageView.Content,
        holdFor hold: Duration = .seconds(BottomPill.messageHoldDuration)
    ) {
        show(content, hold: hold, onCancel: nil)
    }

    /// Stays until the next message, or until dismissed. Hovering the pill
    /// shows a circle that calls `onCancel`.
    public func showProgress(_ content: BottomPillMessageView.Content, onCancel: @escaping () -> Void) {
        show(content, hold: nil, onCancel: onCancel)
    }

    private func show(_ content: BottomPillMessageView.Content, hold: Duration?, onCancel: (() -> Void)?) {
        generation &+= 1
        let current = generation
        self.hold = hold
        holdTask?.cancel()
        holdTask = nil
        if let pillView, panel != nil, !isDismissing, pillView.fits(content) {
            pillView.onCancel = onCancel
            pillView.show(content, animated: !isAside) { [weak self] in
                self?.scheduleDismiss(generation: current)
            }
            return
        }
        dismissImmediately()
        // On the screen the pointer is on, as dictation's pill is.
        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) })
            ?? NSScreen.main else { return }
        let size = BottomPillMessageView.preferredSize(fitting: [content])
        let pillView = BottomPillMessageView(content: content, size: size)
        let panel = CursorFollowingPanel(
            hostedView: pillView,
            contentSize: size,
            cursor: cursor,
            screenFrame: screen.frame,
            configuration: BottomPill.panelConfiguration
        )
        configureWindow(panel)
        BottomPillSlot.shared.occupy(self, isWork: stepsAside)
        isAside = stepsAside && BottomPillSlot.shared.isTaken(from: self)
        pillView.isInteractive = !isAside
        pillView.onCancel = onCancel
        self.panel = panel
        self.pillView = pillView
        if !isAside { present(panel) }
    }

    private func present(_ panel: CursorFollowingPanel) {
        panel.present { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel else { return }
            self.scheduleDismiss(generation: self.generation)
        }
    }

    private func slotDidChange() {
        guard let panel, let pillView, !isDismissing else { return }
        let isTaken = BottomPillSlot.shared.isTaken(from: self)
        guard isTaken != isAside else { return }
        isAside = isTaken
        pillView.isInteractive = !isTaken
        holdTask?.cancel()
        holdTask = nil
        guard isTaken else {
            present(panel)
            return
        }
        panel.dismiss { [weak self, weak panel] in
            guard let self, let panel, self.isAside, self.panel === panel else { return }
            panel.orderOut(nil)
        }
    }

    /// Takes the pill down at once.
    public func dismiss() {
        generation &+= 1
        dismissImmediately()
    }

    /// Fades the pill out now, whatever it was holding for.
    public func fadeOut() {
        generation &+= 1
        holdTask?.cancel()
        holdTask = nil
        guard let panel, !isDismissing else { return }
        guard !isAside else {
            dismissImmediately()
            return
        }
        isDismissing = true
        pillView?.isInteractive = false
        panel.dismiss { [weak self, weak panel] in
            guard let self, let panel, self.isDismissing, self.panel === panel else { return }
            self.dismissImmediately()
        }
    }

    private func scheduleDismiss(generation current: Int) {
        guard generation == current, let hold, !isAside, !isDismissing else { return }
        holdTask?.cancel()
        holdTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: hold)
            } catch {
                return
            }
            guard let self, self.generation == current else { return }
            self.fadeOut()
        }
    }

    private func dismissImmediately() {
        holdTask?.cancel()
        holdTask = nil
        isDismissing = false
        pillView?.stop()
        panel?.dismissImmediately()
        panel = nil
        pillView = nil
        isAside = false
        BottomPillSlot.shared.vacate(self)
    }
}
