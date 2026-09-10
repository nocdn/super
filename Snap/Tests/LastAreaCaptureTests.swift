import AppKit
import Carbon.HIToolbox
import CoreGraphics

@main
private enum LastAreaCaptureTests {
    static func main() {
        shortcutAddsOption()
        areaTracksItsDisplay()
        invalidAreasAreRejected()
        print("Last area capture tests passed")
    }

    private static func shortcutAddsOption() {
        let base = AppShortcut.defaultScreenshotSelection
        let repeated = require(base.areaRecaptureVariant)
        expect(repeated.keyCode, equals: UInt32(kVK_ANSI_2))
        expect(repeated.modifiers, equals: [.option, .shift, .command])
        expect(repeated.displayString, equals: "⌥⇧⌘2")
        expect(base.modifiers, equals: [.shift, .command])

        let custom = AppShortcut(
            keyCode: UInt32(kVK_ANSI_K),
            modifiers: [.control, .command],
            keyLabel: "K"
        )
        expect(
            require(custom.areaRecaptureVariant).modifiers,
            equals: [.control, .option, .command]
        )
        let alreadyUsesOption = AppShortcut(
            keyCode: UInt32(kVK_ANSI_K),
            modifiers: [.option, .command],
            keyLabel: "K"
        )
        expect(alreadyUsesOption.areaRecaptureVariant == nil, "Option base must not collide")
    }

    private static func areaTracksItsDisplay() {
        let originalDisplay = CGRect(x: 100, y: -200, width: 1_200, height: 900)
        let capture = require(LastAreaCapture.remembered(
            globalRect: CGRect(x: 250, y: 50, width: 400, height: 300),
            displayFrame: originalDisplay,
            displayID: 42
        ))
        expect(capture.displayLocalRect, equals: CGRect(x: 150, y: 250, width: 400, height: 300))
        expect(
            capture.globalRect(on: CGRect(x: -1_200, y: 100, width: 1_200, height: 900)),
            equals: CGRect(x: -1_050, y: 350, width: 400, height: 300)
        )
    }

    private static func invalidAreasAreRejected() {
        let display = CGRect(x: 0, y: 0, width: 1_000, height: 800)
        expect(LastAreaCapture.remembered(
            globalRect: CGRect(x: 1, y: 1, width: 1, height: 20),
            displayFrame: display,
            displayID: 1
        ) == nil, "Tiny area must be rejected")
        expect(LastAreaCapture.remembered(
            globalRect: CGRect(x: 900, y: 100, width: 200, height: 200),
            displayFrame: display,
            displayID: 1
        ) == nil, "Area outside its display must be rejected")
        expect(LastAreaCapture.remembered(
            globalRect: CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100),
            displayFrame: display,
            displayID: 1
        ) == nil, "Non-finite area must be rejected")

        let capture = require(LastAreaCapture.remembered(
            globalRect: CGRect(x: 700, y: 500, width: 200, height: 200),
            displayFrame: display,
            displayID: 1
        ))
        expect(
            capture.globalRect(on: CGRect(x: 0, y: 0, width: 800, height: 600)) == nil,
            "A resized display must not silently clip the remembered area"
        )
    }

    private static func require<T>(_ value: T?) -> T {
        guard let value else { fatalError("Expected a value") }
        return value
    }

    private static func expect<T: Equatable>(
        _ actual: T,
        equals expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard actual == expected else {
            fatalError("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }

    private static func expect(
        _ condition: Bool,
        _ message: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard condition else { fatalError(message, file: file, line: line) }
    }
}
