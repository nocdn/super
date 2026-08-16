//
//  MediaFilenameTemplate.swift
//  snap
//

import Foundation

nonisolated enum MediaFilenameTemplate {
    static let captureDefault = "capture-{dateTime}"
    static let recordingDefault = "recording-{dateTime}"
    static let placeholderColorHex = "#0089F3"
    static let supportedPlaceholders = [
        "dateTime",
        "app",
        "window",
        "dimensions",
        "width",
        "height",
    ]

    private static let customDatePrefix = "{date-{"
    private static let dateFormatTokens: [(token: String, dateFormat: String)] = [
        ("YYYY", "yyyy"),
        ("YY", "yy"),
        ("DD", "dd"),
        ("MM", "MM"),
        ("hh", "HH"),
        ("mm", "mm"),
        ("ss", "ss"),
    ]
    private static let dateFormatSeparators = CharacterSet(charactersIn: "-_.:")

    private enum CustomDateFormatParseResult {
        case valid(String)
        case missingSeparator
        case unsupportedSymbol
    }

    static func migratingLegacyDatePlaceholder(in template: String) -> String {
        template.replacingOccurrences(of: "{date}", with: "{dateTime}")
    }

    static func validationMessage(for template: String) -> String? {
        guard !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "File name can’t be empty."
        }
        guard !template.contains("\0") else { return "File names can’t contain null characters." }
        if template.range(
            of: #"\.[A-Za-z0-9]{1,5}$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return "Don’t include a file extension; Snap adds it automatically."
        }

        var index = template.startIndex
        while index < template.endIndex {
            switch template[index] {
            case "{":
                if template[index...].hasPrefix(customDatePrefix) {
                    let formatStart = template.index(index, offsetBy: customDatePrefix.count)
                    guard let formatClose = template[formatStart...].firstIndex(of: "}") else {
                        return "Close the custom date placeholder with }}."
                    }
                    let outerClose = template.index(after: formatClose)
                    guard outerClose < template.endIndex, template[outerClose] == "}" else {
                        return "Close the custom date placeholder with }}."
                    }
                    let format = String(template[formatStart..<formatClose])
                    guard !format.isEmpty else {
                        return "The custom date format can’t be empty."
                    }
                    guard !format.contains(where: { $0.isWhitespace }) else {
                        return "Placeholders can’t contain spaces."
                    }
                    switch parseCustomDateFormat(format) {
                    case .valid:
                        break
                    case .missingSeparator:
                        return "Add a separator between modular date values, for example DD-MM."
                    case .unsupportedSymbol:
                        return "Use DD, MM, YY, YYYY, hh, mm, or ss in a modular date."
                    }
                    index = template.index(after: outerClose)
                    continue
                }

                guard let close = template[index...].firstIndex(of: "}") else {
                    return "Close the placeholder with }."
                }
                let nameStart = template.index(after: index)
                let name = String(template[nameStart..<close])
                if name.contains("{") {
                    return "Close the placeholder before starting another one."
                }
                if name.contains(where: { $0.isWhitespace }) {
                    return "Placeholders can’t contain spaces."
                }
                guard supportedPlaceholders.contains(name) else {
                    return name.isEmpty
                        ? "Placeholder names can’t be empty."
                        : "Unknown placeholder {\(name)}."
                }
                index = template.index(after: close)
            case "}":
                return "Remove the unmatched }."
            case "/", ":":
                return "File names can’t contain / or : outside a custom date."
            default:
                index = template.index(after: index)
            }
        }
        return nil
    }

    static func resolvedStem(
        template: String,
        fallback: String,
        appName: String?,
        windowTitle: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        lowercaseAppName: Bool = false,
        date: Date = Date()
    ) -> String {
        let validTemplate = validationMessage(for: template) == nil ? template : fallback
        let resolvedAppName = appName.map {
            lowercaseAppName ? $0.lowercased() : $0
        } ?? "Unknown App"
        let safeAppName = resolvedAppName
            .components(separatedBy: CharacterSet(charactersIn: "/:\0\n\r"))
            .joined(separator: "-")
        let safeWindowTitle = (windowTitle ?? "Unknown Window")
            .components(separatedBy: CharacterSet(charactersIn: "/:\0\n\r"))
            .joined(separator: "-")
        let resolvedWidth = width.map(String.init) ?? "Unknown Width"
        let resolvedHeight = height.map(String.init) ?? "Unknown Height"
        let resolvedDimensions = width.flatMap { width in
            height.map { height in "\(width)x\(height)" }
        } ?? "Unknown Dimensions"
        let expanded = replacingCustomDates(in: validTemplate, date: date)
            .replacingOccurrences(of: "{dateTime}", with: formattedDate(date))
            .replacingOccurrences(of: "{app}", with: safeAppName)
            .replacingOccurrences(of: "{window}", with: safeWindowTitle)
            .replacingOccurrences(of: "{dimensions}", with: resolvedDimensions)
            .replacingOccurrences(of: "{width}", with: resolvedWidth)
            .replacingOccurrences(of: "{height}", with: resolvedHeight)
        let sanitized = expanded
            .components(separatedBy: CharacterSet(charactersIn: "/\0\n\r"))
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return sanitized.isEmpty
            ? fallback.replacingOccurrences(of: "{dateTime}", with: formattedDate(date))
            : sanitized
    }

    static func containsWhitespaceInsidePlaceholder(_ template: String) -> Bool {
        var insidePlaceholder = false
        for character in template {
            if character == "{" {
                insidePlaceholder = true
            } else if character == "}" {
                insidePlaceholder = false
            } else if insidePlaceholder, character.isWhitespace {
                return true
            }
        }
        return false
    }

    private static func formattedDate(_ date: Date) -> String {
        formattedDate(date, format: "dd-MM-yyyy-HH-mm")
    }

    private static func replacingCustomDates(in template: String, date: Date) -> String {
        var result = ""
        var index = template.startIndex

        while index < template.endIndex {
            guard template[index...].hasPrefix(customDatePrefix) else {
                result.append(template[index])
                index = template.index(after: index)
                continue
            }

            let formatStart = template.index(index, offsetBy: customDatePrefix.count)
            guard let formatClose = template[formatStart...].firstIndex(of: "}") else {
                result.append(contentsOf: template[index...])
                break
            }
            let outerClose = template.index(after: formatClose)
            guard outerClose < template.endIndex, template[outerClose] == "}" else {
                result.append(contentsOf: template[index...])
                break
            }

            let friendlyFormat = String(template[formatStart..<formatClose])
            guard case let .valid(dateFormat) = parseCustomDateFormat(friendlyFormat) else {
                result.append(contentsOf: template[index...outerClose])
                index = template.index(after: outerClose)
                continue
            }
            result.append(formattedDate(date, format: dateFormat))
            index = template.index(after: outerClose)
        }

        return result
    }

    private static func parseCustomDateFormat(
        _ friendlyFormat: String
    ) -> CustomDateFormatParseResult {
        var result = ""
        var index = friendlyFormat.startIndex
        var previousItemWasToken = false
        var containsToken = false

        while index < friendlyFormat.endIndex {
            let remainder = friendlyFormat[index...]
            if let match = dateFormatTokens.first(where: { remainder.hasPrefix($0.token) }) {
                guard !previousItemWasToken else { return .missingSeparator }
                result += match.dateFormat
                index = friendlyFormat.index(index, offsetBy: match.token.count)
                previousItemWasToken = true
                containsToken = true
                continue
            }

            let character = friendlyFormat[index]
            guard character.unicodeScalars.allSatisfy(dateFormatSeparators.contains) else {
                return .unsupportedSymbol
            }
            result.append(character)
            index = friendlyFormat.index(after: index)
            previousItemWasToken = false
        }

        return containsToken ? .valid(result) : .unsupportedSymbol
    }

    private static func formattedDate(_ date: Date, format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}
