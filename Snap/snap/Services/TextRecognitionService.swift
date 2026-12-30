//
//  TextRecognitionService.swift
//  snap
//
//  OCR on this Mac or OpenAI screenshot transcription.
//

import CoreGraphics
import Foundation
import ScreenText

enum TextRecognitionService {
    private static let localRecognizer = TextRecognizer { SnapLog.notice(.capture, $0) }

    /// Loads the on-device model while the user is still selecting.
    static func prepare(for recognitionMode: OCRRecognitionMode) {
        if recognitionMode == .accurate { localRecognizer.prepare() }
    }

    /// Recognizes the selected screen image off the main actor.
    /// `pixelsPerPoint` is the scale of the display it shows.
    /// `onPreparingModel` is called if on-device text will take a while
    /// because a model isn't ready.
    static func recognizeText(
        in image: CGImage,
        pixelsPerPoint: CGFloat,
        preservesLineBreaks: Bool = false,
        recognitionMode: OCRRecognitionMode = .defaultValue,
        onPreparingModel: @escaping @MainActor () -> Void = {}
    ) async throws -> String {
        if recognitionMode == .llm {
            let text = try await OpenAITextRecognitionService.recognizeText(
                in: image,
                configuration: LLMOCRPreferences.shared.configuration()
            )
            // Keep the model's paragraphs, tables and code indentation intact
            // unless the user explicitly requests flattened text with Option.
            return preservesLineBreaks ? text : normalizedClipboardText(
                [text],
                preservesLineBreaks: false
            )
        }

        let lines = try await localRecognizer.lines(
            in: image,
            pixelsPerPoint: pixelsPerPoint,
            mode: recognitionMode == .fast ? .fast : .accurate,
            onPreparingModel: onPreparingModel
        )
        let text = normalizedClipboardText(
            lines,
            preservesLineBreaks: preservesLineBreaks
        )
        if text.isEmpty {
            SnapLog.warning(
                .capture,
                "OCR empty for \(image.width)×\(image.height) image "
                    + "(\(lines.count) raw line(s))"
            )
        } else {
            SnapLog.info(
                .capture,
                "OCR recognized \(lines.count) line(s), "
                    + "\(text.count) characters from \(image.width)×\(image.height)"
            )
        }
        return text
    }

    /// Normalize whitespace within each line, then either preserve the line
    /// breaks or collapse them.
    nonisolated static func normalizedClipboardText(
        _ recognizedLines: [String],
        preservesLineBreaks: Bool
    ) -> String {
        let lines = recognizedLines.compactMap { line -> String? in
            let normalized = line
                .split(whereSeparator: \Character.isWhitespace)
                .joined(separator: " ")
            return normalized.isEmpty ? nil : normalized
        }
        return lines.joined(separator: preservesLineBreaks ? "\n" : " ")
    }

    /// Real numbers with either comma grouping and dot decimals (`1,234.56`)
    /// or, when requested, dot grouping and comma decimals (`1.234,56`).
    /// Malformed numbers and multi-dot tokens such as versions are ignored.
    nonisolated static func realNumbers(
        in text: String,
        usesCommaDecimalSeparator: Bool = false
    ) -> [Decimal] {
        let decimalSeparator = usesCommaDecimalSeparator ? "," : "."
        let groupingSeparator = usesCommaDecimalSeparator ? "." : ","
        let decimalPattern = NSRegularExpression.escapedPattern(for: decimalSeparator)
        let groupingPattern = NSRegularExpression.escapedPattern(for: groupingSeparator)
        // Separator-aware boundaries prevent malformed or opposite-style
        // tokens from being split into unrelated numbers.
        let pattern = #"(?<![\d.,])-?(?:\d{1,3}(?:\#(groupingPattern)\d{3})+|\d+)(?:\#(decimalPattern)\d+)?(?!(?:\d|[.,]\d))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return []
        }
        let nsRange = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: nsRange).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let normalized = text[range]
                .replacingOccurrences(of: groupingSeparator, with: "")
                .replacingOccurrences(of: decimalSeparator, with: ".")
            return Decimal(
                string: normalized,
                locale: Locale(identifier: "en_US_POSIX")
            )
        }
    }

    /// Sum of every real number found in `text`. Empty / no-match → `0`.
    nonisolated static func sumOfRealNumbers(
        in text: String,
        usesCommaDecimalSeparator: Bool = false
    ) -> Decimal {
        realNumbers(
            in: text,
            usesCommaDecimalSeparator: usesCommaDecimalSeparator
        ).reduce(0, +)
    }

    /// Compact clipboard form: whole totals without a trailing `.0`, decimals
    /// without scientific notation noise.
    nonisolated static func formattedSum(
        _ sum: Decimal,
        usesCommaDecimalSeparator: Bool = false
    ) -> String {
        var value = sum
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .plain)
        let formatted: String
        if rounded == sum {
            formatted = "\(rounded)"
        } else {
            formatted = "\(sum)"
        }
        return usesCommaDecimalSeparator
            ? formatted.replacingOccurrences(of: ".", with: ",")
            : formatted
    }
}
