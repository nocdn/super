//
//  AppShortcut.swift
//  snap
//
//  Persisted, layout-aware global keyboard shortcuts.
//

import AppKit
import SharedUI
import Carbon.HIToolbox
import Foundation

typealias AppShortcut = SharedShortcut
typealias StoredAppShortcut = StoredSharedShortcut

nonisolated enum AppShortcutAction: String, CaseIterable, Identifiable, Sendable {
    case toggleMeasure
    case restoreLastMeasurement
    case screenshotScreen
    case screenshotSelection
    case screenshotWindow
    case screenshotPage
    case screenshotFullPage
    case selectionRecording
    case fullScreenRecording
    case alternateRecordingFormat
    case recognizeText
    case pickColor
    case renamePreview
    case openPreviewsInEditor
    case toggleCaptureToolbar

    var id: String { rawValue }

    /// Registered only while it applies (recording, previews showing),
    /// not all the time like the capture shortcuts.
    var isRegisteredOnDemand: Bool {
        switch self {
        case .alternateRecordingFormat, .renamePreview, .openPreviewsInEditor: return true
        default: return false
        }
    }

    var canRunWhilePickingColor: Bool {
        switch self {
        case .screenshotScreen,
             .screenshotWindow,
             .screenshotPage,
             .fullScreenRecording,
             .alternateRecordingFormat:
            return true
        default:
            return false
        }
    }

    var title: String {
        switch self {
        case .toggleMeasure: return "Measure mode"
        case .restoreLastMeasurement: return "Restore last measurement"
        case .screenshotScreen: return "Capture screen"
        case .screenshotSelection: return "Capture selection"
        case .screenshotWindow: return "Capture window"
        case .screenshotPage: return "Capture page"
        case .screenshotFullPage: return "Capture full page"
        case .selectionRecording: return "Record selection"
        case .fullScreenRecording: return "Full screen recording"
        case .alternateRecordingFormat: return "Alternate recording format"
        case .recognizeText: return "Recognize text selection"
        case .pickColor: return "Pick color"
        case .renamePreview: return "Rename preview"
        case .openPreviewsInEditor: return "Open in editor"
        case .toggleCaptureToolbar: return "Capture toolbar"
        }
    }

    var subtitle: String {
        switch self {
        case .toggleMeasure:
            return "Keyboard shortcut to start or stop measure mode."
        case .restoreLastMeasurement:
            return "Keyboard shortcut to put the last selected measurement back on screen."
        case .screenshotScreen:
            return "Keyboard shortcut to capture the entire screen."
        case .screenshotSelection:
            return "Keyboard shortcut to select an area to capture. Add Option to repeat the last area."
        case .screenshotWindow:
            return "Keyboard shortcut to capture the active window."
        case .screenshotPage:
            return "Keyboard shortcut to capture the webpage content of the active browser window (no browser chrome)."
        case .screenshotFullPage:
            return "Keyboard shortcut to scroll-capture the entire webpage into one tall image."
        case .selectionRecording:
            return "Keyboard shortcut to draw an area and start recording it."
        case .fullScreenRecording:
            return "Keyboard shortcut to start or stop full-screen recording."
        case .alternateRecordingFormat:
            return "Stops an active recording using the format opposite the configured default."
        case .recognizeText:
            return "Keyboard shortcut to select an area and copy its recognized text."
        case .pickColor:
            return "Keyboard shortcut to sample an onscreen color and copy it."
        case .renamePreview:
            return "Edits the capture filename while the pointer is over its preview."
        case .openPreviewsInEditor:
            return "Opens the photos and videos selected in Finder, or else the captures in the corner previews, in the editor, one tab each."
        case .toggleCaptureToolbar:
            return "Shows a toolbar along the bottom of the screen with every way to capture, record and measure."
        }
    }

    var hotKeyID: UInt32 {
        switch self {
        case .toggleMeasure: return 1
        case .restoreLastMeasurement: return 14
        case .screenshotScreen: return 3
        case .screenshotSelection: return 4
        case .screenshotWindow: return 5
        case .recognizeText: return 6
        case .fullScreenRecording: return 9
        case .alternateRecordingFormat: return 18
        case .screenshotPage: return 15
        case .screenshotFullPage: return 16
        case .selectionRecording: return 19
        case .pickColor: return 20
        case .renamePreview: return 23
        case .openPreviewsInEditor: return 24
        case .toggleCaptureToolbar: return 25
        }
    }
}

