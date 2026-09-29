//
//  CaptureViewerToolbar.swift
//  snap
//
//  Tool keys in the capture viewer's bottom bar: quiet rounded tiles with a
//  subtle hover, a small press-in while held, and an accent tint for the
//  chosen tool. They behave like a toggleable radio group: picking a tool
//  releases the previous one, and picking the chosen tool again clears it.
//  Choosing a tool does nothing else yet.
//
//  The whole strip is plain Core Animation layers so the viewer's opening
//  transition can fly an identical copy in with the window.
//

import AppKit
import QuartzCore

enum CaptureViewerTool: CaseIterable {
    case select
    case crop
    case draw
    case arrow
    case text
    case shape
    case highlight

    var symbolName: String {
        switch self {
        case .select: return "cursorarrow"
        case .crop: return "crop"
        case .draw: return "scribble.variable"
        case .arrow: return "arrow.up.right"
        case .text: return "textformat"
        case .shape: return "square.on.circle"
        case .highlight: return "highlighter"
        }
    }

    var title: String {
        switch self {
        case .select: return "Select"
        case .crop: return "Crop"
        case .draw: return "Draw"
        case .arrow: return "Arrow"
        case .text: return "Text"
        case .shape: return "Shape"
        case .highlight: return "Highlight"
        }
    }
}

// MARK: - Layers

/// The bottom tool strip, in window coordinates (origin bottom-left).
@MainActor
final class CaptureViewerToolbarLayer: CALayer {
    static let defaultTool: CaptureViewerTool? = .select

    private(set) var keyLayers: [CaptureViewerToolKeyLayer] = []
    private var keyFrames: [CGRect] = []
    private(set) var selectedIndex: Int?

    init(layout: CaptureViewerLayout, appearance: NSAppearance, scale: CGFloat) {
        super.init()
        let frames = layout.toolButtonFrames
        bounds = CGRect(
            x: 0,
            y: 0,
            width: (frames.last?.maxX ?? 0) + layout.padding,
            height: layout.bottomBarHeight
        )
        contentsScale = scale
        let tools = CaptureViewerTool.allCases
        for (index, frame) in frames.enumerated() where index < tools.count {
            let key = CaptureViewerToolKeyLayer(
                tool: tools[index],
                radii: layout.toolButtonCornerRadii(at: index),
                scale: scale
            )
            key.frame = frame
            key.updateAppearance(appearance)
            addSublayer(key)
            keyLayers.append(key)
            keyFrames.append(frame)
        }
        select(Self.defaultTool.flatMap { tools.firstIndex(of: $0) }, animated: false)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateAppearance(_ appearance: NSAppearance) {
        keyLayers.forEach { $0.updateAppearance(appearance) }
    }

    /// Hit-tests against the resting frames so a key shrinking while it is
    /// held never changes which key is under the pointer.
    func keyIndex(at point: CGPoint) -> Int? {
        keyFrames.firstIndex { $0.contains(point) }
    }

    func keyContains(_ index: Int, point: CGPoint) -> Bool {
        keyFrames.indices.contains(index) && keyFrames[index].contains(point)
    }

    /// Latches `index` and releases the previously chosen key; `nil` clears.
    func select(_ index: Int?, animated: Bool) {
        let index = index.flatMap { keyLayers.indices.contains($0) ? $0 : nil }
        guard index != selectedIndex else { return }
        if let selectedIndex {
            keyLayers[selectedIndex].setSelected(false, animated: animated)
        }
        selectedIndex = index
        if let index {
            keyLayers[index].setSelected(true, animated: animated)
        }
    }

    func setHoveredIndex(_ index: Int?) {
        for (keyIndex, key) in keyLayers.enumerated() {
            key.setHovered(keyIndex == index)
        }
    }

    func setHeldIndex(_ index: Int?) {
        for (keyIndex, key) in keyLayers.enumerated() {
            key.setHeld(keyIndex == index)
        }
    }
}

@MainActor
final class CaptureViewerToolKeyLayer: CALayer {
    private static let heldScale: CGFloat = 0.94

