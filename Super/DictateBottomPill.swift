import AppKit
import SharedUI
import QuartzCore

/// Shared surface for the dictation pill variants hosted by the presenter.
@MainActor
protocol DictatePillContentView: NSView {
    func start(levelSource: DictateAudioLevelSource)
    func measureFirstVisibleFrame(_ handler: @escaping (CFTimeInterval) -> Void)
    func latchRecording(onResize: @escaping (CGSize) -> Void)
    func beginProcessing(onResize: @escaping (CGSize) -> Void)
    /// Morphs the pill to say the transcript was copied instead of pasted.
    /// Returns how long the morph takes, or nil when this pill has no copied
    /// state (the presenter then just dismisses it).
    func showCopied() -> CFTimeInterval?
    func stop()
}

extension DictatePillContentView {
    func showCopied() -> CFTimeInterval? { nil }

    /// A quick, subtle swell of the whole pill (to 103% and back) about its
    /// center, when the cleanup this release will use is ready (the Modal
    /// worker, or the Cerebras prompt warm-up).
    func bump() {
        guard let layer else { return }
        // The transform applies about the layer's anchor point, which is the
        // corner for a layer-backed view; this moves it to the center.
        let center = CGPoint(
            x: layer.bounds.width * (0.5 - layer.anchorPoint.x),
            y: layer.bounds.height * (0.5 - layer.anchorPoint.y)
        )
        func scaled(_ scale: CGFloat) -> NSValue {
            var transform = CATransform3DMakeTranslation(center.x, center.y, 0)
            transform = CATransform3DScale(transform, scale, scale, 1)
            transform = CATransform3DTranslate(transform, -center.x, -center.y, 0)
            return NSValue(caTransform3D: transform)
        }
        let animation = CAKeyframeAnimation(keyPath: "sublayerTransform")
        animation.values = [scaled(1), scaled(1.03), scaled(1)]
        animation.keyTimes = [0, 0.35, 1]
        animation.timingFunctions = [
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1),
        ]
        animation.duration = 0.32
        layer.add(animation, forKey: "bump")
    }
}

/// Raycast-style dictation pill that sits centered near the bottom of the
/// screen: square bars on a light capsule, cancel and confirm circles once
/// recording is latched hands-free, and a scanning highlight while the
/// transcript is processed. Its look and motion are `BottomPill`'s, shared
/// with Snap.
@MainActor
final class DictateBottomPillView: NSView, DictatePillContentView {
    private static let barCount = BottomPill.barCount
    /// Bars shown between the cancel and confirm circles when latched.
    private static let latchedBarCount = 12
    private static let pillHeight = BottomPill.height

    private static let recordingPillWidth = BottomPill.barsPillWidth
    /// Latched pills widen just enough to fit the circles, a control-inset
    /// gap on each side, and the latched bars.
    private static let latchedPillWidth = BottomPill.waveformWidth(
        barCount: latchedBarCount,
        barWidth: BottomPill.referenceBarWidth
    ) + (controlInset * 2 + controlDiameter) * 2
    /// Room around the capsule for its drop shadow.
    static let shadowMargin = BottomPill.shadowMargin
    /// Sized for the widest pill so widening never resizes the window.
    static let preferredSize = CGSize(
        width: max(recordingPillWidth, latchedPillWidth) + shadowMargin * 2,
        height: pillHeight + shadowMargin * 2
    )

    /// Latched controls sit with equal inset from the pill's top, bottom,
    /// and ends.
    private static let controlDiameter: CGFloat = 24
    private static let controlInset = (pillHeight - controlDiameter) / 2

    private static let maximumBarHeight = 28.0
    private static let pollInterval: CFTimeInterval = 0.05
    private static let heightTransitionDuration: CFTimeInterval = 0.02
    private static let latchTransitionDuration: CFTimeInterval = 0.22
    private static let widthTransitionDuration = BottomPill.widthTransitionDuration

    /// The copied morph: the waveform blurs out while the pill resizes and
    /// "Copied text" blurs in, overlapping so it reads as one motion.
    static let copiedMorphDuration = BottomPill.contentMorphDuration

    private let chrome = BottomPillChrome()
    private let bars = BottomPillBars()
    private let copiedLabel = BottomPillLabel(text: "Copied text")
    private let cancelControl = ControlLayers()
    private let confirmControl = ControlLayers()

