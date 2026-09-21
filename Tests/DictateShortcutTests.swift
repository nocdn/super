import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

@main
private enum DictateShortcutTests {
    @MainActor
    static func main() throws {
        try defaultRoundTripAndDisplay()
        try regularKeyDisplay()
        modifierRecognitionAndExactMatching()
        try disruptiveShortcutsAreAcceptedWithWarnings()
        try storageAndPreferencesPersistence()
        print("Dictate shortcut tests passed")
    }

    private static func defaultRoundTripAndDisplay() throws {
        let shortcut = DictateShortcut.defaultRightOption
        expect(shortcut.keyCode, equals: UInt16(kVK_RightOption))
        expect(shortcut.modifierFlags, equals: .option)
        expect(shortcut.isModifierOnly, equals: true)
        expect(shortcut.physicalModifier, equals: .rightOption)
        expect(shortcut.displayLabel, equals: "Right Option")
        expect(shortcut.displayString, equals: "Right Option")

        let data = try JSONEncoder().encode(shortcut)
        let decoded = try JSONDecoder().decode(DictateShortcut.self, from: data)
        expect(decoded, equals: shortcut)
        expect(decoded.displayString, equals: "Right Option")
    }

    private static func regularKeyDisplay() throws {
        let letter = try requireShortcut(
            keyCode: UInt16(kVK_ANSI_A),
            modifiers: [.shift, .command]
        )
        expect(letter.keyLabel, equals: "A")
        expect(letter.displayString, equals: "⇧⌘A")
        expect(letter.isModifierOnly, equals: false)

        let returnKey = try requireShortcut(keyCode: UInt16(kVK_Return))
        expect(returnKey.displayString, equals: "Return")

        let functionChord = try requireShortcut(
            keyCode: UInt16(kVK_F5),
            modifiers: [.function, .control]
        )
        expect(functionChord.displayString, equals: "fn ⌃F5")
    }

    private static func modifierRecognitionAndExactMatching() {
        let expected: [(DictatePhysicalModifier, UInt16, String)] = [
            (.leftCommand, UInt16(kVK_Command), "Left Command"),
            (.rightCommand, UInt16(kVK_RightCommand), "Right Command"),
            (.leftOption, UInt16(kVK_Option), "Left Option"),
            (.rightOption, UInt16(kVK_RightOption), "Right Option"),
            (.leftShift, UInt16(kVK_Shift), "Left Shift"),
            (.rightShift, UInt16(kVK_RightShift), "Right Shift"),
            (.leftControl, UInt16(kVK_Control), "Left Control"),
            (.rightControl, UInt16(kVK_RightControl), "Right Control"),
            (.function, UInt16(kVK_Function), "Fn"),
        ]

        for (modifier, keyCode, label) in expected {
            expect(
                DictateShortcutPolicy.physicalModifier(forKeyCode: keyCode),
                equals: modifier
            )
            expect(DictateShortcut(modifierOnly: modifier).displayString, equals: label)
        }

        let mapped = DictateShortcutPolicy.modifierFlags(
            from: [.command, .option, .function, .capsLock]
        )
        expect(mapped, equals: [.command, .option, .function])
        expect(
            DictateShortcutPolicy.modifierFlags(
                from: [.maskCommand, .maskAlternate, .maskSecondaryFn]
            ),
            equals: [.command, .option, .function]
        )
        expect(
            DictateShortcutPolicy.modifiersMatchExactly(
                [.option],
                eventFlags: [.option, .capsLock]
            ),
            equals: true
        )
        expect(
            DictateShortcutPolicy.modifiersMatchExactly(
                [.option],
                eventFlags: [.option, .shift]
            ),
            equals: false
        )
    }