    let tool: CaptureViewerTool
    private let radii: CaptureViewerLayout.CornerRadii
    private let scale: CGFloat
    private let fillLayer = CAShapeLayer()
    private let glyphLayer = CALayer()
    private var palette: CaptureViewerToolKeyPalette?
    private var glyph: CGImage?
    private var selectedGlyph: CGImage?
    private(set) var isSelected = false
    private(set) var isHovered = false
    private(set) var isHeld = false

    init(tool: CaptureViewerTool, radii: CaptureViewerLayout.CornerRadii, scale: CGFloat) {
        self.tool = tool
        self.radii = radii
        self.scale = scale
        super.init()
        contentsScale = scale
        fillLayer.contentsScale = scale
        addSublayer(fillLayer)
        glyphLayer.contentsGravity = .center
        glyphLayer.contentsScale = scale
        addSublayer(glyphLayer)
    }

    override init(layer: Any) {
        guard let key = layer as? CaptureViewerToolKeyLayer else {
            fatalError("Unexpected layer copy")
        }
        tool = key.tool
        radii = key.radii
        scale = key.scale
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSublayers() {
        super.layoutSublayers()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.frame = bounds
        fillLayer.path = captureViewerRoundedPath(bounds, radii: radii)
        glyphLayer.frame = bounds
        CATransaction.commit()
    }

    func updateAppearance(_ appearance: NSAppearance) {
        let palette = CaptureViewerToolKeyPalette(appearance: appearance)
        self.palette = palette
        glyph = Self.glyph(for: tool, color: palette.glyph, scale: scale)
        selectedGlyph = Self.glyph(for: tool, color: palette.selectedGlyph, scale: scale)
        applyState(duration: nil)
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        applyState(duration: animated ? 0.16 : nil)
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        applyState(duration: 0.12)
    }

    /// Held while the mouse is down on the key: a quick press-in that
    /// springs back a little slower on release.
    func setHeld(_ held: Bool) {
        guard isHeld != held else { return }
        isHeld = held
        applyState(duration: held ? 0.06 : 0.18)
    }

    private func applyState(duration: CFTimeInterval?) {
        guard let palette else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        if let duration {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        fillLayer.fillColor = palette.fill(
            selected: isSelected,
            hovered: isHovered,
            held: isHeld
        )
        glyphLayer.contents = isSelected ? selectedGlyph : glyph
        let keyScale = isHeld && !reduceMotion ? Self.heldScale : 1
        transform = CATransform3DMakeScale(keyScale, keyScale, 1)
        CATransaction.commit()
    }

    private static func glyph(
        for tool: CaptureViewerTool,
        color: NSColor,
        scale: CGFloat
    ) -> CGImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let symbol = NSImage(
            systemSymbolName: tool.symbolName,
            accessibilityDescription: tool.title
        )?.withSymbolConfiguration(configuration) else { return nil }
        let size = symbol.size
        guard let rep = NSBitmapImageRep(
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
        symbol.draw(in: CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}

private struct CaptureViewerToolKeyPalette {
    let neutral: NSColor
    let accent: NSColor
    let restAlpha: CGFloat
    let selectedAlpha: CGFloat
    let glyph: NSColor
    let selectedGlyph: NSColor

    init(appearance: NSAppearance) {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var accent = NSColor.controlAccentColor
        appearance.performAsCurrentDrawingAppearance {
            accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
        }
        self.accent = accent
        selectedGlyph = accent
        if isDark {
            neutral = .white
            restAlpha = 0.07
            selectedAlpha = 0.28
            glyph = NSColor.white.withAlphaComponent(0.75)
        } else {
            neutral = .black
            restAlpha = 0.045
            selectedAlpha = 0.15
            glyph = NSColor(srgbRed: 0.24, green: 0.24, blue: 0.26, alpha: 0.82)
        }
    }

    func fill(selected: Bool, hovered: Bool, held: Bool) -> CGColor {
        let lift: CGFloat = held ? 0.07 : (hovered ? 0.035 : 0)
        return selected
            ? accent.withAlphaComponent(selectedAlpha + lift).cgColor
            : neutral.withAlphaComponent(restAlpha + lift).cgColor
    }
}

/// Rounded rectangle with independent corner radii, in a y-up space.
func captureViewerRoundedPath(
    _ rect: CGRect,
    radii: CaptureViewerLayout.CornerRadii
) -> CGPath {
    let limit = min(rect.width, rect.height) / 2
    func clamp(_ radius: CGFloat) -> CGFloat { max(0, min(radius, limit)) }
    let topLeft = clamp(radii.topLeft)
    let topRight = clamp(radii.topRight)
    let bottomRight = clamp(radii.bottomRight)
    let bottomLeft = clamp(radii.bottomLeft)
    let path = CGMutablePath()
    path.move(to: CGPoint(x: rect.minX + bottomLeft, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.maxX - bottomRight, y: rect.minY))
    path.addArc(
        tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
        tangent2End: CGPoint(x: rect.maxX, y: rect.minY + bottomRight),
        radius: bottomRight
    )
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - topRight))
    path.addArc(
        tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
        tangent2End: CGPoint(x: rect.maxX - topRight, y: rect.maxY),
        radius: topRight
    )
    path.addLine(to: CGPoint(x: rect.minX + topLeft, y: rect.maxY))
    path.addArc(
        tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
        tangent2End: CGPoint(x: rect.minX, y: rect.maxY - topLeft),
        radius: topLeft
    )
    path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + bottomLeft))
    path.addArc(
        tangent1End: CGPoint(x: rect.minX, y: rect.minY),
        tangent2End: CGPoint(x: rect.minX + bottomLeft, y: rect.minY),
        radius: bottomLeft
    )
    path.closeSubpath()
    return path
}

// MARK: - View

/// Hosts the tool strip in the real window and turns the pointer into
/// hover, hold and selection changes.
@MainActor
final class CaptureViewerToolbarView: NSView {
    private let stripLayer: CaptureViewerToolbarLayer
    private var trackedKeyIndex: Int?

