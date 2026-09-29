//
//  CaptureViewerArrowOptions.swift
//  snap
//
//  The Arrow tool's options popover: style (arrow or line), colour and
//  thickness. It is built from the same quiet tiles as the bottom toolbar,
//  with the accent tint marking each current choice. Choices persist.
//

import AppKit
import QuartzCore

// MARK: - Settings

struct CaptureViewerArrowSettings: Equatable {
    static let thicknessOptions: [CGFloat] = [2, 4, 6, 10]

    var style: CaptureViewerLineStyle = .arrow
    var color: CaptureViewerAnnotationColor = .red
    var thickness: CGFloat = 4
}

@MainActor
final class CaptureViewerArrowSettingsStore {
    static let shared = CaptureViewerArrowSettingsStore()
    static let didChangeNotification = Notification.Name("CaptureViewerArrowSettingsDidChange")

    private static let styleKey = "snap.viewer.arrow.style"
    private static let colorKey = "snap.viewer.arrow.color"
    private static let thicknessKey = "snap.viewer.arrow.thickness"

    private let defaults: UserDefaults

    var settings: CaptureViewerArrowSettings {
        didSet {
            defaults.set(settings.style.rawValue, forKey: Self.styleKey)
            defaults.set(settings.color.rawValue, forKey: Self.colorKey)
            defaults.set(Double(settings.thickness), forKey: Self.thicknessKey)
            guard settings != oldValue else { return }
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var settings = CaptureViewerArrowSettings()
        if let style = defaults.string(forKey: Self.styleKey).flatMap(CaptureViewerLineStyle.init) {
            settings.style = style
        }
        if let color = defaults.string(forKey: Self.colorKey)
            .flatMap(CaptureViewerAnnotationColor.init) {
            settings.color = color
        }
        let thickness = CGFloat(defaults.double(forKey: Self.thicknessKey))
        if CaptureViewerArrowSettings.thicknessOptions.contains(thickness) {
            settings.thickness = thickness
        }
        self.settings = settings
    }
}

extension CaptureViewerAnnotationColor {
    var nsColor: NSColor {
        let rgb = components
        return NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
    }
}

// MARK: - Popover content

@MainActor
final class CaptureViewerArrowOptionsController: NSViewController {
    private static let padding: CGFloat = 12
    private static let rowGap: CGFloat = 10
    private static let tileGap: CGFloat = 6
    private static let tileHeight: CGFloat = 32
    private static let swatchSize: CGFloat = 26
    private static let swatchGap: CGFloat = 4

    private let store = CaptureViewerArrowSettingsStore.shared
    private var styleTiles: [(CaptureViewerLineStyle, CaptureViewerOptionTile)] = []
    private var thicknessTiles: [(CGFloat, CaptureViewerOptionTile)] = []
    private var swatches: [(CaptureViewerAnnotationColor, CaptureViewerSwatchView)] = []