    private static func disruptiveShortcutsAreAcceptedWithWarnings() throws {
        let requiredBareKeys: [UInt16] = [
            UInt16(kVK_Return),
            UInt16(kVK_Escape),
            UInt16(kVK_Space),
            UInt16(kVK_Tab),
            UInt16(kVK_Delete),
            UInt16(kVK_LeftArrow),
            UInt16(kVK_RightArrow),
            UInt16(kVK_UpArrow),
            UInt16(kVK_DownArrow),
            UInt16(kVK_ANSI_A),
            UInt16(kVK_ANSI_7),
            UInt16(kVK_F12),
        ]

        for keyCode in requiredBareKeys {
            let shortcut = try requireShortcut(keyCode: keyCode)
            expect(DictateShortcutPolicy.validationError(for: shortcut), equals: nil)
            let warning = DictateShortcutPolicy.disruptionWarning(for: shortcut)
            expect(warning != nil, equals: true)
            expect(warning?.contains("sent to the active app") == true, equals: true)
            expect(warning?.contains("interrupt normal work") == true, equals: true)
        }

        let commandChord = try requireShortcut(
            keyCode: UInt16(kVK_ANSI_Q),
            modifiers: .command
        )
        expect(
            DictateShortcutPolicy.disruptionWarning(for: commandChord) != nil,
            equals: true
        )
        expect(
            DictateShortcutPolicy.disruptionWarning(for: .defaultRightOption),
            equals: nil
        )
    }

    @MainActor
    private static func storageAndPreferencesPersistence() throws {
        let suiteName = "DictateShortcutTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw TestFailure(message: "Could not create isolated UserDefaults.")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = "shortcut"

        expect(
            DictateShortcutStorage.load(from: defaults, key: key),
            equals: .defaultRightOption
        )

        let custom = try requireShortcut(
            keyCode: UInt16(kVK_Space),
            modifiers: [.control, .option]
        )
        expect(
            DictateShortcutStorage.save(custom, to: defaults, key: key),
            equals: true
        )
        expect(DictateShortcutStorage.load(from: defaults, key: key), equals: custom)

        let preferences = DictateShortcutPreferences(defaults: defaults, key: key)
        expect(preferences.shortcut, equals: custom)
        expect(preferences.setShortcut(.defaultRightOption), equals: nil)
        expect(
            DictateShortcutPreferences(defaults: defaults, key: key).shortcut,
            equals: .defaultRightOption
        )

        defaults.set(Data([0xFF]), forKey: key)
        let recovered = DictateShortcutPreferences(defaults: defaults, key: key)
        expect(recovered.shortcut, equals: .defaultRightOption)
        recovered.reset()
        expect(
            DictateShortcutStorage.load(from: defaults, key: key),
            equals: .defaultRightOption
        )

        let handsFreeKey = "hands-free"
        expect(
            DictateShortcutStorage.load(from: defaults, key: handsFreeKey),
            equals: .defaultRightOption
        )
        let handsFreePreferences = DictateShortcutPreferences(
            defaults: defaults,
            key: key,
            handsFreeKey: handsFreeKey
        )
        expect(handsFreePreferences.handsFreeShortcut, equals: .defaultRightCommand)
        expect(
            handsFreePreferences.setHandsFreeShortcut(.defaultRightCommand),
            equals: nil
        )
        expect(
            handsFreePreferences.setHandsFreeShortcut(.defaultRightOption),
            equals: "The hands-free switch must differ from the Dictate shortcut."
        )
        expect(handsFreePreferences.handsFreeShortcut, equals: .defaultRightCommand)
        handsFreePreferences.setShortcut(.defaultRightCommand)
        expect(
            handsFreePreferences.handsFreeShortcut,
            equals: .defaultRightCommand
        )
        expect(
            DictateShortcutStorage.load(from: defaults, key: handsFreeKey),
            equals: .defaultRightCommand
        )
        handsFreePreferences.resetHandsFreeShortcut()
        expect(handsFreePreferences.handsFreeShortcut, equals: .defaultRightCommand)
    }

    private static func requireShortcut(
        keyCode: UInt16,
        modifiers: DictateModifierFlags = []
    ) throws -> DictateShortcut {
        guard let shortcut = DictateShortcut(keyCode: keyCode, modifiers: modifiers) else {
            throw TestFailure(message: "Could not create shortcut for key code \(keyCode).")
        }
        return shortcut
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

    private struct TestFailure: Error {
        let message: String
    }
}
