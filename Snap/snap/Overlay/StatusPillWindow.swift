import AppKit
import SharedUI

enum StatusPillDecoration {
    case plain
    case lineBreaks(preserves: Bool)
    case summedNumbers
}

/// OCR, colour and copy feedback in Super's dictation pill, centred near
/// the bottom of the screen, with its fades and morphs.
final class StatusPillWindow: CursorFollowingPanel {
    private let pillView: BottomPillMessageView
    private let decoration: StatusPillDecoration
    private var text: String
    private var foundNumbers = true
    private(set) var isRecognizing: Bool
    private(set) var isTerminalStatus = false
    private var isPreparingModel = false
    /// Recognition has finished, so nothing may put the pill back to waiting.
    private var hasOutcome = false
    /// Drops completions of morphs that were cut short.
    private var generation = 0

    init(text: String, screenFrame: CGRect, decoration: StatusPillDecoration, isRecognizing: Bool = false) {
        self.text = text
        self.decoration = decoration
        self.isRecognizing = isRecognizing
        let pillView = BottomPillMessageView(content: .scanning)
        self.pillView = pillView
        super.init(
            hostedView: pillView,
            contentSize: BottomPillMessageView.preferredSize,
            cursor: CGPoint(x: screenFrame.midX, y: screenFrame.midY),
            screenFrame: screenFrame,
            configuration: BottomPill.panelConfiguration
        )
        WindowConfiguration.apply(.passive, to: self)
        if !isRecognizing {
            pillView.show(resultContent, animated: false)
        }
        updateAccessibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// What the pill shows now.
    var content: BottomPillMessageView.Content { pillView.content }

    func fadeIn(completion: @escaping @MainActor @Sendable () -> Void) {
        // A conversion's pill, or Super's transcription, makes way.
        BottomPillSlot.shared.occupy(self)
        present(completion: completion)
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        BottomPillSlot.shared.vacate(self)
    }

    func fadeOut(completion: @escaping @MainActor @Sendable () -> Void) {
        generation &+= 1
        dismiss { [weak self] in
            self?.pillView.stop()
            completion()
        }
    }

    func stopTracking() {
        generation &+= 1
        pillView.stop()
        stopFollowing()
    }

    func setSumFoundNumbers(_ foundNumbers: Bool) {
        guard case .summedNumbers = decoration, !isTerminalStatus else { return }
        self.foundNumbers = foundNumbers
        if !isRecognizing {
            pillView.show(resultContent)
        }
        updateAccessibility()
    }

    /// The text will take a while: macOS is rebuilding the OCR model. In
    /// place of a "Copied" that isn't true yet.
    func showPreparingModel() {
        guard !hasOutcome, !isPreparingModel else { return }
        isRecognizing = true
        isPreparingModel = true
        reveal(.label(text: Self.preparingModelText), completion: {})
    }

    private static let preparingModelText = "Preparing OCR model"

    func showCopied(completion: @escaping @MainActor () -> Void = {}) {
        guard !isTerminalStatus else { return }
        hasOutcome = true
        isRecognizing = false
        isPreparingModel = false
        text = "Copied"
        reveal(resultContent, completion: completion)
    }

    func showRecognitionFailed(completion: @escaping @MainActor () -> Void = {}) {
        hasOutcome = true
        isRecognizing = false
        isPreparingModel = false
        isTerminalStatus = true
        text = "Recognition failed"
        reveal(
            .label(
                text: text,
                symbol: BottomPillLabel.Symbol(name: "xmark", color: .systemRed),
                textColor: .systemRed
            ),
            completion: completion
        )
        restorePresentedAppearance()
    }

    private func reveal(_ content: BottomPillMessageView.Content, completion: @escaping @MainActor () -> Void) {
        generation &+= 1
        let current = generation
        pillView.show(content) { [weak self] in
            guard let self, self.generation == current else { return }
            completion()
        }
        updateAccessibility()
    }

    private var resultContent: BottomPillMessageView.Content {
        .label(text: displayText, symbol: symbol)
    }

    /// Line breaks are said in words: "Copied with Line Breaks".
    private var displayText: String {
        guard text == "Copied", case let .lineBreaks(preserves) = decoration else { return text }
        return preserves ? "Copied with Line Breaks" : "Copied without Line Breaks"
    }

    private var symbol: BottomPillLabel.Symbol? {
        switch decoration {
        case .plain, .lineBreaks:
            return nil
        case .summedNumbers:
            // Optical nudge so the heavier sum symbol sits with the label.
            return BottomPillLabel.Symbol(
                name: "plus.forwardslash.minus",
                color: foundNumbers ? .systemBlue : .systemRed,
                weight: .bold,
                yOffset: 1
            )
        }
    }

    private var symbolDescription: String? {
        switch decoration {
        case .plain, .lineBreaks: return nil
        case .summedNumbers: return foundNumbers ? "numbers summed" : "no numbers found"
        }
    }

    private func updateAccessibility() {
        if isPreparingModel {
            pillView.setAccessibilityLabel(Self.preparingModelText)
        } else if isRecognizing {
            pillView.setAccessibilityLabel("Recognizing text")
        } else if isTerminalStatus {
            pillView.setAccessibilityLabel(text)
        } else {
            pillView.setAccessibilityLabel(symbolDescription.map { "\(displayText), \($0)" } ?? displayText)
        }
    }
}
