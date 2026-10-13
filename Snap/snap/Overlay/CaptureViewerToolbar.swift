//
//  CaptureViewerToolbar.swift
//  snap
//
//  Tool keys in the capture viewer's bottom bar: quiet rounded tiles with a
//  subtle hover, a small press-in while held, and an accent tint for the
//  chosen tool. They behave like a toggleable radio group: picking a tool
//  releases the previous one, and picking the chosen tool again clears it.
//  Photos and videos each have their own row of keys. Play/Pause is an
//  action rather than a tool: pressing it plays or pauses, and it never
//  stays chosen. A video's Markup key swaps its row for the markup tools
//  (with a key back to the video tools), the keys trading places in a
//  quick spring.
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
    // Video editing. Play/Pause, Cut, Keyframe and Snapshot act on the spot;
    // the rest can be chosen, by click or shortcut, ahead of what they do.
    case playPause
    case cut
    case keyframe
    case speed
    case volume
    case snapshot
    /// Swaps a video's keys for the markup tools, and back.
    case markup
    case markupDone

    static let photoTools: [CaptureViewerTool] = [.select, .crop, .draw, .arrow, .text, .shape, .highlight]
    static let videoTools: [CaptureViewerTool] = [.playPause, .cut, .keyframe, .speed, .volume, .markup, .crop, .snapshot]
    /// Sound alone: the video's keys that work without frames.
    static let audioTools: [CaptureViewerTool] = [.playPause, .cut, .keyframe, .speed, .volume]
    /// Drawing on a video: the photo's markup tools, less Crop.
    static let videoMarkupTools: [CaptureViewerTool] = [.markupDone, .select, .draw, .arrow, .text, .shape, .highlight]
    /// The most keys a row has, for the narrowest window.
    static let mostTools = max(photoTools.count, videoTools.count, videoMarkupTools.count)

    /// Presses do something on the spot instead of choosing a tool.
    var isAction: Bool { [.playPause, .cut, .keyframe, .snapshot, .markup, .markupDone].contains(self) }

    var symbolName: String {
        switch self {
        case .select: return "pointer.arrow.ipad.rays"
        case .crop: return "crop"
        case .draw: return "scribble.variable"
        case .arrow: return "arrow.up.right"
        case .text: return "character.cursor.ibeam"
        case .shape: return "square.on.circle"
        case .highlight: return "highlighter"
        case .playPause: return "play.fill"
        case .cut: return "scissors"
        case .keyframe: return "diamond"
        case .speed: return "gauge.with.dots.needle.67percent"
        case .volume: return "speaker.wave.2"
        case .snapshot: return "camera"
        case .markup: return "pencil.and.scribble"
        case .markupDone: return "chevron.backward"
        }
    }

    /// Name/shortcut pairs for the hover popover. The Arrow key covers both
    /// of its styles, and the Shape key the shapes that have a letter.
    var hints: [(title: String, shortcut: String)] {
        switch self {
        case .arrow: return CaptureViewerLineStyle.allCases.map { ($0.title, $0.shortcut) }
        case .shape:
            return CaptureViewerShapeKind.allCases.compactMap { kind in
                kind.shortcut.map { (kind.title, $0) }
            }
        default: return [(title, shortcut)]
        }
    }

    /// The tool among `tools` a plain letter picks, and the variant it
    /// switches to: A/L pick Arrow as an arrow or a line, R/O pick Shape as a
    /// rectangle or an oval. While the tool is chosen, its letters switch
    /// between variants.
    @MainActor
    static func forShortcut(
        _ key: String,
        in tools: [CaptureViewerTool]
    ) -> (tool: CaptureViewerTool, applyVariant: (() -> Void)?)? {
        let settings = CaptureViewerMarkupSettingsStore.shared
        if tools.contains(.arrow), let style = CaptureViewerLineStyle.allCases.first(where: { $0.shortcut == key }) {
            return (.arrow, { settings.arrow.style = style })
        }
        if tools.contains(.shape), let kind = CaptureViewerShapeKind.allCases.first(where: { $0.shortcut == key }) {
            return (.shape, { settings.shape.kind = kind })
        }
        return tools.first { $0.shortcut == key }.map { ($0, nil) }
    }

    /// The tool whose options style this kind of markup.
    static func forMarkup(_ kind: CaptureViewerAnnotationKind) -> CaptureViewerTool {
        switch kind {
        case .arrow, .line: return .arrow
        case .text: return .text
        case .freehand: return .draw
        case .highlight: return .highlight
        case .rectangle, .roundedRectangle, .oval, .triangle: return .shape
        }
    }

    /// Single-key shortcut, pressed with no modifiers while the viewer is key.
    var shortcut: String {
        switch self {
        case .select: return "S"
        case .crop: return "C"
        case .draw: return "D"
        case .arrow: return "A"
        case .text: return "T"
        case .shape: return "R"
        case .highlight: return "H"
        case .playPause: return "K"
        case .cut: return "B"
        case .keyframe: return "F"
        case .speed: return "R"
        case .volume: return "V"
        case .snapshot: return "S"
        case .markup, .markupDone: return "M"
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
        case .playPause: return "Play/Pause"
        case .cut: return "Cut"
        case .keyframe: return "Keyframe"
        case .speed: return "Speed"
        case .volume: return "Volume"
        case .snapshot: return "Snapshot"
        case .markup: return "Markup"
        case .markupDone: return "Video Tools"
        }
    }
}

