import AppKit
import Foundation

public enum PlaceholderHighlightStyle: Sendable {
    /// Any `{…}` run is blue; `{date-{…}}` inner braces are pink (file names).
    case anyBraces
    /// Only listed `{token}` names are blue; `{date-{…}}` inner braces are pink (prompts).
    case knownTokens([String])
    /// No highlighting — plain text areas such as comma-separated lists.
    case plain
}

public enum PlaceholderHighlighting {
    public static func apply(
        to storage: NSMutableAttributedString,
        style: PlaceholderHighlightStyle,
        font: NSFont = .systemFont(ofSize: NSFont.systemFontSize)
    ) {
        let fullRange = NSRange(location: 0, length: storage.length)
        storage.setAttributes(
            [
                .foregroundColor: NSColor.labelColor,
                .font: font,
            ],
            range: fullRange
        )
        guard fullRange.length > 0 else { return }

        switch style {
        case .anyBraces:
            applyAnyBraces(to: storage)
        case .knownTokens(let tokens):
            applyKnownTokens(tokens, to: storage)
        case .plain:
            break
        }
        applyCustomDateFormat(to: storage)
    }

    public static func typingColor(
        in string: String,
        insertionLocation: Int,
        style: PlaceholderHighlightStyle
    ) -> NSColor {
        let prefixLength = min(insertionLocation, (string as NSString).length)
        let prefix = (string as NSString).substring(with: NSRange(location: 0, length: prefixLength))

        switch style {
        case .anyBraces:
            var openBraces: [String.Index] = []
            for index in prefix.indices {
                let character = prefix[index]
                if character == "{" {
                    openBraces.append(index)
                } else if character == "}" {
                    _ = openBraces.popLast()
                }
            }
            if openBraces.count >= 2 {
                let outerOpen = openBraces[openBraces.count - 2]
                let innerOpen = openBraces[openBraces.count - 1]
                if prefix[outerOpen...innerOpen] == "{date-{" {
                    return SettingsColors.dateFormat
                }
            }
            return openBraces.isEmpty ? .labelColor : SettingsColors.placeholder

        case .knownTokens(let tokens):
            let attributed = NSMutableAttributedString(string: string)
            apply(to: attributed, style: .knownTokens(tokens))
            let location = min(insertionLocation, attributed.length)
            if location < attributed.length,
               let color = attributed.attribute(
                   .foregroundColor,
                   at: location,
                   effectiveRange: nil
               ) as? NSColor {
                return color
            }
            if location > 0,
               let color = attributed.attribute(
                   .foregroundColor,
                   at: location - 1,
                   effectiveRange: nil
               ) as? NSColor {
                return color
            }
            return .labelColor

        case .plain:
            return .labelColor
        }
    }

    private static func applyAnyBraces(to storage: NSMutableAttributedString) {
        let value = storage.string as NSString
        var searchLocation = 0
        while searchLocation < value.length {
            let open = value.range(
                of: "{",
                options: [],
                range: NSRange(location: searchLocation, length: value.length - searchLocation)
            )
            guard open.location != NSNotFound else { break }

            let customDatePrefix = "{date-{" as NSString
            let isCustomDate = open.location + customDatePrefix.length <= value.length
                && value.substring(
                    with: NSRange(location: open.location, length: customDatePrefix.length)
                ) == customDatePrefix as String

            if isCustomDate {
                let innerOpen = open.location + customDatePrefix.length - 1
                let formatStart = innerOpen + 1
                let innerClose = value.range(
                    of: "}",
                    options: [],
                    range: NSRange(location: formatStart, length: value.length - formatStart)
                )
                let innerEnd = innerClose.location == NSNotFound
                    ? value.length
                    : NSMaxRange(innerClose)
                let outerEnd: Int
                if innerClose.location != NSNotFound,
                   innerEnd < value.length,
                   value.character(at: innerEnd) == 125 {
                    outerEnd = innerEnd + 1
                } else {
                    outerEnd = innerEnd
                }
                storage.addAttribute(
                    .foregroundColor,
                    value: SettingsColors.placeholder,
                    range: NSRange(location: open.location, length: outerEnd - open.location)
                )
                storage.addAttribute(
                    .foregroundColor,
                    value: SettingsColors.dateFormat,
                    range: NSRange(location: innerOpen, length: innerEnd - innerOpen)
                )
                searchLocation = outerEnd
                continue
            }

            let afterOpen = NSMaxRange(open)
            let close = value.range(
                of: "}",
                options: [],
                range: NSRange(location: afterOpen, length: value.length - afterOpen)
            )
            let end = close.location == NSNotFound ? value.length : NSMaxRange(close)
            storage.addAttribute(
                .foregroundColor,
                value: SettingsColors.placeholder,
                range: NSRange(location: open.location, length: end - open.location)
            )
            searchLocation = end
        }
    }

    private static func applyKnownTokens(_ tokens: [String], to storage: NSMutableAttributedString) {
        let pattern = tokens
            .map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: "|")
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return
        }
        let fullRange = NSRange(location: 0, length: storage.length)
        for match in expression.matches(in: storage.string, range: fullRange) {
            storage.addAttribute(
                .foregroundColor,
                value: SettingsColors.placeholder,
                range: match.range
            )
        }
    }

    private static func applyCustomDateFormat(to storage: NSMutableAttributedString) {
        guard let expression = try? NSRegularExpression(pattern: #"\{date-\{([^{}\r\n]*)\}\}"#) else {
            return
        }
        let fullRange = NSRange(location: 0, length: storage.length)
        for match in expression.matches(in: storage.string, range: fullRange) {
            storage.addAttribute(
                .foregroundColor,
                value: SettingsColors.placeholder,
                range: match.range
            )
            let formatRange = match.range(at: 1)
            storage.addAttribute(
                .foregroundColor,
                value: SettingsColors.dateFormat,
                range: NSRange(
                    location: formatRange.location - 1,
                    length: formatRange.length + 2
                )
            )
        }
    }
}