    init(layout: CaptureViewerLayout, scale: CGFloat) {
        stripLayer = CaptureViewerToolbarLayer(
            layout: layout,
            appearance: NSApp.effectiveAppearance,
            scale: scale
        )
        super.init(frame: stripLayer.bounds)
        wantsLayer = true
        stripLayer.anchorPoint = .zero
        stripLayer.position = .zero
        layer?.addSublayer(stripLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Tools")
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(systemColorsDidChange(_:)),
            name: NSColor.systemColorsDidChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        stripLayer.updateAppearance(effectiveAppearance)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stripLayer.updateAppearance(effectiveAppearance)
    }

    /// Follows accent colour changes in System Settings.
    @objc private func systemColorsDidChange(_ notification: Notification) {
        stripLayer.updateAppearance(effectiveAppearance)
    }

    /// Only the keys take clicks; the gaps between them still drag the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        let local = convert(point, from: superview)
        return stripLayer.keyIndex(at: local) == nil ? nil : self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.activeInActiveApp, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override func mouseEntered(with event: NSEvent) { updateHover(with: event) }
    override func mouseMoved(with event: NSEvent) { updateHover(with: event) }

    override func mouseExited(with event: NSEvent) {
        guard trackedKeyIndex == nil else { return }
        stripLayer.setHoveredIndex(nil)
    }

    // A key presses in while held and toggles on mouse up inside it.
    // Dragging off before letting go leaves the choice as it was.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = stripLayer.keyIndex(at: point) else { return }
        trackedKeyIndex = index
        stripLayer.setHeldIndex(index)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let index = trackedKeyIndex else { return }
        let point = convert(event.locationInWindow, from: nil)
        let inside = stripLayer.keyContains(index, point: point)
        stripLayer.setHeldIndex(inside ? index : nil)
        stripLayer.setHoveredIndex(inside ? index : nil)
    }

    override func mouseUp(with event: NSEvent) {
        guard let index = trackedKeyIndex else { return }
        trackedKeyIndex = nil
        stripLayer.setHeldIndex(nil)
        let point = convert(event.locationInWindow, from: nil)
        if stripLayer.keyContains(index, point: point) {
            stripLayer.select(index == stripLayer.selectedIndex ? nil : index, animated: true)
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
        updateHover(with: event)
    }

    private func updateHover(with event: NSEvent) {
        guard trackedKeyIndex == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        stripLayer.setHoveredIndex(stripLayer.keyIndex(at: point))
    }
}
