import AppKit

/// Draws the wheel: a blurred ring and one translucent wedge per app. Everything spins and scales
/// together inside `rotor`.
final class AppWheelView: NSView {
    private let rotor = NSView()
    private let blur = NSVisualEffectView()
    private let artwork = NSView()

    private var highlightLayers: [CALayer] = []
    private let pointerCatcher = CAShapeLayer()
    private var scale: CGFloat = 2
    private var renderedIcons: [pid_t: CGImage] = [:]

    private enum Palette {
        /// Both sit on top of the blur. The band only needs enough shade to hold its shape over a
        /// white window.
        static let band = NSColor(white: 0, alpha: 0.06).cgColor
        static let wedge = NSColor(white: 1, alpha: 0.55).cgColor
        static let highlight = NSColor.white.cgColor
        static let label = NSColor(white: 0, alpha: 0.72).cgColor
    }

    /// A heavier, clearer blur than any public material offers.
    private enum Frost {
        static let blurRadius = 60.0
        static let saturation = 1.8
        static let wash = NSColor(white: 0.965, alpha: 0.15).cgColor
    }

    private enum Motion {
        static let startScale: CGFloat = 0.2
        /// Radians; positive is counter-clockwise, so the wheel turns clockwise into place.
        static let startRotation: CGFloat = 0.26
        static let stiffness: CGFloat = 720
        static let damping: CGFloat = 42
        static let highlightDuration: TimeInterval = 0.08
        static let switchScale: CGFloat = 0.95
        static let switchStiffness: CGFloat = 1400
        static let switchDamping: CGFloat = 30
        static let crossfadeDuration: TimeInterval = 0.1
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        rotor.wantsLayer = true
        addSubview(rotor)

        blur.blendingMode = .behindWindow
        blur.material = .hudWindow
        blur.state = .active
        blur.appearance = NSAppearance(named: .aqua)
        rotor.addSubview(blur)

        artwork.wantsLayer = true
        rotor.addSubview(artwork)

        // macOS sends the mouse through fully transparent pixels, which would include the hub.
        // This is too faint to see but makes the whole disc count as part of the window.
        pointerCatcher.fillColor = NSColor(white: 0, alpha: 0.005).cgColor
        layer?.insertSublayer(pointerCatcher, at: 0)

        addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    /// `crossfade` swaps the wedges in place on a wheel that's already showing.
    func configure(geometry: AppWheelGeometry, apps: [NSRunningApplication], scale: CGFloat, crossfade: Bool = false) {
        self.scale = scale
        let runningApps = Set(apps.map(\.processIdentifier))
        renderedIcons = renderedIcons.filter { runningApps.contains($0.key) }
        build(geometry: geometry, crossfade: crossfade) { [self] index, center in
            iconLayer(for: apps[index], index: index, center: center, geometry: geometry)
        }
    }

    /// Replaces the apps with `actions` for `app`, whose icon sits in the hub, with a crossfade.
    func configureActions(_ actions: [AppWheelAction], for app: NSRunningApplication, geometry: AppWheelGeometry) {
        build(geometry: geometry, crossfade: true) { [self] index, center in
            actionLayer(for: actions[index], index: index, center: center, geometry: geometry)
        }
        guard let canvas = artwork.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let size = min(geometry.holeRadius * 1.25, 64)
        let hub = CALayer()
        hub.frame = CGRect(x: (bounds.midX - size / 2).rounded(), y: (bounds.midY - size / 2).rounded(), width: size, height: size)
        hub.contentsScale = scale
        hub.contents = renderedIcon(for: app, size: size)
        canvas.addSublayer(hub)
        CATransaction.commit()
    }