    /// The cancel circle: discards the dictation, as Escape does.
    var onCancel: (() -> Void)?
    /// The confirm circle: ends hands-free recording and transcribes, as
    /// pressing the shortcut again does.
    var onConfirm: (() -> Void)?

    private enum Control { case cancel, confirm }
    private var hoveredControl: Control? {
        didSet { if hoveredControl != oldValue { applyColors() } }
    }
    private var trackingArea: NSTrackingArea?

    private var displayLink: CADisplayLink?
    private var levelSource: DictateAudioLevelSource?
    private var analyzer: DictateSpectrumAnalyzer?
    private var sampleBuffer: [Float] = []
    private var firstVisibleFrameHandler: ((CFTimeInterval) -> Void)?

    private var activeBarCount = DictateBottomPillView.barCount
    private var shaperState: DictateBottomWaveformShaper.State?
    private var nextPollTimestamp: CFTimeInterval = 0
    private var transitionStart: CFTimeInterval = 0
    private var transitionFrom: [Double]
    private var transitionTo: [Double]
    private var targetOpacities: [Double]
    private var displayedHeights: [Double]
    private var displayedOpacities: [Double]

    private var latchStart: CFTimeInterval?
    private var latchFromOpacities: [Double] = []
    private var controlProgress: Double = 0
    private var pillWidth = DictateBottomPillView.recordingPillWidth

    private var processingStart: CFTimeInterval?
    private var processingInitialHeights: [Double] = []
    private var processingInitialOpacities: [Double] = []
    private var processingInitialControlProgress: Double = 0
    private var processingInitialPillWidth = DictateBottomPillView.recordingPillWidth

    private var copiedStart: CFTimeInterval?
    private var copiedInitialPillWidth = DictateBottomPillView.recordingPillWidth

    init() {
        let restingHeights = Array(
            repeating: DictateBottomWaveformShaper.minimumHeight,
            count: Self.barCount
        )
        let restingOpacities = BottomPill.edgeOpacities(activeCount: Self.barCount)
        transitionFrom = restingHeights
        transitionTo = restingHeights
        displayedHeights = restingHeights
        targetOpacities = restingOpacities
        displayedOpacities = restingOpacities
        super.init(frame: CGRect(origin: .zero, size: Self.preferredSize))
        wantsLayer = true
        // The copied morph blurs layers with a Core Image filter.
        layerUsesCoreImageFilters = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        configureLayers()
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("Dictating")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutChrome()
        layoutBars()
        layoutCopied()
    }

    override func layout() {
        super.layout()
        layoutChrome()
        layoutBars()
        layoutCopied()
    }

    func start(levelSource: DictateAudioLevelSource) {
        guard processingStart == nil else { return }
        self.levelSource = levelSource
        nextPollTimestamp = 0
        ensureDisplayLink()
    }

    func measureFirstVisibleFrame(_ handler: @escaping (CFTimeInterval) -> Void) {
        firstVisibleFrameHandler = handler
        ensureDisplayLink()
    }

    func latchRecording(onResize: @escaping (CGSize) -> Void) {
        // The pill keeps its width: the outer bars make room for the
        // cancel and confirm circles.
        guard processingStart == nil, latchStart == nil else { return }
        latchStart = CACurrentMediaTime()
        latchFromOpacities = displayedOpacities
        setActiveBarCount(Self.latchedBarCount)
        ensureDisplayLink()
        setAccessibilityLabel("Dictating, recording locked")
    }

    func beginProcessing(onResize: @escaping (CGSize) -> Void) {
        guard processingStart == nil else { return }
        hoveredControl = nil
        levelSource = nil
        latchStart = nil
        processingInitialHeights = displayedHeights
        processingInitialOpacities = displayedOpacities
        processingInitialControlProgress = controlProgress
        processingInitialPillWidth = pillWidth
        processingStart = CACurrentMediaTime()
        ensureDisplayLink()
        setAccessibilityLabel("Processing dictation")
    }