extension AppShortcut {
    static let defaultRenamePreview = AppShortcut(
        keyCode: UInt32(kVK_ANSI_R), modifiers: [], keyLabel: "R"
    )
    static let defaultToggleCaptureToolbar = AppShortcut(
        keyCode: UInt32(kVK_ANSI_9), modifiers: [.command, .shift], keyLabel: "9"
    )
    static let previousDefaultToggleCaptureToolbar = AppShortcut(
        keyCode: UInt32(kVK_ANSI_8), modifiers: [.command, .shift], keyLabel: "8"
    )
    /// E for edit; only taken from other apps while previews are showing.
    static let defaultOpenPreviewsInEditor = AppShortcut(
        keyCode: UInt32(kVK_ANSI_E), modifiers: [.command, .shift], keyLabel: "E"
    )

    var isMeasurementHistoryShortcut: Bool {
        modifiers == .command
            && (keyCode == UInt32(kVK_ANSI_Z) || keyCode == UInt32(kVK_ANSI_Y))
    }

    static let defaultMeasure = AppShortcut(
        keyCode: UInt32(kVK_ANSI_M),
        modifiers: .option,
        keyLabel: "M"
    )
    static let defaultRestoreLastMeasurement = AppShortcut(
        keyCode: UInt32(kVK_ANSI_M),
        modifiers: [.command, .option],
        keyLabel: "M"
    )
    static let defaultScreenshotScreen = AppShortcut(
        keyCode: UInt32(kVK_ANSI_1),
        modifiers: [.command, .shift],
        keyLabel: "1"
    )
    static let defaultScreenshotSelection = AppShortcut(
        keyCode: UInt32(kVK_ANSI_2),
        modifiers: [.command, .shift],
        keyLabel: "2"
    )
    static let defaultScreenshotWindow = AppShortcut(
        keyCode: UInt32(kVK_ANSI_3),
        modifiers: [.command, .shift],
        keyLabel: "3"
    )
    static let defaultRecognizeText = AppShortcut(
        keyCode: UInt32(kVK_ANSI_4),
        modifiers: [.command, .shift],
        keyLabel: "4"
    )
    static let defaultPickColor = AppShortcut(
        keyCode: UInt32(kVK_ANSI_Z),
        modifiers: .option,
        keyLabel: "Z"
    )
    static let defaultScreenshotPage = AppShortcut(
        keyCode: UInt32(kVK_ANSI_5),
        modifiers: [.command, .shift],
        keyLabel: "5"
    )
    static let defaultScreenshotFullPage = AppShortcut(
        keyCode: UInt32(kVK_ANSI_6),
        modifiers: [.command, .shift],
        keyLabel: "6"
    )
    static let defaultFullScreenRecording = AppShortcut(
        keyCode: UInt32(kVK_ANSI_7),
        modifiers: [.command, .shift],
        keyLabel: "7"
    )
    static let defaultSelectionRecording = AppShortcut(
        keyCode: UInt32(kVK_ANSI_8),
        modifiers: [.command, .shift],
        keyLabel: "8"
    )
    static let previousDefaultSelectionRecording = AppShortcut(
        keyCode: UInt32(kVK_ANSI_7),
        modifiers: [.command, .shift],
        keyLabel: "7"
    )
    static let defaultAlternateRecordingFormat = AppShortcut(
        keyCode: UInt32(kVK_ANSI_G),
        modifiers: .command,
        keyLabel: "G"
    )
}
