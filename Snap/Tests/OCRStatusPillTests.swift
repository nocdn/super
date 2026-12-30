import AppKit
import SharedUI

@main
private enum OCRStatusPillTests {
    private static let screen = CGRect(x: -20_000, y: -20_000, width: 800, height: 600)

    @MainActor
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        loadingScansInTheDictationPill()
        lineBreakPolicyIsSaidInWords()
        sumOutcomeIsRetainedThroughCopied()
        failureCannotBeOverwrittenBySuccess()
        preparingReplacesAnEarlyCopied()
        print("OCR status pill tests passed")
    }

    @MainActor
    private static func loadingScansInTheDictationPill() {
        let window = makeWindow(.lineBreaks(preserves: true), isRecognizing: true)
        defer { tearDown(window) }
        expect(window.content == .scanning, "loading must show the dictation scan")
        expect(window.hostedView.accessibilityLabel() == "Recognizing text", "loading label")
        expect(window.configuration.placement == BottomPill.panelConfiguration.placement, "dictation placement")
        expect(window.configuration.fadeInDuration == 0.10, "dictation fade in")
        expect(window.configuration.fadeOutDuration == 0.13, "dictation fade out")
        // Centred on the screen, as dictation's pill is.
        expect(abs(window.frame.midX - screen.midX) < 1, "pill must be centred")
    }

    @MainActor
    private static func lineBreakPolicyIsSaidInWords() {
        let preserved = makeWindow(.lineBreaks(preserves: true), isRecognizing: false)
        defer { tearDown(preserved) }
        expect(preserved.content == .label(text: "Copied with Line Breaks"), "preserved line breaks")

        let stripped = makeWindow(.lineBreaks(preserves: false), isRecognizing: true)
        defer { tearDown(stripped) }
        stripped.showCopied()
        expect(stripped.content == .label(text: "Copied without Line Breaks"), "stripped line breaks")
        expect(stripped.hostedView.accessibilityLabel() == "Copied without Line Breaks", "stripped accessibility")
    }

    @MainActor
    private static func sumOutcomeIsRetainedThroughCopied() {
        let window = makeWindow(.summedNumbers, isRecognizing: true)
        defer { tearDown(window) }
        window.setSumFoundNumbers(true)
        window.showCopied()
        expect(symbolColor(window) == .systemBlue, "found-numbers sum must stay blue")
        expect(window.hostedView.accessibilityLabel() == "Copied, numbers summed", "found-numbers accessibility")
        window.setSumFoundNumbers(false)
        expect(symbolColor(window) == .systemRed, "no-numbers sum must turn red")
        expect(window.hostedView.accessibilityLabel() == "Copied, no numbers found", "no-numbers accessibility")
    }

    @MainActor
    private static func failureCannotBeOverwrittenBySuccess() {
        let window = makeWindow(.lineBreaks(preserves: true), isRecognizing: true)
        defer { tearDown(window) }
        window.showRecognitionFailed()
        window.showCopied()
        window.setSumFoundNumbers(true)
        expect(window.hostedView.accessibilityLabel() == "Recognition failed", "success must not overwrite a failure")
        guard case let .label(text, _, _, textColor) = window.content else { fatalError("failure must be a label") }
        expect(text == "Recognition failed" && textColor == .systemRed, "failure must stay red")
    }

    @MainActor
    private static func preparingReplacesAnEarlyCopied() {
        let window = makeWindow(.lineBreaks(preserves: false), isRecognizing: false)
        defer { tearDown(window) }
        expect(window.content == .label(text: "Copied without Line Breaks"), "local OCR starts out as copied")
        window.showPreparingModel()
        expect(window.content == .label(text: "Preparing OCR model"), "the early Copied must give way")
        expect(window.hostedView.accessibilityLabel() == "Preparing OCR model", "preparing accessibility")
        window.showCopied()
        expect(window.content == .label(text: "Copied without Line Breaks"), "then the text is copied")
        window.showPreparingModel()
        expect(window.content == .label(text: "Copied without Line Breaks"), "a late notice must not undo Copied")

        let sum = makeWindow(.summedNumbers, isRecognizing: false)
        defer { tearDown(sum) }
        sum.showPreparingModel()
        sum.setSumFoundNumbers(false)
        expect(sum.content == .label(text: "Preparing OCR model"), "a sum waits for its text too")
        sum.showCopied()
        expect(symbolColor(sum) == .systemRed, "then says how the sum went")

        let failed = makeWindow(.lineBreaks(preserves: true), isRecognizing: false)
        defer { tearDown(failed) }
        failed.showPreparingModel()
        failed.showRecognitionFailed()
        failed.showPreparingModel()
        expect(failed.hostedView.accessibilityLabel() == "Recognition failed", "a late notice must not undo a failure")
    }

    @MainActor
    private static func makeWindow(_ decoration: StatusPillDecoration, isRecognizing: Bool) -> StatusPillWindow {
        StatusPillWindow(text: "Copied", screenFrame: screen, decoration: decoration, isRecognizing: isRecognizing)
    }

    @MainActor
    private static func tearDown(_ window: StatusPillWindow) {
        window.stopTracking()
        window.orderOut(nil)
    }

    @MainActor
    private static func symbolColor(_ window: StatusPillWindow) -> NSColor? {
        guard case let .label(_, _, symbol, _) = window.content else { return nil }
        return symbol?.color
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }
}