    func showCopied() -> CFTimeInterval? {
        guard copiedStart == nil else { return nil }
        hoveredControl = nil
        levelSource = nil
        latchStart = nil
        copiedInitialPillWidth = pillWidth
        copiedStart = CACurrentMediaTime()
        // Filters only live for the morph, so recording never pays for them.
        bars.layer.filters = [BottomPill.blurFilter()]
        copiedLabel.layer.filters = [BottomPill.blurFilter()]
        ensureDisplayLink()
        setAccessibilityLabel("Copied to clipboard")
        NSAccessibility.post(
            element: self,
            notification: .announcementRequested,
            userInfo: [.announcement: "Copied text", .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
        return Self.copiedMorphDuration
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        levelSource = nil
        firstVisibleFrameHandler = nil
        latchStart = nil
        processingStart = nil
        copiedStart = nil
        shaperState = nil
    }

    // MARK: - Controls

    /// Clicks land only on the circles, and only while they are shown.
    private var controlsAreInteractive: Bool {
        processingStart == nil && controlProgress > 0.5
    }

    private func control(at point: CGPoint) -> Control? {
        guard controlsAreInteractive else { return nil }
        let radius = Self.controlDiameter / 2 + 2
        for (control, layers) in [(Control.cancel, cancelControl), (.confirm, confirmControl)] {
            let center = layers.container.position
            if hypot(point.x - center.x, point.y - center.y) <= radius { return control }
        }
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return control(at: local) == nil ? nil : self
    }

    // The panel never becomes key, so the first click must act.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        hoveredControl = control(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        hoveredControl = control(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        hoveredControl = nil
    }

    /// Acts on press, not release, so it feels as immediate as the keys.
    override func mouseDown(with event: NSEvent) {
        switch control(at: convert(event.locationInWindow, from: nil)) {
        case .cancel: onCancel?()
        case .confirm: onConfirm?()
        case nil: super.mouseDown(with: event)
        }
    }

    // MARK: - Frame loop

    private func ensureDisplayLink() {
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 60,
            maximum: 120,
            preferred: 120
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        if let handler = firstVisibleFrameHandler,
           let opacity = layer?.presentation()?.opacity,
           opacity > 0.001 {
            firstVisibleFrameHandler = nil
            handler(link.targetTimestamp)
        }

        let now = link.timestamp
        if let copiedStart {
            let elapsed = max(0, now - copiedStart)
            updateCopied(elapsed: elapsed)
            layoutBars()
            layoutControls()
            if elapsed >= Self.copiedMorphDuration {
                // Settled: nothing moves until the presenter dismisses it.
                bars.layer.filters = nil
                copiedLabel.layer.filters = nil
                link.invalidate()
                displayLink = nil
            }
            return
        }
        if let processingStart {
            updateProcessing(elapsed: max(0, now - processingStart))
        } else if levelSource != nil || latchStart != nil {
            updateRecording(at: now)
        } else if firstVisibleFrameHandler == nil {
            // Waiting dots are static until capture starts.
            link.invalidate()
            displayLink = nil
            return
        }
        layoutBars()
        layoutControls()
    }

    private func updateRecording(at now: CFTimeInterval) {
        if levelSource != nil, now >= nextPollTimestamp {
            nextPollTimestamp = now + Self.pollInterval
            poll(at: now)
        }
        let progress = min(1, max(0, (now - transitionStart) / Self.heightTransitionDuration))
        for index in displayedHeights.indices {
            displayedHeights[index] = transitionFrom[index]
                + (transitionTo[index] - transitionFrom[index]) * progress
        }

        guard let latchStart else {
            displayedOpacities = targetOpacities
            return
        }
        let linear = min(1, max(0, (now - latchStart) / Self.latchTransitionDuration))
        let eased = BottomPill.easeOut(linear)
        let widthProgress = BottomPill.swiftEase(
            min(1, max(0, (now - latchStart) / Self.widthTransitionDuration))
        )
        setPillWidth(
            Self.recordingPillWidth
                + (Self.latchedPillWidth - Self.recordingPillWidth) * widthProgress
        )
        for index in displayedOpacities.indices {
            displayedOpacities[index] = latchFromOpacities[index]
                + (targetOpacities[index] - latchFromOpacities[index]) * eased
        }
        // The circles pop in once the outer bars have mostly cleared.
        controlProgress = BottomPill.easeOut(min(1, max(0, (linear - 0.25) / 0.75)))
    }

    private func poll(at now: CFTimeInterval) {
        let state = DictateBottomWaveformShaper.advance(
            shaperState,
            levels: currentLevels(),
            barCount: activeBarCount,
            height: Self.maximumBarHeight
        )
        shaperState = state
        transitionFrom = displayedHeights
        var heights = Array(repeating: DictateBottomWaveformShaper.minimumHeight, count: Self.barCount)
        let offset = (Self.barCount - activeBarCount) / 2
        for (index, bar) in state.bars.enumerated() {
            heights[offset + index] = bar.height
        }
        transitionTo = heights
        transitionStart = now
    }

    /// Switches how many centered bars carry the waveform; the rest rest
    /// at the minimum height and fade out.
    private func setActiveBarCount(_ count: Int) {
        activeBarCount = count
        shaperState = nil
        targetOpacities = BottomPill.edgeOpacities(activeCount: count)
        let offset = (Self.barCount - count) / 2
        for index in transitionTo.indices where index < offset || index >= offset + count {
            transitionTo[index] = DictateBottomWaveformShaper.minimumHeight
        }
        transitionFrom = displayedHeights
        transitionStart = CACurrentMediaTime()
    }

    private func currentLevels() -> [Double] {
        guard let levelSource else { return [] }
        let sampleRate = levelSource.sampleRate
        if analyzer?.sampleRate != sampleRate {
            analyzer = DictateSpectrumAnalyzer(sampleRate: sampleRate)
            sampleBuffer = Array(repeating: 0, count: analyzer?.fftSize ?? 0)
        }
        guard let analyzer else { return [] }
        let status = sampleBuffer.withUnsafeMutableBufferPointer {
            levelSource.copyRecentSamples(into: $0)
        }
        guard status.hasAudio, status.isActive else { return [] }
        return analyzer.levels(from: sampleBuffer, barCount: activeBarCount)
    }

    /// Settles the bars into a short scanning shape across the full width
    /// and starts sweeping side to side straight away.
    private func updateProcessing(elapsed: CFTimeInterval) {
        let blend = 1 - BottomPill.easeOut(min(1, elapsed / BottomPill.settleDuration))
        let scan = BottomPill.scanFrame(elapsed: elapsed)
        for index in 0..<Self.barCount {
            displayedHeights[index] = processingInitialHeights[index] * blend
                + scan.heights[index] * (1 - blend)
            displayedOpacities[index] = processingInitialOpacities[index] * blend
                + scan.opacities[index] * (1 - blend)
        }
        controlProgress = processingInitialControlProgress * blend
        // A latched pill eases back to the recording width while it settles.
        let widthProgress = BottomPill.swiftEase(min(1, elapsed / Self.widthTransitionDuration))
        setPillWidth(
            processingInitialPillWidth
                + (Self.recordingPillWidth - processingInitialPillWidth) * widthProgress
        )
    }

    /// The waveform (frozen where processing left it) fades and blurs out,
    /// the capsule resizes to the label, and "Copied text" fades, unblurs, and
    /// scales up into place, the way the latched circles pop in.
    private func updateCopied(elapsed: CFTimeInterval) {
        let out = BottomPill.easeOut(min(1, elapsed / BottomPill.contentOutDuration))
        let into = BottomPill.easeOut(
            min(1, max(0, (elapsed - BottomPill.contentInDelay) / BottomPill.contentInDuration))
        )
        let widthProgress = BottomPill.swiftEase(min(1, elapsed / Self.widthTransitionDuration))
        controlProgress = 0
        setPillWidth(
            copiedInitialPillWidth
                + (copiedPillWidth - copiedInitialPillWidth) * widthProgress
        )
        let scale = 0.97 + 0.03 * into
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bars.layer.opacity = Float(1 - out)
        bars.layer.setValue(BottomPill.contentBlurRadius * out, forKeyPath: "filters.blur.inputRadius")
        copiedLabel.layer.opacity = Float(into)
        copiedLabel.layer.setValue(BottomPill.contentBlurRadius * (1 - into), forKeyPath: "filters.blur.inputRadius")
        copiedLabel.layer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
    }

    /// Fits the label, never wider than the panel the pill was sized for.
    private var copiedPillWidth: CGFloat {
        min(
            copiedLabel.pillWidth,
            bounds.width - Self.shadowMargin * 2
        )
    }

    // MARK: - Layers

    private final class ControlLayers {
        let container = CALayer()
        let circle = CAShapeLayer()
        let glyph = CAShapeLayer()

        init() {
            container.actions = ["bounds": NSNull(), "position": NSNull(), "opacity": NSNull(), "transform": NSNull()]
            circle.actions = ["path": NSNull(), "fillColor": NSNull()]
            glyph.actions = ["path": NSNull(), "strokeColor": NSNull()]
            glyph.fillColor = nil
            glyph.lineCap = .round
            glyph.lineJoin = .round
            container.addSublayer(circle)
            container.addSublayer(glyph)
            container.opacity = 0
        }
    }

    private var pillRect: CGRect {
        CGRect(
            x: (bounds.width - pillWidth) / 2,
            y: (bounds.height - Self.pillHeight) / 2,
            width: pillWidth,
            height: Self.pillHeight
        )
    }

    private func setPillWidth(_ width: CGFloat) {
        guard abs(width - pillWidth) > 0.001 else { return }
        pillWidth = width
        layoutChrome()
    }

    private var backingScale: CGFloat {
        max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    private func configureLayers() {
        guard let root = layer else { return }
        chrome.install(in: root)
        root.addSublayer(bars.layer)
        copiedLabel.layer.opacity = 0
        root.addSublayer(copiedLabel.layer)
        root.addSublayer(cancelControl.container)
        root.addSublayer(confirmControl.container)
        configureControlGlyphs()
        applyColors()
        layoutChrome()
        layoutBars()
        layoutControls()
        layoutCopied()
    }

    private func configureControlGlyphs() {
        let diameter = Self.controlDiameter
        let circleRect = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        for control in [cancelControl, confirmControl] {
            control.container.bounds = circleRect
            control.circle.frame = circleRect
            control.circle.path = CGPath(ellipseIn: circleRect, transform: nil)
            control.glyph.frame = circleRect
        }

        let crossHalf = diameter * 0.14
        let center = diameter / 2
        let cross = CGMutablePath()
        cross.move(to: CGPoint(x: center - crossHalf, y: center - crossHalf))
        cross.addLine(to: CGPoint(x: center + crossHalf, y: center + crossHalf))
        cross.move(to: CGPoint(x: center - crossHalf, y: center + crossHalf))
        cross.addLine(to: CGPoint(x: center + crossHalf, y: center - crossHalf))
        cancelControl.glyph.path = cross
        cancelControl.glyph.lineWidth = 1.5

        let check = CGMutablePath()
        check.move(to: CGPoint(x: diameter * 0.31, y: diameter * 0.50))
        check.addLine(to: CGPoint(x: diameter * 0.44, y: diameter * 0.37))
        check.addLine(to: CGPoint(x: diameter * 0.69, y: diameter * 0.63))
        confirmControl.glyph.path = check
        confirmControl.glyph.lineWidth = 1.75
    }

    private func layoutChrome() {
        chrome.layout(pillRect: pillRect, in: bounds, backingScale: backingScale)
    }

    private func layoutBars() {
        bars.layout(
            heights: displayedHeights,
            opacities: displayedOpacities,
            in: bounds,
            midY: pillRect.midY,
            backingScale: backingScale
        )
    }

    /// Centers the label in the pill; the scale transform runs
    /// about the layer's center, which is the pill's center.
    private func layoutCopied() {
        copiedLabel.layout(in: bounds, backingScale: backingScale)
    }

    private func layoutControls() {
        let rect = pillRect
        let offset = Self.controlInset + Self.controlDiameter / 2
        let scale = 0.72 + 0.28 * controlProgress
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cancelControl.container.position = CGPoint(x: rect.minX + offset, y: rect.midY)
        confirmControl.container.position = CGPoint(x: rect.maxX - offset, y: rect.midY)
        for control in [cancelControl, confirmControl] {
            control.container.opacity = Float(controlProgress)
            control.container.transform = CATransform3DMakeScale(scale, scale, 1)
        }
        CATransaction.commit()
    }

    private func applyColors() {
        let palette = BottomPillPalette(appearance: effectiveAppearance)
        let isDark = palette.isDark
        let fill = palette.fill
        let bar = palette.foreground
        chrome.apply(palette)
        bars.apply(palette)
        copiedLabel.apply(palette)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Cancel is a quiet tinted circle; confirm is the solid primary.
        // Hover darkens cancel a little and lightens confirm a little.
        let cancelAlpha: CGFloat = isDark
            ? (hoveredControl == .cancel ? 0.09 : 0.14)
            : (hoveredControl == .cancel ? 0.13 : 0.08)
        cancelControl.circle.fillColor = bar.withAlphaComponent(cancelAlpha).cgColor
        cancelControl.glyph.strokeColor = bar.cgColor
        confirmControl.circle.fillColor = (hoveredControl == .confirm
            ? bar.blended(withFraction: isDark ? 0.6 : 0.2, of: .white) ?? bar
            : bar).cgColor
        confirmControl.glyph.strokeColor = fill.cgColor
        CATransaction.commit()
    }
}
