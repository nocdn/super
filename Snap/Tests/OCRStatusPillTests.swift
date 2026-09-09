import AppKit
import QuartzCore

@main
private enum OCRStatusPillTests {
    private static let screen = CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
    private static let cursor = CGPoint(x: -19_880, y: -19_800)

    @MainActor
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        loadingShowsCircleSpinnerOnly()
        fadeTimingMatchesRecognitionMode()
        returnIconColorMatchesLineBreakPolicy()
        sumOutcomeIsRetainedThroughCopied()
        failureCannotBeOverwrittenBySuccess()
        copiedExpansionSamplesWithoutDisplayLink()
        stopTrackingCancelsTransitionAndLaterSamples()
        print("OCR status pill tests passed")
    }

    @MainActor
    private static func loadingShowsCircleSpinnerOnly() {
        let window = makeWindow(.lineBreaks(preserves: true), isRecognizing: true)
        defer { tearDown(window) }
        let spinner = progressIndicator(in: window)
        let symbol = imageView(in: window)
        expect(spinner.style == .spinning, "loading spinner must be the native circle")
        expect(!spinner.isHidden && spinner.alphaValue == 1, "loading spinner must be visible")
        expect(symbol.alphaValue == 0, "loading result must not be visible")
        let size = window.hostedView.intrinsicContentSize
        expect(size.width == size.height && size.width > 0, "loading pill must be a circle")
        expect(window.hostedView.accessibilityRole() == .progressIndicator, "loading role")
        expect(window.hostedView.accessibilityLabel() == "Recognizing text", "loading label")
    }

    @MainActor
    private static func fadeTimingMatchesRecognitionMode() {
        let loading = makeWindow(.plain, isRecognizing: true)
        defer { tearDown(loading) }
        expect(loading.configuration.fadeInDuration == MotionSpec.ocrLoadingFadeIn, "LLM fade in")
        expect(loading.configuration.fadeOutDuration == MotionSpec.ocrLoadingFadeOut, "LLM fade out")
        expect(loading.configuration.fadeInCurve == .easeInOut, "LLM fade-in curve")
        expect(loading.configuration.fadeOutCurve == .easeInOut, "LLM fade-out curve")
        expect(MotionSpec.ocrLoadingFadeIn == 0.10, "Super loading fade in")
        expect(MotionSpec.ocrLoadingFadeOut == 0.13, "Super loading fade out")

        let local = makeWindow(.plain, isRecognizing: false)
        defer { tearDown(local) }
        expect(local.configuration.fadeInDuration == MotionSpec.ocrFadeIn, "local fade in")
        expect(local.configuration.fadeOutDuration == MotionSpec.ocrFadeOut, "local fade out")
        expect(local.configuration.fadeInCurve == .easeOut, "local fade-in curve")
        expect(local.configuration.fadeOutCurve == .easeIn, "local fade-out curve")
        expect(MotionSpec.ocrFadeIn == 0.12, "Super local fade in")
        expect(MotionSpec.ocrFadeOut == 0.16, "Super local fade out")
    }

    @MainActor
    private static func returnIconColorMatchesLineBreakPolicy() {
        let preserved = makeWindow(.lineBreaks(preserves: true), isRecognizing: false)
        defer { tearDown(preserved) }
        expect(
            imageView(in: preserved).contentTintColor == NSColor.systemGreen,
            "preserved line breaks must use green return icon"
        )
        expect(
            preserved.hostedView.accessibilityLabel() == "Copied, line breaks included",
            "preserved accessibility"
        )

        let stripped = makeWindow(.lineBreaks(preserves: false), isRecognizing: false)
        defer { tearDown(stripped) }
        expect(
            imageView(in: stripped).contentTintColor == NSColor.systemRed,
            "stripped line breaks must use red return icon"
        )
        expect(
            stripped.hostedView.accessibilityLabel() == "Copied, line breaks removed",
            "stripped accessibility"
        )
    }

    @MainActor
    private static func sumOutcomeIsRetainedThroughCopied() {
        let window = makeWindow(.summedNumbers, isRecognizing: true)
        defer { tearDown(window) }
        let symbol = imageView(in: window)
        window.setSumFoundNumbers(true)
        window.showCopied()
        expect(symbol.contentTintColor == NSColor.systemBlue, "found-numbers sum must stay blue")
        expect(
            window.hostedView.accessibilityLabel() == "Copied, numbers summed",
            "found-numbers accessibility"
        )
        window.setSumFoundNumbers(false)
        expect(symbol.contentTintColor == NSColor.systemRed, "no-numbers sum must turn red")
        expect(
            window.hostedView.accessibilityLabel() == "Copied, no numbers found",
            "no-numbers accessibility"
        )
    }

    @MainActor
    private static func failureCannotBeOverwrittenBySuccess() {
        let window = makeWindow(.lineBreaks(preserves: true), isRecognizing: true)
        defer { tearDown(window) }
        window.showRecognitionFailed()
        window.orderOut(nil)
        let symbol = imageView(in: window)
        expect(
            window.hostedView.accessibilityLabel() == "Recognition failed",
            "failed accessibility"
        )
        expect(symbol.contentTintColor == NSColor.systemRed, "failed icon must be red")
        window.showCopied()
        window.setSumFoundNumbers(true)
        expect(
            window.hostedView.accessibilityLabel() == "Recognition failed",
            "success must not overwrite a terminal failure"
        )
        expect(symbol.contentTintColor == NSColor.systemRed, "failed icon must stay red")
    }

    @MainActor
    private static func copiedExpansionSamplesWithoutDisplayLink() {
        let window = makeWindow(.lineBreaks(preserves: true), isRecognizing: true)
        defer { tearDown(window) }
        let pill = window.hostedView
        let spinner = progressIndicator(in: window)
        let symbol = imageView(in: window)
        let loadingWidth = pill.bounds.width
        let height = window.frame.height
        let leadingEdge = window.frame.minX
        var completions = 0
        var sizeAtCompletion: CGSize = .zero

        window.showCopied {
            completions += 1
            sizeAtCompletion = pill.bounds.size
        }
        expect(completions == 0, "Copied expansion must wait for sampled completion")
        let copiedWidth = pill.intrinsicContentSize.width
        expect(copiedWidth > loadingWidth, "Copied must expand wider than the spinner")
        expect(pill.intrinsicContentSize.height == pill.bounds.height, "Copied height matches spinner")

        window.updateResultTransition(elapsed: 0.015)
        expect(completions == 0, "still in-flight at 15ms")
        expect(spinner.alphaValue > 0 && symbol.alphaValue > 0, "15ms crossfade")
        expect(pill.bounds.width > loadingWidth, "15ms must start expanding")
        let widthAt15 = pill.bounds.width
        expectSameEdge(window, height: height, leadingEdge: leadingEdge)

        window.updateResultTransition(elapsed: 0.04)
        expect(completions == 0, "still in-flight at 40ms")
        expect(spinner.isHidden, "spinner gone by 40ms")
        expect(pill.bounds.width > widthAt15, "40ms must keep expanding")
        let widthAt40 = pill.bounds.width
        expectSameEdge(window, height: height, leadingEdge: leadingEdge)

        window.updateResultTransition(elapsed: 0.09)
        expect(completions == 0, "still in-flight at 90ms")
        expect(pill.bounds.width > widthAt40, "90ms must be more expanded")
        expectSameEdge(window, height: height, leadingEdge: leadingEdge)

        window.updateResultTransition(elapsed: 0.18)
        expect(completions == 1, "completion fires once after the final size")
        expect(spinner.isHidden, "native spinner hidden at the final size")
        expect(abs(pill.bounds.width - copiedWidth) < 0.5, "final width")
        expect(abs(sizeAtCompletion.width - copiedWidth) < 0.5, "callback after final width")
        expectSameEdge(window, height: height, leadingEdge: leadingEdge)
        window.updateResultTransition(elapsed: 2)
        expect(completions == 1, "later samples must not complete again")
    }

    @MainActor
    private static func stopTrackingCancelsTransitionAndLaterSamples() {
        let window = makeWindow(.lineBreaks(preserves: true), isRecognizing: true)
        defer { tearDown(window) }
        let spinner = progressIndicator(in: window)
        var completions = 0
        window.showCopied { completions += 1 }
        expect(completions == 0, "cancel test must start a transition")
        window.stopTracking()
        window.updateResultTransition(elapsed: 1)
        expect(completions == 0, "stopTracking must drop the Copied completion")
        expect(spinner.isHidden, "stopTracking must hide the spinner")
    }

    @MainActor
    private static func makeWindow(
        _ decoration: CursorStatusPillDecoration,
        isRecognizing: Bool
    ) -> CursorStatusWindow {
        CursorStatusWindow(
            text: "Copied",
            cursor: cursor,
            screenFrame: screen,
            decoration: decoration,
            isRecognizing: isRecognizing
        )
    }

    @MainActor
    private static func tearDown(_ window: CursorStatusWindow) {
        window.stopTracking()
        window.orderOut(nil)
    }

    @MainActor
    private static func expectSameEdge(
        _ window: CursorStatusWindow,
        height: CGFloat,
        leadingEdge: CGFloat
    ) {
        expect(abs(window.frame.height - height) < 0.5, "height must stay \(height)")
        expect(abs(window.frame.minX - leadingEdge) < 0.5, "leading edge must stay \(leadingEdge)")
    }

    @MainActor
    private static func progressIndicator(in window: CursorStatusWindow) -> NSProgressIndicator {
        require(firstView(NSProgressIndicator.self, in: window.hostedView), "missing spinner")
    }

    @MainActor
    private static func imageView(in window: CursorStatusWindow) -> NSImageView {
        require(firstView(NSImageView.self, in: window.hostedView), "missing symbol")
    }

    private static func firstView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let match = firstView(type, in: subview) { return match }
        }
        return nil
    }

    private static func require<T>(_ value: T?, _ message: String) -> T {
        guard let value else { fatalError(message) }
        return value
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }
}