    override func loadView() {
        let colors = CaptureViewerAnnotationColor.allCases
        let rowWidth = CGFloat(colors.count) * Self.swatchSize
            + CGFloat(colors.count - 1) * Self.swatchGap
        let height = Self.padding * 2 + Self.tileHeight * 2 + Self.swatchSize + Self.rowGap * 2
        let view = NSView(frame: CGRect(x: 0, y: 0, width: rowWidth + Self.padding * 2, height: height))

        // Rows from the top: style, colour, thickness.
        var y = height - Self.padding - Self.tileHeight
        let styles = CaptureViewerLineStyle.allCases
        let styleWidth = (rowWidth - Self.tileGap * CGFloat(styles.count - 1)) / CGFloat(styles.count)
        for (index, style) in styles.enumerated() {
            let tile = CaptureViewerOptionTile(accessibilityLabel: style.title) { color, scale in
                CaptureViewerOptionGlyphs.label(style.title, symbol: style.symbolName, color: color, scale: scale)
            }
            tile.frame = CGRect(
                x: Self.padding + CGFloat(index) * (styleWidth + Self.tileGap),
                y: y,
                width: styleWidth,
                height: Self.tileHeight
            )
            tile.onPress = { [weak self] in self?.update { $0.style = style } }
            view.addSubview(tile)
            styleTiles.append((style, tile))
        }

        y -= Self.rowGap + Self.swatchSize
        for (index, color) in colors.enumerated() {
            let swatch = CaptureViewerSwatchView(color: color)
            swatch.frame = CGRect(
                x: Self.padding + CGFloat(index) * (Self.swatchSize + Self.swatchGap),
                y: y,
                width: Self.swatchSize,
                height: Self.swatchSize
            )
            swatch.onPress = { [weak self] in self?.update { $0.color = color } }
            view.addSubview(swatch)
            swatches.append((color, swatch))
        }

        y -= Self.rowGap + Self.tileHeight
        let thicknesses = CaptureViewerArrowSettings.thicknessOptions
        let thicknessWidth = (rowWidth - Self.tileGap * CGFloat(thicknesses.count - 1))
            / CGFloat(thicknesses.count)
        for (index, thickness) in thicknesses.enumerated() {
            let tile = CaptureViewerOptionTile(
                accessibilityLabel: "\(Int(thickness)) point thickness"
            ) { color, scale in
                CaptureViewerOptionGlyphs.stroke(thickness: thickness, color: color, scale: scale)
            }
            tile.frame = CGRect(
                x: Self.padding + CGFloat(index) * (thicknessWidth + Self.tileGap),
                y: y,
                width: thicknessWidth,
                height: Self.tileHeight
            )
            tile.onPress = { [weak self] in self?.update { $0.thickness = thickness } }
            view.addSubview(tile)
            thicknessTiles.append((thickness, tile))
        }

        self.view = view
        preferredContentSize = view.frame.size
        refreshSelection(animated: false)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsDidChange(_:)),
            name: CaptureViewerArrowSettingsStore.didChangeNotification,
            object: nil
        )
    }

    /// Keeps the tiles in step when A or L switch the style while open.
    @objc private func settingsDidChange(_ notification: Notification) {
        refreshSelection(animated: true)
    }

    private func update(_ change: (inout CaptureViewerArrowSettings) -> Void) {
        change(&store.settings)
    }

    private func refreshSelection(animated: Bool) {
        let settings = store.settings
        styleTiles.forEach { $1.setSelected($0 == settings.style, animated: animated) }
        swatches.forEach { $1.setSelected($0 == settings.color, animated: animated) }
        thicknessTiles.forEach { $1.setSelected($0 == settings.thickness, animated: animated) }
    }
}

// MARK: - Tile

/// A rounded option tile styled like the toolbar keys: a faint fill that
/// darkens on hover, presses in while held, and takes the accent tint when
/// it is the current choice.
@MainActor
final class CaptureViewerOptionTile: NSView {
    private static let cornerRadius: CGFloat = 8
    private static let heldScale: CGFloat = 0.94

    var onPress: (() -> Void)?
    private let makeGlyph: (NSColor, CGFloat) -> CGImage?
    /// Holds the fill and glyph so the press-in scales about the centre
    /// without touching the view's own backing layer.
    private let contentLayer = CALayer()
    private let fillLayer = CAShapeLayer()
    private let glyphLayer = CALayer()
    private var palette: CaptureViewerToolKeyPalette?
    private var glyph: CGImage?
    private var selectedGlyph: CGImage?
    private var isSelected = false
    private var isHovered = false
    private var isHeld = false