    private func build(geometry: AppWheelGeometry, crossfade: Bool, content: (Int, CGPoint) -> CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        if !crossfade {
            // AppKit lays layer-backed views out from a bottom-left anchor; the rotor needs its
            // centre as the anchor so that it scales and spins around the cursor.
            rotor.layer?.removeAllAnimations()
            rotor.layer?.anchorPoint = .zero
            rotor.layer?.position = .zero
            rotor.frame = bounds
            blur.frame = rotor.bounds
            artwork.frame = rotor.bounds
            rotor.layer?.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            rotor.layer?.position = center

            blur.maskImage = Self.maskImage(for: geometry, in: bounds.size)
            pointerCatcher.position = center
            pointerCatcher.path = CGPath(ellipseIn: CGRect(x: -geometry.radius, y: -geometry.radius,
                                                           width: geometry.radius * 2, height: geometry.radius * 2), transform: nil)
        }

        guard let canvas = artwork.layer else { return }
        if crossfade {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = Motion.crossfadeDuration
            canvas.add(fade, forKey: kCATransition)
        }
        canvas.sublayers = nil
        highlightLayers = []

        let band = shapeLayer(path: geometry.platePath(), center: center)
        band.fillColor = Palette.band
        canvas.addSublayer(band)

        for index in 0..<geometry.count {
            let path = geometry.wedgePath(index: index)

            let wedge = shapeLayer(path: path, center: center)
            wedge.fillColor = Palette.wedge
            canvas.addSublayer(wedge)

            let highlight = shapeLayer(path: path, center: center)
            highlight.fillColor = Palette.highlight
            highlight.opacity = 0
            canvas.addSublayer(highlight)
            highlightLayers.append(highlight)

            canvas.addSublayer(content(index, center))
        }
    }

    /// A quick, slight squash and spring back, for when the wheel swaps what it shows.
    func playSwitchAnimation() {
        guard let layer = rotor.layer else { return }
        let animation = CASpringAnimation(keyPath: "transform.scale")
        animation.fromValue = Motion.switchScale
        animation.toValue = 1
        animation.stiffness = Motion.switchStiffness
        animation.damping = Motion.switchDamping
        animation.duration = animation.settlingDuration
        layer.add(animation, forKey: "scale")
    }

    func playOpenAnimation() {
        tuneFrost()
        // On the first opening, the blur's layers only appear once the window has been shown.
        DispatchQueue.main.async { [weak self] in self?.tuneFrost() }
        guard let layer = rotor.layer else { return }

        func spring(_ keyPath: String, from: CGFloat, to: CGFloat) -> CASpringAnimation {
            let animation = CASpringAnimation(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = to
            animation.stiffness = Motion.stiffness
            animation.damping = Motion.damping
            animation.duration = animation.settlingDuration
            return animation
        }

        layer.add(spring("transform.scale", from: Motion.startScale, to: 1), forKey: "scale")
        layer.add(spring("transform.rotation.z", from: Motion.startRotation, to: 0), forKey: "rotation")
    }

    /// Adjusts the layers inside `NSVisualEffectView`, which aren't public API. It only exists once
    /// the view is on screen and can be rebuilt, so this runs at every opening. If a future macOS
    /// arranges its layers differently, nothing matches and the wheel keeps the material's look.
    private func tuneFrost() {
        func tune(_ layer: CALayer) {
            if let filters = layer.filters {
                for case let filter as NSObject in filters where filter.responds(to: NSSelectorFromString("name")) {
                    switch filter.value(forKey: "name") as? String {
                    case "gaussianBlur": filter.setValue(Frost.blurRadius, forKey: "inputRadius")
                    case "colorSaturate": filter.setValue(Frost.saturation, forKey: "inputAmount")
                    default: break
                    }
                }
                layer.filters = filters
            } else if layer.compositingFilter == nil, type(of: layer) == CALayer.self,
                      let wash = layer.backgroundColor, wash.alpha > 0, wash.alpha < 1 {
                layer.backgroundColor = Frost.wash
            }
            layer.sublayers?.forEach(tune)
        }
        if let layer = blur.layer { tune(layer) }
    }

    func setHighlightedIndex(_ index: Int?) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(Motion.highlightDuration)
        for (layerIndex, layer) in highlightLayers.enumerated() {
            layer.opacity = layerIndex == index ? 1 : 0
        }
        CATransaction.commit()
    }

    private func shapeLayer(path: CGPath, center: CGPoint) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.position = center
        layer.path = path
        layer.fillRule = .evenOdd
        return layer
    }

