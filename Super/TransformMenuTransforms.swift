import Foundation

nonisolated enum TransformMenuAction: String, CaseIterable, Identifiable, Sendable {
    case upperCase
    case lowerCase
    case kebabCase
    case convertToGBP
    case evaluate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .upperCase: return "Make upper case"
        case .lowerCase: return "Make lower case"
        case .kebabCase: return "Make kebab case"
        case .convertToGBP: return "Convert to £"
        case .evaluate: return "Evaluate"
        }
    }

    var searchTerms: String {
        switch self {
        case .upperCase: return "uppercase capital caps"
        case .lowerCase: return "lowercase"
        case .kebabCase: return "kebab slug dash hyphen"
        case .convertToGBP: return "convert currency pound sterling gbp"
        case .evaluate: return "evaluate calculate maths expression"
        }
    }

    var symbolName: String {
        switch self {
        case .upperCase: return "textformat.size.larger"
        case .lowerCase: return "textformat.size.smaller"
        case .kebabCase: return "textformat.abc"
        case .convertToGBP: return "sterlingsign.circle"
        case .evaluate: return "function"
        }
    }

    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty
            || title.localizedCaseInsensitiveContains(query)
            || searchTerms.localizedCaseInsensitiveContains(query)
    }
}

nonisolated enum TransformTextError: LocalizedError, Equatable, Sendable {
    case emptyInput
    case invalidExpression
    case divisionByZero
    case nonFiniteResult
    case missingCurrency
    case missingCurrencyRate(String)

    var errorDescription: String? {
        switch self {
        case .emptyInput: return "Select some text first."
        case .invalidExpression: return "The selected text is not a valid maths expression."
        case .divisionByZero: return "The expression divides by zero."
        case .nonFiniteResult: return "The expression does not have a finite result."
        case .missingCurrency: return "No supported currency amount was found."
        case .missingCurrencyRate(let code): return "No exchange rate is available for \(code)."
        }
    }
}

nonisolated enum TransformTextProcessor {
    static func transform(
        _ text: String,
        using action: TransformMenuAction,
        gbpRates: [String: Double] = [:]
    ) throws -> String {
        guard !text.isEmpty else { throw TransformTextError.emptyInput }

        switch action {
        case .upperCase:
            return text.uppercased()
        case .lowerCase:
            return text.lowercased()
        case .kebabCase:
            return kebabCase(text)
        case .convertToGBP:
            return try TransformCurrencyConverter.convertToGBP(text, rates: gbpRates)
        case .evaluate:
            var parser = TransformMathParser(text)
            return try formatNumber(parser.evaluate())
        }
    }

    static func kebabCase(_ text: String) -> String {
        let characters = Array(text.precomposedStringWithCanonicalMapping)
        var separated = ""
        for index in characters.indices {
            let character = characters[index]
            if character.isUppercase, index > characters.startIndex {
                let previous = characters[characters.index(before: index)]
                let next = characters.index(after: index) < characters.endIndex
                    ? characters[characters.index(after: index)]
                    : nil
                if previous.isLowercase || previous.isNumber
                    || (previous.isUppercase && next?.isLowercase == true) {
                    separated.append("-")
                }
            }
            separated.append(character)
        }
        return separated
            .replacingOccurrences(
                of: "[^\\p{L}\\p{M}\\p{N}]+",
                with: "-",
                options: .regularExpression
            )
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            .lowercased()
    }

    static func formatNumber(_ value: Double) throws -> String {
        guard value.isFinite else { throw TransformTextError.nonFiniteResult }
        let normalized = abs(value) < 0.000_000_000_000_5 ? 0 : value
        if normalized.rounded() == normalized, abs(normalized) < 9_000_000_000_000_000 {
            return String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), normalized)
        }
        if abs(normalized) >= 1_000_000_000_000 || (abs(normalized) > 0 && abs(normalized) < 0.000_000_001) {
            return String(format: "%.12g", locale: Locale(identifier: "en_US_POSIX"), normalized)
        }
        var result = String(format: "%.12f", locale: Locale(identifier: "en_US_POSIX"), normalized)
        while result.last == "0" { result.removeLast() }
        if result.last == "." { result.removeLast() }
        return result
    }
}