    init(accessibilityLabel: String, makeGlyph: @escaping (NSColor, CGFloat) -> CGImage?) {
        self.makeGlyph = makeGlyph
        super.init(frame: .zero)
        wantsLayer = true
        contentLayer.addSublayer(fillLayer)
        glyphLayer.contentsGravity = .center
        contentLayer.addSublayer(glyphLayer)
        layer?.addSublayer(contentLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(accessibilityLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.bounds = bounds
        contentLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        fillLayer.frame = bounds
        fillLayer.path = CGPath(
            roundedRect: bounds,
            cornerWidth: Self.cornerRadius,
            cornerHeight: Self.cornerRadius,
            transform: nil
        )
        glyphLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    override func mouseDown(with event: NSEvent) { setHeld(true) }

    override func mouseDragged(with event: NSEvent) {
        setHeld(bounds.contains(convert(event.locationInWindow, from: nil)))
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        setHeld(false)
        if inside { onPress?() }
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        isSelected = selected
        setAccessibilityValue(selected)
        applyState(duration: animated ? 0.16 : nil)
    }

    private func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        applyState(duration: 0.12)
    }

    private func setHeld(_ held: Bool) {
        guard isHeld != held else { return }
        isHeld = held
        applyState(duration: held ? 0.06 : 0.18)
    }

    private func refreshAppearance() {
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        self.palette = palette
        let scale = window?.backingScaleFactor ?? 2
        glyphLayer.contentsScale = scale
        glyph = makeGlyph(palette.glyph, scale)
        selectedGlyph = makeGlyph(palette.selectedGlyph, scale)
        applyState(duration: nil)
    }

    private func applyState(duration: CFTimeInterval?) {
        guard let palette else { return }
        CATransaction.begin()
        if let duration {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        fillLayer.fillColor = palette.fill(selected: isSelected, hovered: isHovered, held: isHeld)
        glyphLayer.contents = isSelected ? selectedGlyph : glyph
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let scale = isHeld && !reduceMotion ? Self.heldScale : 1
        contentLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
    }
}

// MARK: - Swatch

/// A colour dot. The current colour gets an accent ring around it, the same
/// accent that marks selection everywhere else in the viewer.
@MainActor
final class CaptureViewerSwatchView: NSView {
    private static let ringWidth: CGFloat = 2
    private static let dotInset: CGFloat = 4

    var onPress: (() -> Void)?
    private let color: CaptureViewerAnnotationColor
    private let ringLayer = CAShapeLayer()
    private let dotLayer = CAShapeLayer()
    private var isSelected = false
    private var isHovered = false
    private var isHeld = false

    init(color: CaptureViewerAnnotationColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        ringLayer.fillColor = nil
        ringLayer.lineWidth = Self.ringWidth
        layer?.addSublayer(ringLayer)
        dotLayer.fillColor = color.nsColor.cgColor
        layer?.addSublayer(dotLayer)
        toolTip = color.title
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(color.title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.frame = bounds
        ringLayer.path = CGPath(
            ellipseIn: bounds.insetBy(dx: Self.ringWidth / 2, dy: Self.ringWidth / 2),
            transform: nil
        )
        let dotBounds = CGRect(origin: .zero, size: bounds.insetBy(dx: Self.dotInset, dy: Self.dotInset).size)
        dotLayer.bounds = dotBounds
        dotLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        dotLayer.path = CGPath(ellipseIn: dotBounds, transform: nil)
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyState(duration: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyState(duration: nil)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; applyState(duration: 0.12) }
    override func mouseExited(with event: NSEvent) { isHovered = false; applyState(duration: 0.12) }

    override func mouseDown(with event: NSEvent) { isHeld = true; applyState(duration: 0.06) }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isHeld = false
        applyState(duration: 0.18)
        if inside { onPress?() }
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        isSelected = selected
        setAccessibilityValue(selected)
        applyState(duration: animated ? 0.16 : nil)
    }

    private func applyState(duration: CFTimeInterval?) {
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        CATransaction.begin()
        if let duration {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        // Hover previews the ring faintly; the chosen colour gets the accent.
        ringLayer.strokeColor = isSelected
            ? palette.accent.cgColor
            : palette.neutral.withAlphaComponent(isHovered ? 0.18 : 0).cgColor
        // A hairline keeps white (and black, in dark mode) dots visible.
        dotLayer.strokeColor = (isDark ? NSColor.white : NSColor.black)
            .withAlphaComponent(0.14).cgColor
        dotLayer.lineWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let scale: CGFloat = isHeld && !reduceMotion ? 0.86 : 1
        dotLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
    }
}

// MARK: - Glyphs

@MainActor
enum CaptureViewerOptionGlyphs {
    /// Symbol and title side by side, in the same font as the tool popovers.
    static func label(_ title: String, symbol: String, color: NSColor, scale: CGFloat) -> CGImage? {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let text = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(configuration)
        let symbolSize = image?.size ?? .zero
        let textSize = text.size()
        let gap: CGFloat = image == nil ? 0 : 6
        let size = CGSize(
            width: ceil(symbolSize.width + gap + textSize.width),
            height: ceil(max(symbolSize.height, textSize.height))
        )
        return render(size: size, scale: scale) {
            image?.draw(in: CGRect(
                x: 0,
                y: (size.height - symbolSize.height) / 2,
                width: symbolSize.width,
                height: symbolSize.height
            ))
            text.draw(at: CGPoint(x: symbolSize.width + gap, y: (size.height - textSize.height) / 2))
        }
    }

    /// A short rounded stroke at the given weight.
    static func stroke(thickness: CGFloat, color: NSColor, scale: CGFloat) -> CGImage? {
        let height = min(thickness, 10)
        let size = CGSize(width: 26, height: 12)
        return render(size: size, scale: scale) {
            color.setFill()
            NSBezierPath(
                roundedRect: CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height),
                xRadius: height / 2,
                yRadius: height / 2
            ).fill()
        }
    }

    private static func render(size: CGSize, scale: CGFloat, draw: () -> Void) -> CGImage? {
        guard size.width > 0, size.height > 0,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: Int((size.width * scale).rounded(.up)),
                  pixelsHigh: Int((size.height * scale).rounded(.up)),
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}