// MARK: - Layers

/// The bottom tool strip, in window coordinates (origin bottom-left).
@MainActor
final class CaptureViewerToolbarLayer: CALayer {
    private(set) var tools: [CaptureViewerTool] = []
    private(set) var keyLayers: [CaptureViewerToolKeyLayer] = []
    private var keyFrames: [CGRect] = []
    private(set) var selectedIndex: Int?
    private var layout: CaptureViewerLayout?
    private var windowWidth: CGFloat = 0
    private var allowsCompression = false

    /// Photos start on Select; videos start with nothing chosen.
    init(layout: CaptureViewerLayout, tools: [CaptureViewerTool], appearance: NSAppearance, scale: CGFloat) {
        self.layout = layout
        self.tools = tools
        super.init()
        let windowWidth = layout.minimumWindowSize.width
        self.windowWidth = windowWidth
        let frames = layout.toolButtonFrames(inWindowOfWidth: windowWidth, count: tools.count)
        bounds = CGRect(x: 0, y: 0, width: windowWidth, height: layout.bottomBarHeight)
        contentsScale = scale
        for (index, frame) in frames.enumerated() where index < tools.count {
            let key = CaptureViewerToolKeyLayer(
                tool: tools[index],
                radii: layout.toolButtonCornerRadii(at: index, count: tools.count),
                scale: scale
            )
            key.setKeyFrame(frame)
            key.updateAppearance(appearance)
            addSublayer(key)
            keyLayers.append(key)
            keyFrames.append(frame)
        }
        select(tools.firstIndex(of: .select), animated: false)
        // Both the window's strip and the flight copy start on the saved variants.
        updateVariantSymbols(animated: false)
    }

