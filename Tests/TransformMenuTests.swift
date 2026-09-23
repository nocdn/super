import Foundation

@main
private enum TransformMenuTests {
    static func main() throws {
        caseTransformsPreservePunctuation()
        kebabCaseNormalizesCommonSeparatorsAndCamelCase()
        try mathsUsesPrecedenceAndCommonMultiplicationSymbols()
        mathsRejectsInvalidAndNonFiniteExpressions()
        try currenciesSupportCodesSymbolsAndLocalizedNumbers()
        try currenciesReplaceMultipleMentionsWithoutChangingOtherText()
        print("Transform menu tests passed")
    }

    private static func caseTransformsPreservePunctuation() {
        let input = "Hello_world, déjà vu!"
        expect(try! TransformTextProcessor.transform(input, using: .upperCase), equals: "HELLO_WORLD, DÉJÀ VU!")
        expect(try! TransformTextProcessor.transform(input, using: .lowerCase), equals: "hello_world, déjà vu!")
    }

    private static func kebabCaseNormalizesCommonSeparatorsAndCamelCase() {
        expect(
            TransformTextProcessor.kebabCase("  Hello_world, HTTPResponse 2026  "),
            equals: "hello-world-http-response-2026"
        )
        expect(TransformTextProcessor.kebabCase("déjà Vu"), equals: "déjà-vu")
        expect(TransformTextProcessor.kebabCase("éTest"), equals: "é-test")
        expect(TransformTextProcessor.kebabCase("cafe\u{301}Menu"), equals: "café-menu")
        expect(TransformTextProcessor.kebabCase("one---two___three"), equals: "one-two-three")
    }

    private static func mathsUsesPrecedenceAndCommonMultiplicationSymbols() throws {
        expect(try TransformTextProcessor.transform("6x90 x 10", using: .evaluate), equals: "5400")
        expect(try TransformTextProcessor.transform("2 + 3 * 4", using: .evaluate), equals: "14")
        expect(try TransformTextProcessor.transform("-(2 + 3)^2", using: .evaluate), equals: "-25")
        expect(try TransformTextProcessor.transform("4 / 89", using: .evaluate), equals: "0.044943820225")
        expect(
            try TransformTextProcessor.transform("4 * (13 / 44 × 3333)", using: .evaluate),
            equals: "3939"
        )
    }

    private static func mathsRejectsInvalidAndNonFiniteExpressions() {
        expectError(.invalidExpression) {
            _ = try TransformTextProcessor.transform("2 + nope", using: .evaluate)
        }
        expectError(.divisionByZero) {
            _ = try TransformTextProcessor.transform("10 / (5 - 5)", using: .evaluate)
        }
        expectError(.invalidExpression) {
            _ = try TransformTextProcessor.transform("(2 + 3", using: .evaluate)
        }
        expectError(.invalidExpression) {
            _ = try TransformTextProcessor.transform("1,2 + 3", using: .evaluate)
        }
        expectError(.invalidExpression) {
            _ = try TransformTextProcessor.transform("1__2", using: .evaluate)
        }
    }

    private static func currenciesSupportCodesSymbolsAndLocalizedNumbers() throws {
        let rates = ["USD": 100.0 / 74.93, "EUR": 1.2, "JPY": 200]
        expect(
            try TransformTextProcessor.transform("100 USD", using: .convertToGBP, gbpRates: rates),
            equals: "74.93 GBP"
        )
        expect(
            try TransformTextProcessor.transform("$100", using: .convertToGBP, gbpRates: rates),
            equals: "£74.93"
        )
        expect(
            try TransformTextProcessor.transform("€1.234,56", using: .convertToGBP, gbpRates: rates),
            equals: "£1028.80"
        )
        expect(
            try TransformTextProcessor.transform("-2000 JPY", using: .convertToGBP, gbpRates: rates),
            equals: "-10.00 GBP"
        )
        expect(
            try TransformTextProcessor.transform("€0.001", using: .convertToGBP, gbpRates: ["EUR": 1]),
            equals: "£0.00"
        )
        expect(
            try TransformTextProcessor.transform("€00.001", using: .convertToGBP, gbpRates: ["EUR": 1]),
            equals: "£0.00"
        )
        expectError(.missingCurrency) {
            _ = try TransformTextProcessor.transform("€1.2.3", using: .convertToGBP, gbpRates: ["EUR": 1])
        }
        expectError(.missingCurrency) {
            _ = try TransformTextProcessor.transform("€1,234,56", using: .convertToGBP, gbpRates: ["EUR": 1])
        }
    }

    private static func currenciesReplaceMultipleMentionsWithoutChangingOtherText() throws {
        let rates = ["USD": 2, "EUR": 1.25]
        expect(
            try TransformTextProcessor.transform(
                "Lunch was $20, then EUR 12.50 for coffee.",
                using: .convertToGBP,
                gbpRates: rates
            ),
            equals: "Lunch was £10.00, then GBP 10.00 for coffee."
        )
        expectError(.missingCurrency) {
            _ = try TransformTextProcessor.transform("There is no amount here", using: .convertToGBP, gbpRates: rates)
        }
    }

    private static func expectError(
        _ expected: TransformTextError,
        operation: () throws -> Void
    ) {
        do {
            try operation()
            fatalError("Expected \(expected)")
        } catch let error as TransformTextError {
            expect(error, equals: expected)
        } catch {
            fatalError("Unexpected error: \(error)")
        }
    }

    private static func expect<T: Equatable>(
        _ actual: T,
        equals expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        precondition(actual == expected, "Expected \(expected), got \(actual)", file: file, line: line)
    }
}