nonisolated enum TransformCurrencyConverter {
    private struct Replacement {
        let range: NSRange
        let value: String
    }

    private enum Placement {
        case prefix
        case suffix
    }

    private static let symbolCodes: [String: String] = [
        "$": "USD", "US$": "USD",
        "€": "EUR",
        "£": "GBP",
        "¥": "JPY", "JP¥": "JPY",
        "CN¥": "CNY", "元": "CNY", "RMB": "CNY",
        "C$": "CAD", "CA$": "CAD",
        "A$": "AUD", "AU$": "AUD",
        "NZ$": "NZD",
        "S$": "SGD",
        "HK$": "HKD",
        "R$": "BRL",
        "MX$": "MXN",
        "₹": "INR",
        "₩": "KRW",
        "₺": "TRY",
        "₪": "ILS",
        "฿": "THB",
        "₱": "PHP",
    ]

    static func convertToGBP(_ text: String, rates: [String: Double]) throws -> String {
        var normalizedRates = Dictionary(uniqueKeysWithValues: rates.map {
            ($0.key.uppercased(), $0.value)
        })
        normalizedRates["GBP"] = 1

        let codes = Set(normalizedRates.keys)
        let tokens = Set(symbolCodes.keys).union(codes)
        let alternatives = tokens
            .sorted { lhs, rhs in
                lhs.count == rhs.count ? lhs < rhs : lhs.count > rhs.count
            }
            .map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: "|")
        guard !alternatives.isEmpty else { throw TransformTextError.missingCurrency }

        let number = "[+-]?(?:\\d{1,3}(?:[\\s,.]\\d{3})+(?:[.,]\\d+)?|\\d+(?:[.,]\\d+)?)"
        let prefix = try NSRegularExpression(
            pattern: "(?<![\\p{L}\\p{N}])(" + alternatives + ")\\s*(" + number + ")(?![\\p{L}\\p{N}]|[.,]\\d)",
            options: .caseInsensitive
        )
        let suffix = try NSRegularExpression(
            pattern: "(?<![\\p{L}\\p{N}.,])(" + number + ")\\s*(" + alternatives + ")(?![\\p{L}\\p{N}])",
            options: .caseInsensitive
        )
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        var replacements: [Replacement] = []

        for match in prefix.matches(in: text, range: fullRange) {
            if let replacement = try replacement(
                in: text,
                match: match,
                tokenRange: match.range(at: 1),
                amountRange: match.range(at: 2),
                placement: .prefix,
                rates: normalizedRates,
                codes: codes
            ) {
                replacements.append(replacement)
            }
        }
        for match in suffix.matches(in: text, range: fullRange) {
            if let replacement = try replacement(
                in: text,
                match: match,
                tokenRange: match.range(at: 2),
                amountRange: match.range(at: 1),
                placement: .suffix,
                rates: normalizedRates,
                codes: codes
            ) {
                replacements.append(replacement)
            }
        }

        replacements.sort { lhs, rhs in
            lhs.range.location == rhs.range.location
                ? lhs.range.length > rhs.range.length
                : lhs.range.location < rhs.range.location
        }
        var accepted: [Replacement] = []
        for replacement in replacements {
            guard accepted.last.map({ NSMaxRange($0.range) > replacement.range.location }) != true else {
                continue
            }
            accepted.append(replacement)
        }
        guard !accepted.isEmpty else { throw TransformTextError.missingCurrency }

        let result = NSMutableString(string: text)
        for replacement in accepted.reversed() {
            result.replaceCharacters(in: replacement.range, with: replacement.value)
        }
        return result as String
    }

    private static func replacement(
        in text: String,
        match: NSTextCheckingResult,
        tokenRange: NSRange,
        amountRange: NSRange,
        placement: Placement,
        rates: [String: Double],
        codes: Set<String>
    ) throws -> Replacement? {
        let value = text as NSString
        let token = value.substring(with: tokenRange)
        let upperToken = token.uppercased()
        let code = symbolCodes[token] ?? symbolCodes[upperToken] ?? upperToken
        guard codes.contains(code) || symbolCodes.values.contains(code) else { return nil }
        guard let rate = rates[code], rate.isFinite, rate > 0 else {
            throw TransformTextError.missingCurrencyRate(code)
        }
        guard let amount = parseAmount(value.substring(with: amountRange)) else { return nil }
        let converted = amount / rate
        guard converted.isFinite else { throw TransformTextError.nonFiniteResult }
        let absolute = abs(converted)
        let formatted = String(
            format: "%.2f",
            locale: Locale(identifier: "en_US_POSIX"),
            absolute
        )
        let sign = converted < 0 ? "-" : ""
        let usesCode = upperToken.count == 3 && upperToken.allSatisfy(\.isLetter)
        let output: String
        switch (placement, usesCode) {
        case (.prefix, false): output = "\(sign)£\(formatted)"
        case (.prefix, true): output = "GBP \(sign)\(formatted)"
        case (.suffix, false): output = "\(sign)\(formatted) £"
        case (.suffix, true): output = "\(sign)\(formatted) GBP"
        }
        return Replacement(range: match.range, value: output)
    }

    private static func parseAmount(_ input: String) -> Double? {
        let characters = input.filter { !$0.isWhitespace }
        guard !characters.isEmpty else { return nil }
        let values = Array(characters)
        let separators = values.indices.filter { values[$0] == "." || values[$0] == "," }
        let decimalIndex: Int?
        let hasDot = values.contains(".")
        let hasComma = values.contains(",")
        let separatorCharacters = Set(separators.map { values[$0] })
        if separators.count > 1, separatorCharacters.count == 1 {
            let separator = separators.map { values[$0] }.first!
            let groups = String(values).split(separator: separator, omittingEmptySubsequences: false)
            guard groups.count > 1,
                  groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
            decimalIndex = nil
        } else if hasDot && hasComma {
            decimalIndex = separators.last
        } else if let last = separators.last {
            let trailingDigits = values.distance(from: values.index(after: last), to: values.endIndex)
            let leading = String(values[..<last]).trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
            let isZeroPaddedFraction = !leading.isEmpty && leading.allSatisfy { $0 == "0" }
            decimalIndex = trailingDigits == 3 && !isZeroPaddedFraction ? nil : last
        } else {
            decimalIndex = nil
        }

        var normalized = ""
        for index in values.indices {
            let character = values[index]
            if character == "." || character == "," {
                if index == decimalIndex { normalized.append(".") }
            } else {
                normalized.append(character)
            }
        }
        return Double(normalized)
    }
}