    private func iconLayer(for app: NSRunningApplication, index: Int, center: CGPoint, geometry: AppWheelGeometry) -> CALayer {
        let size = geometry.iconSize
        let offset = geometry.iconCenter(ofWedge: index)
        let layer = CALayer()
        layer.frame = CGRect(x: (center.x + offset.x - size / 2).rounded(),
                             y: (center.y + offset.y - size / 2).rounded(),
                             width: size, height: size)
        layer.contentsScale = scale
        layer.contents = renderedIcon(for: app, size: size)
        return layer
    }

    private func actionLayer(for action: AppWheelAction, index: Int, center: CGPoint, geometry: AppWheelGeometry) -> CALayer {
        let offset = geometry.labelCenter(ofWedge: index)
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let width: CGFloat = 120
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let title = Self.title(action.title, fitting: geometry.wedgePath(index: index), at: offset,
                               font: font, lineHeight: lineHeight)
        let height = lineHeight * CGFloat(title.split(separator: "\n").count)

        let label = CATextLayer()
        label.frame = CGRect(x: (center.x + offset.x - width / 2).rounded(),
                             y: (center.y + offset.y - height / 2).rounded(),
                             width: width, height: height)
        label.contentsScale = scale
        label.string = title
        label.font = font
        label.fontSize = font.pointSize
        label.foregroundColor = Palette.label
        label.alignmentMode = .center
        return label
    }

    /// Room kept between an action's label and the edges of its wedge.
    private static let labelMargin: CGFloat = 6

    /// Breaks a title onto two lines when on one it would run into the edges of its wedge, as a
    /// long one does in a wedge that points sideways.
    private static func title(_ title: String, fitting wedge: CGPath, at center: CGPoint, font: NSFont,
                              lineHeight: CGFloat) -> String {
        let width = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        let box = CGRect(x: center.x - width / 2, y: center.y - lineHeight / 2, width: width, height: lineHeight)
            .insetBy(dx: -labelMargin, dy: -labelMargin)
        // The hub side of a wedge curves in, so the edges are checked along their length.
        var outline: [CGPoint] = []
        for step in stride(from: CGFloat(0), through: 1, by: 0.25) {
            let x = box.minX + box.width * step
            let y = box.minY + box.height * step
            outline += [CGPoint(x: x, y: box.minY), CGPoint(x: x, y: box.maxY),
                        CGPoint(x: box.minX, y: y), CGPoint(x: box.maxX, y: y)]
        }
        guard outline.contains(where: { !wedge.contains($0, using: .evenOdd) }) else { return title }
        let spaces = title.enumerated().filter { $0.element == " " }.map(\.offset)
        guard let middle = spaces.min(by: { abs($0 - title.count / 2) < abs($1 - title.count / 2) }) else { return title }
        var characters = Array(title)
        characters[middle] = "\n"
        return String(characters)
    }

    /// Icons are cached because drawing them is most of the work of opening the wheel.
    private func renderedIcon(for app: NSRunningApplication, size: CGFloat) -> CGImage? {
        let pixels = Int((size * scale).rounded(.up))
        if let cached = renderedIcons[app.processIdentifier], cached.width == pixels {
            return cached
        }
        let image = Self.drawIcon(for: app, pixels: pixels)
        renderedIcons[app.processIdentifier] = image
        return image
    }

    /// Draws the icon at its final pixel size. `NSRunningApplication.icon` reports a small nominal
    /// size, so handing it straight to a layer would pick a blurry representation.
    private static func drawIcon(for app: NSRunningApplication, pixels: Int) -> CGImage? {
        guard let icon = app.icon,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        icon.draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .sourceOver,
                  fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    private static func maskImage(for geometry: AppWheelGeometry, in size: CGSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.translateBy(x: rect.midX, y: rect.midY)
            context.addPath(geometry.platePath())
            context.setFillColor(NSColor.black.cgColor)
            context.fillPath(using: .evenOdd)
            return true
        }
    }
}

/// What the wheel offers for an app once a fifth finger taps down over it.
enum AppWheelAction: CaseIterable {
    case pinOnTop
    case unpinWindow
    case minimize
    case primaryScreen
    case quit
    case forceQuit

    var title: String {
        switch self {
        case .pinOnTop: "Pin on Top"
        case .unpinWindow: "Unpin Window"
        case .minimize: "Minimize"
        case .primaryScreen: "Primary Screen"
        case .quit: "Quit"
        case .forceQuit: "Force Quit"
        }
    }
}
