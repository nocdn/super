import AppKit
import QuartzCore
import SharedUI

enum CursorStatusPillDecoration {
    case plain
    case lineBreaks(preserves: Bool)
    case summedNumbers
}

/// Cursor-attached OCR and color feedback using Snap's existing pill chrome.
final class CursorStatusWindow: CursorFollowingPanel {
    private let pillView: CursorStatusPillView
    private var transitionLink: CADisplayLink?
    private var transition: (
        start: CFTimeInterval,
        duration: CFTimeInterval,
        size: CGSize,
        completion: @MainActor () -> Void
    )?
    // Matches Super's dictation waveform-to-spinner resize, without overshoot.
    private static let transitionCurve = CubicBezierDisplayCurve(
        firstControlPoint: .zero,
        secondControlPoint: CGPoint(x: 0.2, y: 1)
    )

    init(
        text: String,
        cursor: CGPoint,
        screenFrame: CGRect,
        decoration: CursorStatusPillDecoration,
        isRecognizing: Bool = false
    ) {
        let pillView = CursorStatusPillView(
            text: text,
            decoration: decoration,
            isRecognizing: isRecognizing
        )
        self.pillView = pillView
        super.init(
            hostedView: pillView,
            contentSize: pillView.intrinsicContentSize,
            cursor: cursor,
            screenFrame: screenFrame,
            configuration: CursorFollowingPanelConfiguration(
                followResponse: MotionSpec.cursorAttachmentFollowResponse,
                fadeInDuration: isRecognizing ? MotionSpec.ocrLoadingFadeIn : MotionSpec.ocrFadeIn,
                fadeOutDuration: isRecognizing ? MotionSpec.ocrLoadingFadeOut : MotionSpec.ocrFadeOut,
                fadeInCurve: isRecognizing ? .easeInOut : .easeOut,
                fadeOutCurve: isRecognizing ? .easeInOut : .easeIn
            )
        )
        WindowConfiguration.apply(.passive, to: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func fadeIn(completion: @escaping @MainActor @Sendable () -> Void) {
        present(completion: completion)
    }

    func fadeOut(completion: @escaping @MainActor @Sendable () -> Void) {
        stopTransition()
        pillView.stopAnimating()
        dismiss(completion: completion)
    }

    func stopTracking() {
        stopTransition()
        pillView.stopAnimating()
        stopFollowing()
    }

    func setSumFoundNumbers(_ foundNumbers: Bool) {
        pillView.setSumFoundNumbers(foundNumbers)
    }

    func showCopied(completion: @escaping @MainActor () -> Void = {}) {
        guard !pillView.isTerminalStatus else { return }
        let animates = pillView.isRecognizing
        pillView.showCopied()
        revealResult(animated: animates, completion: completion)
    }

    func showRecognitionFailed(completion: @escaping @MainActor () -> Void = {}) {
        let animates = pillView.isRecognizing || transition != nil
        pillView.showRecognitionFailed()
        revealResult(animated: animates, completion: completion)
        restorePresentedAppearance()
    }

    private func revealResult(animated: Bool, completion: @escaping @MainActor () -> Void) {
        stopTransition()
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            pillView.setResultVisibility(content: 1, spinner: 0)
            relayout(contentSize: pillView.intrinsicContentSize)
            completion()
            return
        }
        transition = (
            start: CACurrentMediaTime(),
            duration: MotionSpec.ocrStatusTransition,
            size: pillView.bounds.size,
            completion: completion
        )
        let link = pillView.displayLink(target: self, selector: #selector(transitionDidFire(_:)))
        transitionLink = link
        DisplayLinkSetup.install(link)
    }

    @objc private func transitionDidFire(_ link: CADisplayLink) {
        guard let transition else { return }
        updateResultTransition(elapsed: link.timestamp - transition.start)
    }

    func updateResultTransition(elapsed: CFTimeInterval) {
        guard let transition else { return }
        let progress = CGFloat(min(1, max(0, elapsed / transition.duration)))
        let eased = Self.transitionCurve.transform(progress)
        let target = pillView.intrinsicContentSize
        let size = CGSize(
            width: transition.size.width + (target.width - transition.size.width) * eased,
            height: transition.size.height + (target.height - transition.size.height) * eased
        )
        // Keep the native spinner's outgoing fade as short as Super's waveform
        // fade (30 ms); the result fades in over the entire 180 ms expansion.
        pillView.setResultVisibility(
            content: eased,
            spinner: 1 - Self.transitionCurve.transform(min(1, progress * 6))
        )
        relayout(contentSize: size, preservingLeadingEdge: true)
        guard progress >= 1 else { return }
        stopTransition()
        transition.completion()
    }

    private func stopTransition() {
        transitionLink?.invalidate()
        transitionLink = nil
        transition = nil
    }
}

private final class CursorStatusPillView: NSView {
    private static let symbolSize: CGFloat = 12
    /// Optical nudge so the heavier sum symbol sits with the "Copied" label.
    private static let sumSymbolYOffset: CGFloat = 1
    private static let contentSpacing: CGFloat = 4

    private static let defaultTextAttributes: [NSAttributedString.Key: Any] = [
        .font: MeasurementPillLayout.durationFont,
        .foregroundColor: MeasurementPillLayout.labelColor,
    ]
    private static let plainTextAttributes: [NSAttributedString.Key: Any] = [
        .font: MeasurementPillLayout.roundedFont,
        .foregroundColor: MeasurementPillLayout.labelColor,
    ]
    private static let failedTextAttributes: [NSAttributedString.Key: Any] = [
        .font: MeasurementPillLayout.durationFont,
        .foregroundColor: NSColor.systemRed,
    ]

    private var text: String
    private var textSize: CGSize
    private var textAttributes: [NSAttributedString.Key: Any]
    private let symbolView: NSImageView
    private let symbolClipView = NSView()
    private let progressIndicator = NSProgressIndicator(frame: .zero)
    private let sumsRecognizedNumbers: Bool
    private var symbolDescription: String
    private var showsSymbol: Bool
    private var contentOpacity: CGFloat
    private(set) var isRecognizing: Bool
    private(set) var isTerminalStatus = false

    init(text: String, decoration: CursorStatusPillDecoration, isRecognizing: Bool) {
        self.text = text
        self.isRecognizing = isRecognizing
        contentOpacity = isRecognizing ? 0 : 1
        if case .plain = decoration {
            textAttributes = Self.plainTextAttributes
        } else {
            textAttributes = Self.defaultTextAttributes
        }
        textSize = (text as NSString).size(withAttributes: textAttributes)
        let symbolConfiguration: (
            name: String,
            description: String,
            color: NSColor,
            weight: NSFont.Weight
        )?
        switch decoration {
        case .plain:
            sumsRecognizedNumbers = false
            symbolConfiguration = nil
        case let .lineBreaks(preserves):
            sumsRecognizedNumbers = false
            symbolConfiguration = (
                "return",
                preserves ? "Line breaks included" : "Line breaks removed",
                preserves ? .systemGreen : .systemRed,
                SnapFonts.symbolWeight
            )
        case .summedNumbers:
            sumsRecognizedNumbers = true
            symbolConfiguration = (
                "plus.forwardslash.minus",
                "Numbers summed",
                .systemBlue,
                .bold
            )
        }
        symbolDescription = symbolConfiguration?.description ?? ""
        showsSymbol = symbolConfiguration != nil
        let symbol = symbolConfiguration.flatMap {
            NSImage(systemSymbolName: $0.name, accessibilityDescription: $0.description)
        } ?? NSImage(size: .zero)
        symbolView = NSImageView(image: symbol)
        super.init(frame: .zero)
        PillChrome.configureShadow(self)

        symbolView.imageAlignment = .alignCenter
        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.isHidden = !showsSymbol
        symbolView.alphaValue = contentOpacity
        if let symbolConfiguration {
            symbolView.contentTintColor = symbolConfiguration.color
            symbolView.symbolConfiguration = NSImage.SymbolConfiguration(
                pointSize: Self.symbolSize,
                weight: symbolConfiguration.weight
            )
        }
        // Clip result content during the expansion, without clipping the
        // outer pill's shadow or squeezing the text and return symbol.
        symbolClipView.wantsLayer = true
        symbolClipView.layer?.masksToBounds = true
        symbolClipView.addSubview(symbolView)
        addSubview(symbolClipView)

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isIndeterminate = true
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.usesThreadedAnimation = true
        // Snap's pill stays light in both appearances.
        progressIndicator.appearance = NSAppearance(named: .aqua)
        progressIndicator.isHidden = !isRecognizing
        progressIndicator.setAccessibilityElement(false)
        addSubview(progressIndicator)
        if isRecognizing { progressIndicator.startAnimation(nil) }

        setAccessibilityElement(true)
        updateAccessibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSumFoundNumbers(_ foundNumbers: Bool) {
        guard sumsRecognizedNumbers, !isTerminalStatus else { return }
        symbolDescription = foundNumbers ? "Numbers summed" : "No numbers found"
        symbolView.contentTintColor = foundNumbers ? .systemBlue : .systemRed
        updateAccessibility()
    }

    func showCopied() {
        isRecognizing = false
        text = "Copied"
        textSize = (text as NSString).size(withAttributes: textAttributes)
        updateAccessibility()
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    func showRecognitionFailed() {
        isRecognizing = false
        isTerminalStatus = true
        text = "Recognition failed"
        textAttributes = Self.failedTextAttributes
        textSize = (text as NSString).size(withAttributes: textAttributes)
        symbolDescription = "Recognition failed"
        showsSymbol = true
        symbolView.isHidden = false
        symbolView.contentTintColor = .systemRed
        symbolView.image = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: symbolDescription
        ) ?? NSImage(size: .zero)
        symbolView.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: Self.symbolSize,
            weight: .semibold
        )
        updateAccessibility()
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    func setResultVisibility(content: CGFloat, spinner: CGFloat) {
        contentOpacity = content
        symbolView.alphaValue = content
        progressIndicator.alphaValue = spinner
        if spinner == 0, !progressIndicator.isHidden { stopAnimating() }
        needsDisplay = true
    }

    func stopAnimating() {
        progressIndicator.stopAnimation(nil)
        progressIndicator.isHidden = true
    }

    private func updateAccessibility() {
        setAccessibilityRole(isRecognizing ? .progressIndicator : .staticText)
        setAccessibilityLabel(isRecognizing ? "Recognizing text" : (
            symbolDescription.isEmpty || isTerminalStatus
                ? text
                : "\(text), \(symbolDescription.lowercased())"
        ))
    }

    override var intrinsicContentSize: NSSize {
        let height = ceil(
            max(textSize.height, showsSymbol ? Self.symbolSize : 0)
                + MeasurementPillLayout.padY * 2
        )
        return CGSize(
            width: isRecognizing ? height : ceil(contentWidth + MeasurementPillLayout.padX * 2),
            height: height
        )
    }

    override func layout() {
        super.layout()
        let spinnerSize = bounds.height / 2
        progressIndicator.frame = CGRect(
            x: (bounds.width - spinnerSize) / 2,
            y: (bounds.height - spinnerSize) / 2,
            width: spinnerSize,
            height: spinnerSize
        )
        symbolClipView.frame = bounds
        symbolClipView.layer?.cornerRadius = bounds.height / 2
        symbolClipView.layer?.cornerCurve = .continuous
        guard showsSymbol else {
            symbolView.frame = .zero
            return
        }
        let contentX = floor((bounds.width - contentWidth) / 2)
        let yOffset: CGFloat = (!isTerminalStatus && sumsRecognizedNumbers)
            ? Self.sumSymbolYOffset
            : 0
        symbolView.frame = CGRect(
            x: contentX + textSize.width + Self.contentSpacing,
            y: floor((bounds.height - Self.symbolSize) / 2) + yOffset,
            width: Self.symbolSize,
            height: Self.symbolSize
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        PillChrome.drawCapsule(in: bounds)
        guard contentOpacity > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        CursorPillChrome.capsulePath(in: bounds).addClip()
        NSGraphicsContext.current?.cgContext.setAlpha(contentOpacity)
        (text as NSString).draw(
            at: CGPoint(
                x: floor((bounds.width - contentWidth) / 2),
                y: MeasurementPillLayout.padY
            ),
            withAttributes: textAttributes
        )
    }

    private var contentWidth: CGFloat {
        textSize.width + (showsSymbol ? Self.contentSpacing + Self.symbolSize : 0)
    }
}