nonisolated private struct TransformMathParser {
    private let characters: [Character]
    private var index = 0

    init(_ expression: String) {
        characters = Array(expression)
    }

    mutating func evaluate() throws -> Double {
        skipWhitespace()
        guard index < characters.count else { throw TransformTextError.emptyInput }
        let value = try parseExpression()
        skipWhitespace()
        guard index == characters.count else { throw TransformTextError.invalidExpression }
        guard value.isFinite else { throw TransformTextError.nonFiniteResult }
        return value
    }

    private mutating func parseExpression() throws -> Double {
        var value = try parseTerm()
        while true {
            skipWhitespace()
            if consume("+") {
                value += try parseTerm()
            } else if consume("-") {
                value -= try parseTerm()
            } else {
                return value
            }
        }
    }

    private mutating func parseTerm() throws -> Double {
        var value = try parseUnary()
        while true {
            skipWhitespace()
            if consumeAny(["*", "x", "X", "×", "·"]) {
                value *= try parseUnary()
            } else if consumeAny(["/", "÷"]) {
                let divisor = try parseUnary()
                guard divisor != 0 else { throw TransformTextError.divisionByZero }
                value /= divisor
            } else {
                return value
            }
        }
    }

    private mutating func parsePower() throws -> Double {
        var value = try parsePrimary()
        skipWhitespace()
        if consume("^") {
            value = pow(value, try parseUnary())
        }
        return value
    }

    private mutating func parseUnary() throws -> Double {
        skipWhitespace()
        if consume("+") { return try parseUnary() }
        if consume("-") { return try -parseUnary() }
        return try parsePower()
    }

    private mutating func parsePrimary() throws -> Double {
        skipWhitespace()
        if consume("(") {
            let value = try parseExpression()
            skipWhitespace()
            guard consume(")") else { throw TransformTextError.invalidExpression }
            return value
        }
        return try parseNumber()
    }

    private mutating func parseNumber() throws -> Double {
        skipWhitespace()
        let start = index
        var sawDigit = false
        var sawDecimal = false
        while index < characters.count {
            let character = characters[index]
            if character.isNumber {
                sawDigit = true
                index += 1
            } else if character == ".", !sawDecimal {
                sawDecimal = true
                index += 1
            } else if character == "_" || character == "," {
                index += 1
            } else {
                break
            }
        }
        guard sawDigit else { throw TransformTextError.invalidExpression }
        let rawToken = String(characters[start..<index])
        let pattern = "^(?:\\d{1,3}(?:,\\d{3})+|\\d+(?:_\\d+)*)(?:\\.\\d+)?$"
        guard rawToken.range(of: pattern, options: .regularExpression) != nil else {
            throw TransformTextError.invalidExpression
        }
        let token = rawToken.filter { $0 != "_" && $0 != "," }
        guard let value = Double(token) else { throw TransformTextError.invalidExpression }
        return value
    }

    private mutating func skipWhitespace() {
        while index < characters.count, characters[index].isWhitespace { index += 1 }
    }

    private mutating func consume(_ character: Character) -> Bool {
        guard index < characters.count, characters[index] == character else { return false }
        index += 1
        return true
    }

    private mutating func consumeAny(_ candidates: Set<Character>) -> Bool {
        guard index < characters.count, candidates.contains(characters[index]) else { return false }
        index += 1
        return true
    }
}
