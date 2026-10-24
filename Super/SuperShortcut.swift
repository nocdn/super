import AppKit
import SharedUI
import Carbon.HIToolbox
import Foundation
import SwiftUI

typealias SuperShortcut = SharedShortcut
typealias StoredSuperShortcut = StoredSharedShortcut

nonisolated enum SuperShortcutAction: String, CaseIterable, Identifiable, Sendable {
    case toggleMiniBrowser
    case toggleBrightScreen
    case toggleNoSleepLidClose
    case timedNoSleepLidClose
    case toggleMaxFanSpeed
    case toggleLowerFanSpeed
    case pastePlainText
    case showAgentQuotaUsage
    case addToDictationDictionary

    var id: String { rawValue }

    var title: String {
        switch self {
        case .toggleMiniBrowser:
            return "Mini browser"
        case .toggleBrightScreen:
            return "Extra brightness"
        case .toggleNoSleepLidClose:
            return "No sleep on lid close"
        case .timedNoSleepLidClose:
            return "No sleep for a set time"
        case .toggleMaxFanSpeed:
            return "Max fan speed"
        case .toggleLowerFanSpeed:
            return "Lower fan speed"
        case .pastePlainText:
            return "Paste as plain text"
        case .showAgentQuotaUsage:
            return "Agent Quota Usage"
        case .addToDictationDictionary:
            return "Add to Dictation Dictionary"
        }
    }

    var subtitle: String {
        switch self {
        case .toggleMiniBrowser:
            return "Keyboard shortcut to show or hide the floating browser."
        case .toggleBrightScreen:
            return "Keyboard shortcut to enable or disable boosted display brightness."
        case .toggleNoSleepLidClose:
            return "Keyboard shortcut to allow or prevent sleep when the lid closes."
        case .timedNoSleepLidClose:
            return "Keyboard shortcut to pick how long to prevent sleep when the lid closes."
        case .toggleMaxFanSpeed:
            return "Keyboard shortcut to run fans at the SMC maximum or restore automatic control."
        case .toggleLowerFanSpeed:
            return "Keyboard shortcut to run fans at a quieter fixed speed or restore automatic control."
        case .pastePlainText:
            return "Keyboard shortcut to paste the clipboard as plain text."
        case .showAgentQuotaUsage:
            return "Keyboard shortcut to open the quota popover with fresh numbers."
        case .addToDictationDictionary:
            return "Select a word or phrase in another app, then press this shortcut to save it to your dictionary."
        }
    }

    var hotKeyID: UInt32 {
        switch self {
        case .toggleMiniBrowser: return 1
        case .toggleBrightScreen: return 2
        case .toggleNoSleepLidClose: return 3
        case .timedNoSleepLidClose: return 8
        case .pastePlainText: return 4
        case .toggleMaxFanSpeed: return 5
        case .toggleLowerFanSpeed: return 7
        case .showAgentQuotaUsage: return 9
        case .addToDictationDictionary: return 10
        }
    }
}

extension SuperShortcut {
    static let defaultAddToDictationDictionary = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_D),
        modifiers: [.control, .option, .command],
        keyLabel: "D"
    )
    static let defaultMiniBrowser = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_B),
        modifiers: [.command, .option],
        keyLabel: "B"
    )
    static let defaultBrightScreen = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_B),
        modifiers: .option,
        keyLabel: "B"
    )
    static let defaultNoSleepLidClose = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_S),
        modifiers: [.command, .option],
        keyLabel: "S"
    )
    static let defaultTimedNoSleepLidClose = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_S),
        modifiers: [.control, .option, .command],
        keyLabel: "S"
    )
    static let defaultPurePaste = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_V),
        modifiers: [.command, .shift],
        keyLabel: "V"
    )
    static let defaultMaxFanSpeed = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_F),
        modifiers: [.command, .option],
        keyLabel: "F"
    )
    static let defaultAgentQuotaUsage = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_A),
        modifiers: .option,
        keyLabel: "A"
    )
    static let defaultLowerFanSpeed = SuperShortcut(
        keyCode: UInt32(kVK_ANSI_F),
        modifiers: [.control, .option, .command],
        keyLabel: "F"
    )
}
