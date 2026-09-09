//
//  TextRecognitionService.swift
//  snap
//
//  OCR using Apple Vision revision 3 or OpenAI screenshot transcription.
//

import CoreGraphics
import Foundation
import ImageIO
import Vision

enum TextRecognitionService {
    /// Recognizes the selected screen image off the main actor. ScreenCaptureKit
    /// returns upright CGImages, so the Vision handler uses `.up` explicitly.
    static func recognizeText(
        in image: CGImage,
        preservesLineBreaks: Bool = false,
        recognitionMode: OCRRecognitionMode = .defaultValue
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

        return try await Task.detached(priority: .userInitiated) {
            let width = image.width
            let height = image.height
            // Prefer auto language detection; if Vision returns nothing (common
            // on some macOS builds when detection is unsure), fall back to a
            // fixed English + preferred-locale set so UI text still copies.
            var lines = try performRecognition(
                in: image,
                recognitionMode: recognitionMode,
                automaticallyDetectsLanguage: true,
                recognitionLanguages: nil
            )
            if lines.isEmpty {
                var languages = ["en-US"]
                let preferred = Locale.preferredLanguages
                    .prefix(3)
                    .map { $0.replacingOccurrences(of: "_", with: "-") }
                for language in preferred where !languages.contains(language) {
                    languages.append(language)
                }
                lines = try performRecognition(
                    in: image,
                    recognitionMode: recognitionMode,
                    automaticallyDetectsLanguage: false,
                    recognitionLanguages: languages
                )
            }

            let text = normalizedClipboardText(
                lines,
                preservesLineBreaks: preservesLineBreaks
            )
            if text.isEmpty {
                SnapLog.warning(
                    .capture,
                    "OCR empty for \(width)×\(height) image "
                        + "(\(lines.count) raw line(s))"
                )
            } else {
                SnapLog.info(
                    .capture,
                    "OCR recognized \(lines.count) line(s), "
                        + "\(text.count) characters from \(width)×\(height)"
                )
            }
            return text
        }.value
    }

    private nonisolated static func performRecognition(
        in image: CGImage,
        recognitionMode: OCRRecognitionMode,
        automaticallyDetectsLanguage: Bool,
        recognitionLanguages: [String]?
    ) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        switch recognitionMode {
        case .accurate:
            request.recognitionLevel = .accurate
        case .fast:
            request.recognitionLevel = .fast
        case .llm:
            preconditionFailure("LLM recognition must use the OpenAI service")
        }
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = automaticallyDetectsLanguage
        if let recognitionLanguages {
            request.recognitionLanguages = recognitionLanguages
        }
        // Allow small UI labels relative to tall selections.
        request.minimumTextHeight = 0.01

        let handler = VNImageRequestHandler(
            cgImage: image,
            orientation: .up,
            options: [:]
        )
        try handler.perform([request])

        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first?.string
        }
    }

    /// Vision observations are line-oriented. Normalize whitespace within each
    /// observation, then either preserve those boundaries or collapse them.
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