    /// Trades the keys for `newTools`: the old ones shrink away as the new
    /// ones spring up in their place, one after another from the left.
    /// Select is chosen if there is one.
    func replaceTools(_ newTools: [CaptureViewerTool], appearance: NSAppearance, animated: Bool) {
        guard let layout, newTools != tools else { return }
        let oldKeys = keyLayers
        tools = newTools
        keyLayers = []
        selectedIndex = nil
        let scale = contentsScale
        let frames = layout.toolButtonFrames(
            inWindowOfWidth: windowWidth,
            allowsCompression: allowsCompression,
            count: newTools.count
        )
        for (index, frame) in frames.enumerated() {
            let key = CaptureViewerToolKeyLayer(
                tool: newTools[index],
                radii: layout.toolButtonCornerRadii(at: index, count: newTools.count),
                scale: scale
            )
            key.setKeyFrame(frame)
            key.updateAppearance(appearance)
            addSublayer(key)
            keyLayers.append(key)
        }
        keyFrames = frames
        select(newTools.firstIndex(of: .select), animated: false)
        updateVariantSymbols(animated: false)
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            oldKeys.forEach { $0.removeFromSuperlayer() }
            return
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeIn))
        CATransaction.setCompletionBlock { oldKeys.forEach { $0.removeFromSuperlayer() } }
        for key in oldKeys {
            key.opacity = 0
            key.transform = CATransform3DMakeScale(0.82, 0.82, 1)
        }
        CATransaction.commit()
        for (index, key) in keyLayers.enumerated() {
            let begin = key.convertTime(CACurrentMediaTime(), from: nil) + 0.06 + Double(index) * 0.022
            let grow = CASpringAnimation(perceptualDuration: 0.32, bounce: 0.32)
            grow.keyPath = "transform.scale"
            grow.fromValue = 0.82
            grow.toValue = 1
            grow.duration = grow.settlingDuration
            grow.beginTime = begin
            grow.fillMode = .backwards
            key.add(grow, forKey: "tool-key-swap-scale")
            let fade = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.16
            fade.beginTime = begin
            fade.fillMode = .backwards
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            key.add(fade, forKey: "tool-key-swap-opacity")
        }
    }

    /// Arrow and Shape keys show their current variant.
    func updateVariantSymbols(animated: Bool) {
        let settings = CaptureViewerMarkupSettingsStore.shared
        setSymbolName(settings.arrow.style.symbolName, for: .arrow, animated: animated)
        setSymbolName(settings.shape.kind.symbolName, for: .shape, animated: animated)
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

    /// Spreads the keys across a window of `windowWidth`.
    func layoutKeys(forWindowWidth windowWidth: CGFloat, allowsCompression: Bool = false) {
        self.windowWidth = windowWidth
        self.allowsCompression = allowsCompression
        applyKeyLayout(animated: false)
    }

    /// Moves every key to its frame and corner shape for the current width
    /// and selection, springing there when `animated`.
    private func applyKeyLayout(animated: Bool) {
        guard let layout else { return }
        let frames = layout.toolButtonFrames(
            inWindowOfWidth: windowWidth,
            selectedIndex: selectedIndex,
            allowsCompression: allowsCompression,
            count: tools.count
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bounds = CGRect(x: 0, y: 0, width: windowWidth, height: layout.bottomBarHeight)
        CATransaction.commit()
        for (index, (key, frame)) in zip(keyLayers, frames).enumerated() {
            key.update(
                frame: frame,
                radii: layout.toolButtonCornerRadii(at: index, selectedIndex: selectedIndex, count: tools.count),
                animated: animated
            )
        }
        keyFrames = frames
    }

    /// Grows the keys with a window whose width animates between the two
    /// values. Key frames are linear in the window width, so animating each
    /// one with the window's own curve keeps them locked to its edges.
    func animateKeys(
        fromWindowWidth startWidth: CGFloat,
        toWindowWidth endWidth: CGFloat,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        guard let layout else { return }
        let startFrames = layout.toolButtonFrames(
            inWindowOfWidth: startWidth,
            selectedIndex: selectedIndex,
            allowsCompression: true,
            count: tools.count
        )
        layoutKeys(forWindowWidth: endWidth, allowsCompression: true)
        for (key, (startFrame, endFrame)) in zip(keyLayers, zip(startFrames, keyFrames)) {
            key.animateKeyFrame(from: startFrame, to: endFrame, duration: duration, timing: timing)
        }
    }

    /// Hit-tests against the resting frames so a key shrinking while it is
    /// held never changes which key is under the pointer.
    func keyIndex(at point: CGPoint) -> Int? {
        keyFrames.firstIndex { $0.contains(point) }
    }

    func keyFrame(at index: Int) -> CGRect? {
        keyFrames.indices.contains(index) ? keyFrames[index] : nil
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
        applyKeyLayout(animated: animated)
    }

    func setSymbolName(_ name: String, for tool: CaptureViewerTool, animated: Bool) {
        guard let index = tools.firstIndex(of: tool),
              keyLayers.indices.contains(index) else { return }
        keyLayers[index].setSymbolName(name, animated: animated)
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
    private var symbolName: String
    private var radii: CaptureViewerLayout.CornerRadii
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
        symbolName = tool.symbolName
        self.radii = radii
        self.scale = scale
        super.init()
        contentsScale = scale
        fillLayer.contentsScale = scale
        // Both sublayers are pinned at the key's origin, so resizing the key
        // only changes their bounds and the path; nothing needs re-centring.
        fillLayer.anchorPoint = .zero
        fillLayer.position = .zero
        addSublayer(fillLayer)
        glyphLayer.anchorPoint = .zero
        glyphLayer.position = .zero
        glyphLayer.contentsGravity = .center
        glyphLayer.contentsScale = scale
        addSublayer(glyphLayer)
    }

    override init(layer: Any) {
        guard let key = layer as? CaptureViewerToolKeyLayer else {
            fatalError("Unexpected layer copy")
        }
        tool = key.tool
        symbolName = key.symbolName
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
        fillLayer.bounds = bounds
        fillLayer.path = captureViewerRoundedPath(bounds, radii: radii)
        glyphLayer.bounds = bounds
        CATransaction.commit()
    }

    /// Moves the key to `frame` with `radii`. When animated, it springs
    /// there from wherever it currently is on screen, so quick successive
    /// selections carry their momentum instead of jumping.
    func update(
        frame: CGRect,
        radii newRadii: CaptureViewerLayout.CornerRadii,
        animated: Bool
    ) {
        let targetBounds = CGRect(origin: .zero, size: frame.size)
        let targetPosition = CGPoint(x: frame.midX, y: frame.midY)
        guard targetBounds != bounds || targetPosition != position || newRadii != radii else {
            return
        }
        let fromBounds = presentation()?.bounds ?? bounds
        let fromPosition = presentation()?.position ?? position
        let fromPath = fillLayer.presentation()?.path ?? fillLayer.path
        let fromGlyphBounds = glyphLayer.presentation()?.bounds ?? glyphLayer.bounds
        radii = newRadii
        setKeyFrame(frame)
        guard animated,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        let spring = captureViewerKeySpring
        add(
            spring(#keyPath(CALayer.bounds), NSValue(rect: fromBounds), NSValue(rect: bounds)),
            forKey: "tool-key-spring-bounds"
        )
        add(
            spring(
                #keyPath(CALayer.position),
                NSValue(point: fromPosition),
                NSValue(point: position)
            ),
            forKey: "tool-key-spring-position"
        )
        fillLayer.add(
            spring("path", fromPath, fillLayer.path),
            forKey: "tool-key-spring-path"
        )
        glyphLayer.add(
            spring(
                #keyPath(CALayer.bounds),
                NSValue(rect: fromGlyphBounds),
                NSValue(rect: glyphLayer.bounds)
            ),
            forKey: "tool-key-spring-glyph"
        )
    }

    /// Sets the resting frame without disturbing the held-down scale.
    func setKeyFrame(_ frame: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bounds = CGRect(origin: .zero, size: frame.size)
        position = CGPoint(x: frame.midX, y: frame.midY)
        CATransaction.commit()
        layoutIfNeeded()
    }

    func animateKeyFrame(
        from startFrame: CGRect,
        to endFrame: CGRect,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        func animation(_ keyPath: String, _ from: Any, _ to: Any) -> CABasicAnimation {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.timingFunction = timing
            return animation
        }
        let startBounds = CGRect(origin: .zero, size: startFrame.size)
        let endBounds = CGRect(origin: .zero, size: endFrame.size)
        // The group carries the curve; its parts run straight through it,
        // as the window's own flight does. (Easing them as well would ease
        // twice, racing the keys out past the window's edge.)
        let frameParts = [
            animation(
                #keyPath(CALayer.bounds),
                NSValue(rect: startBounds),
                NSValue(rect: endBounds)
            ),
            animation(
                #keyPath(CALayer.position),
                NSValue(point: CGPoint(x: startFrame.midX, y: startFrame.midY)),
                NSValue(point: CGPoint(x: endFrame.midX, y: endFrame.midY))
            ),
        ]
        frameParts.forEach { $0.timingFunction = nil }
        let group = CAAnimationGroup()
        group.animations = frameParts
        group.duration = duration
        group.timingFunction = timing
        add(group, forKey: "tool-key-frame")
        fillLayer.add(
            animation(
                "path",
                captureViewerRoundedPath(startBounds, radii: radii),
                captureViewerRoundedPath(endBounds, radii: radii)
            ),
            forKey: "tool-key-path"
        )
        glyphLayer.add(
            animation(
                #keyPath(CALayer.bounds),
                NSValue(rect: startBounds),
                NSValue(rect: endBounds)
            ),
            forKey: "tool-key-glyph"
        )
    }

    func updateAppearance(_ appearance: NSAppearance) {
        palette = CaptureViewerToolKeyPalette(appearance: appearance)
        refreshGlyphs(animated: false)
    }

    /// Lets a key show its tool's current variant, e.g. Arrow drawn as Line.
    func setSymbolName(_ name: String, animated: Bool) {
        guard symbolName != name else { return }
        symbolName = name
        refreshGlyphs(animated: animated)
    }

    private func refreshGlyphs(animated: Bool) {
        guard let palette else { return }
        glyph = Self.glyph(symbolName, title: tool.title, color: palette.glyph, scale: scale)
        selectedGlyph = Self.glyph(
            symbolName,
            title: tool.title,
            color: palette.selectedGlyph,
            scale: scale
        )
        applyState(duration: animated ? 0.16 : nil)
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
        _ symbolName: String,
        title: String,
        color: NSColor,
        scale: CGFloat
    ) -> CGImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let symbol = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: title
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

/// Shared by the toolbar keys and the tool option tiles.
struct CaptureViewerToolKeyPalette {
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

/// The spring a tool key moves and resizes with as it's chosen; anything
/// that should feel like one of those keys uses it.
func captureViewerKeySpring(_ keyPath: String, from: Any?, to: Any?) -> CASpringAnimation {
    let spring = CASpringAnimation(perceptualDuration: 0.25, bounce: 0.38)
    spring.keyPath = keyPath
    spring.fromValue = from
    spring.toValue = to
    spring.duration = spring.settlingDuration
    return spring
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
    private let toolPopover = CaptureViewerToolTip()
    private var optionsPopover: NSPopover?
    private var optionsTool: CaptureViewerTool?

    /// Called whenever the user picks or clears a tool, and again when a tool
    /// with options is picked while already selected, to reopen them.
    var onSelectionChange: ((CaptureViewerTool?) -> Void)?
    /// An action key (Play/Pause) was pressed, by click or shortcut.
    var onAction: ((CaptureViewerTool) -> Void)?

    /// The keys in this toolbar, left to right.
    var tools: [CaptureViewerTool] { stripLayer.tools }

    /// Shows another symbol on a key, e.g. Play/Pause following playback.
    func setSymbolName(_ name: String, for tool: CaptureViewerTool) {
        stripLayer.setSymbolName(name, for: tool, animated: true)
    }
    /// Tools with an options popover: choosing them again reopens it rather
    /// than clearing the selection. Escape clears instead.
    var toolsWithOptions: Set<CaptureViewerTool> = []

    var selectedTool: CaptureViewerTool? {
        stripLayer.selectedIndex.map { tools[$0] }
    }
    /// A clicked key keeps its tooltip hidden until the pointer moves on.
    private var toolTipSuppressedIndex: Int?
    /// Tools that don't apply to this media (Crop, for videos); their keys
    /// fade back and ignore clicks and shortcuts.
    private var disabledTools: Set<CaptureViewerTool> = []

    init(layout: CaptureViewerLayout, tools: [CaptureViewerTool], scale: CGFloat) {
        stripLayer = CaptureViewerToolbarLayer(
            layout: layout,
            tools: tools,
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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidResignActive(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(markupSettingsDidChange(_:)),
            name: CaptureViewerMarkupSettingsStore.didChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        stripLayer.layoutKeys(forWindowWidth: newSize.width)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        stripLayer.updateAppearance(effectiveAppearance)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        if let newWindow {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidResignKey(_:)),
                name: NSWindow.didResignKeyNotification,
                object: newWindow
            )
        }
        if newWindow == nil {
            toolPopover.dismiss()
            closeOptions()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stripLayer.updateAppearance(effectiveAppearance)
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        closeOptions()
    }

    /// Focus moving into the popover itself is fine; anywhere else closes it.
    @objc private func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let popover = self.optionsPopover, popover.isShown else { return }
            let keyWindow = NSApp.keyWindow
            if keyWindow !== self.window,
               keyWindow !== popover.contentViewController?.view.window {
                self.closeOptions()
            }
        }
    }

    @objc private func markupSettingsDidChange(_ notification: Notification) {
        stripLayer.updateVariantSymbols(animated: true)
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
        toolTipSuppressedIndex = nil
        toolPopover.hover(over: nil, of: self)
        guard trackedKeyIndex == nil else { return }
        stripLayer.setHoveredIndex(nil)
    }

    // A key presses in while held and toggles on mouse up inside it.
    // Dragging off before letting go leaves the choice as it was.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = stripLayer.keyIndex(at: point) else { return }
        trackedKeyIndex = index
        toolTipSuppressedIndex = index
        toolPopover.dismiss()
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
            choose(index)
        }
        updateHover(with: event)
    }

    private func updateHover(with event: NSEvent) {
        guard trackedKeyIndex == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        let index = stripLayer.keyIndex(at: point)
        stripLayer.setHoveredIndex(index)
        if index != toolTipSuppressedIndex {
            toolTipSuppressedIndex = nil
        }
        // Shortcut hints stay quiet while a tool's options are open.
        let optionsShown = optionsPopover?.isShown == true
        let toolTipIndex = index == toolTipSuppressedIndex || optionsShown ? nil : index
        toolPopover.hover(
            over: toolTipIndex.flatMap { index in
                stripLayer.keyFrame(at: index).map { (tools[index], $0) }
            },
            of: self
        )
    }

    /// Shows a tool's options in a native popover hanging below its key,
    /// the mirror of the hover popover above it.
    func showOptions(_ controller: NSViewController, for tool: CaptureViewerTool) {
        closeOptions()
        guard let index = tools.firstIndex(of: tool),
              let frame = stripLayer.keyFrame(at: index),
              window != nil else { return }
        toolPopover.dismiss()
        let popover = NSPopover()
        popover.contentViewController = controller
        // Stays open while drawing and restyling on the canvas; closes when
        // the tool changes, on Escape, or when Snap leaves the foreground.
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.show(relativeTo: frame, of: self, preferredEdge: .minY)
        optionsPopover = popover
        optionsTool = tool
    }

    func closeOptions() {
        optionsPopover?.close()
        optionsPopover = nil
    }


    /// Closes the options and hover popovers at once, with no fade. A
    /// popover is a child of the viewer window, and while one is fading out
    /// the window server holds the viewer at its old frame, so this has to
    /// happen before the window animates to a new size.
    func dismissPopoversImmediately() {
        toolPopover.dismiss(animated: false)
        if let optionsPopover {
            optionsPopover.animates = false
            optionsPopover.close()
        }
        optionsPopover = nil
    }

    func isShowingOptions(for tool: CaptureViewerTool) -> Bool {
        shownOptionsTool == tool
    }

    /// Whose options are showing, which is not always the chosen tool: in
    /// Select, picked-up markup shows its own tool's options.
    var shownOptionsTool: CaptureViewerTool? {
        optionsPopover?.isShown == true ? optionsTool : nil
    }

    /// Swaps the row for `newTools` (Select chosen if it's there). Nothing
    /// is reported as chosen; the caller sets up for the new row itself.
    func setTools(_ newTools: [CaptureViewerTool], animated: Bool = true) {
        guard newTools != tools else { return }
        toolPopover.dismiss(animated: false)
        closeOptions()
        trackedKeyIndex = nil
        toolTipSuppressedIndex = nil
        disabledTools = []
        stripLayer.replaceTools(newTools, appearance: effectiveAppearance, animated: animated)
        if let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            stripLayer.setHoveredIndex(bounds.contains(point) ? stripLayer.keyIndex(at: point) : nil)
        }
    }

    func setEnabled(_ enabled: Bool, for tool: CaptureViewerTool) {
        guard let index = tools.firstIndex(of: tool),
              stripLayer.keyLayers.indices.contains(index) else { return }
        if enabled {
            disabledTools.remove(tool)
        } else {
            disabledTools.insert(tool)
        }
        stripLayer.keyLayers[index].opacity = enabled ? 1 : 0.35
    }

    /// Picks `tool` as if its key had been pressed, without toggling it off.
    func selectTool(_ tool: CaptureViewerTool) {
        guard let index = tools.firstIndex(of: tool),
              index != stripLayer.selectedIndex else { return }
        stripLayer.select(index, animated: true)
        onSelectionChange?(tool)
    }

    /// Escape: clears the chosen tool. Returns false when none was chosen.
    func clearSelection() -> Bool {
        guard stripLayer.selectedIndex != nil else { return false }
        stripLayer.select(nil, animated: true)
        onSelectionChange?(nil)
        return true
    }

    /// Clicking or pressing a tool's key. A plain tool toggles; a tool with
    /// options stays chosen and reopens its popover instead (say, after
    /// deleting what it had selected closed it). Clicking an open tool's key
    /// closes its popover; its shortcut leaves the popover open, so A/L and
    /// R/O can switch variants while it shows.
    private func choose(_ index: Int, viaShortcut: Bool = false) {
        let tool = tools[index]
        guard !disabledTools.contains(tool) else { return }
        if tool.isAction {
            onAction?(tool)
            return
        }
        guard index == stripLayer.selectedIndex else {
            stripLayer.select(index, animated: true)
            onSelectionChange?(tool)
            return
        }
        guard toolsWithOptions.contains(tool) else {
            stripLayer.select(nil, animated: true)
            onSelectionChange?(nil)
            return
        }
        if optionsPopover?.isShown == true, optionsTool == tool {
            if !viaShortcut { closeOptions() }
            return
        }
        onSelectionChange?(tool)
    }

    /// Picks the tool for a plain letter key, the same as clicking its key:
    /// it selects the tool, or clears it if it is already selected.
    func handleToolShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift, .function])
        guard modifiers.isEmpty,
              let characters = event.charactersIgnoringModifiers?.uppercased(),
              let match = CaptureViewerTool.forShortcut(characters, in: tools),
              let index = tools.firstIndex(of: match.tool),
              stripLayer.keyLayers.indices.contains(index) else { return false }
        guard !event.isARepeat else { return true }
        toolPopover.dismiss()
        stripLayer.setHeldIndex(index)
        match.applyVariant?()
        choose(index, viaShortcut: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.trackedKeyIndex == nil else { return }
            self.stripLayer.setHeldIndex(nil)
        }
        return true
    }
}

// MARK: - Tooltip

/// A native popover naming the hovered tool with its shortcut beside it.
/// It waits a moment before first appearing, then follows the pointer from
/// key to key straight away, like system tooltips do.
@MainActor
private final class CaptureViewerToolTip {
    private static let showDelay: TimeInterval = 0.5
    private static let hideGrace: TimeInterval = 0.15

    private let popover = NSPopover()
    private let controller = NSViewController()
    private let label = NSTextField(labelWithString: "")
    private var pendingShow: DispatchWorkItem?
    private var pendingHide: DispatchWorkItem?
    private var shownTool: CaptureViewerTool?

    init() {
        let container = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
        ])
        controller.view = container
        popover.contentViewController = controller
        popover.behavior = .applicationDefined
        popover.animates = true
    }

    /// `target` is the hovered tool and its key frame in `view`, or `nil`
    /// when the pointer is not over a key.
    func hover(over target: (tool: CaptureViewerTool, frame: CGRect)?, of view: NSView) {
        guard let target else {
            pendingShow?.cancel()
            pendingShow = nil
            guard popover.isShown, pendingHide == nil else { return }
            let hide = DispatchWorkItem { [weak self] in self?.dismiss() }
            pendingHide = hide
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideGrace, execute: hide)
            return
        }
        pendingHide?.cancel()
        pendingHide = nil
        if popover.isShown {
            show(target.tool, at: target.frame, of: view)
            return
        }
        pendingShow?.cancel()
        let show = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, view.window != nil else { return }
            self.pendingShow = nil
            self.show(target.tool, at: target.frame, of: view)
        }
        pendingShow = show
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.showDelay, execute: show)
    }

    func dismiss(animated: Bool = true) {
        pendingShow?.cancel()
        pendingShow = nil
        pendingHide?.cancel()
        pendingHide = nil
        shownTool = nil
        if popover.isShown {
            popover.animates = animated
            popover.close()
            popover.animates = true
        }
    }

    private func show(_ tool: CaptureViewerTool, at frame: CGRect, of view: NSView) {
        if shownTool != tool {
            shownTool = tool
            label.attributedStringValue = Self.text(for: tool)
            controller.preferredContentSize = controller.view.fittingSize
        }
        if popover.isShown {
            popover.positioningRect = frame
        } else {
            popover.show(relativeTo: frame, of: view, preferredEdge: .maxY)
        }
    }

    /// Title and shortcut share one font; only the shortcut's colour is
    /// quieter, so it reads as secondary.
    private static func text(for tool: CaptureViewerTool) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let text = NSMutableAttributedString()
        for (index, hint) in tool.hints.enumerated() {
            text.append(NSAttributedString(
                string: (index == 0 ? "" : "     ") + hint.title,
                attributes: [.font: font, .foregroundColor: NSColor.labelColor]
            ))
            text.append(NSAttributedString(
                string: "  " + hint.shortcut,
                attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
            ))
        }
        return text
    }
}
