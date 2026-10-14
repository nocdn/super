//
//  AppSettings.swift
//  snap
//
//  Autosaving preferences shared by the native Settings window and services.
//

import SharedUI
import Combine
import Foundation

nonisolated enum SnapPreferenceKey {
    static let restorePreviewAfterDrop = "snap.general.restore-preview-after-drop"
    static let dismissPreviewAfterPaste = "snap.general.dismiss-preview-after-paste"
    static let dismissPreviewAfterRename = "snap.general.dismiss-preview-after-rename"
    static let keepOriginalOnPreviewRename = "snap.general.keep-original-on-preview-rename"
    static let keepOriginalOnPreviewConversion = "snap.general.keep-original-on-preview-conversion"
    static let renamePreviewShortcut = "snap.shortcuts.rename-preview"
    static let openPreviewsInEditorShortcut = "snap.shortcuts.open-previews-in-editor"
    static let toggleCaptureToolbarShortcut = "snap.shortcuts.capture-toolbar"
    static let restorePreviousApplicationFocus = "snap.general.restore-previous-application-focus"
    static let lenientTolerance = "snap.measuring.tolerance.lenient"
    static let mediumTolerance = "snap.measuring.tolerance.medium"
    static let strictTolerance = "snap.measuring.tolerance.strict"
    static let scrollToScrubTolerances = "snap.measuring.tolerance.scroll-to-scrub"
    static let defaultTolerance = "snap.measuring.tolerance.default"
    static let allowMeasurementsAcrossDisplays = "snap.measuring.allow-across-displays"
    static let recordingFrameRate = "snap.recording.frame-rate"
    static let recordingFormat = "snap.recording.format"
    static let recordingScale = "snap.recording.scale"
    static let recordingAudioEnabled = "snap.recording.audio-enabled"
    static let recordingAudioSource = "snap.recording.audio-source"
    static let picturePreviewPlacement = "snap.pictures.preview-placement"
    static let recordingPreviewPlacement = "snap.recording.preview-placement"
    static let freezeScreenWhileSelectingArea = "snap.pictures.freeze-screen-while-selecting-area"
    static let pictureIncludesCursor = "snap.pictures.include-cursor"
    static let pictureFilenameTemplate = "snap.pictures.filename-template"
    static let recordingFilenameTemplate = "snap.recording.filename-template"
    static let pictureLowercaseAppName = "snap.pictures.lowercase-app-name"
    static let recordingLowercaseAppName = "snap.recording.lowercase-app-name"
    static let pictureAutomaticallyCopies = "snap.pictures.automatically-copies"
    static let pictureAutomaticallySaves = "snap.pictures.automatically-saves"
    static let pictureSaveFolderPath = "snap.pictures.save-folder-path"
    static let recordingAutomaticallyCopies = "snap.recording.automatically-copies"
    static let recordingAutomaticallySaves = "snap.recording.automatically-saves"
    static let recordingSaveFolderPath = "snap.recording.save-folder-path"
    static let automaticallyStripOCRLineBreaks = "snap.ocr.automatically-strip-line-breaks"
    static let ocrRecognizeQRCodes = "snap.ocr.recognize-qr-codes"
    static let ocrSumNumbersWithControl = "snap.ocr.sum-numbers-with-control"
    static let ocrUsesCommaDecimalSeparator = "snap.ocr.uses-comma-decimal-separator"
    static let ocrRecognitionMode = "snap.ocr.recognition-mode"
    static let colorCopyFormat = "snap.color.copy-format"
    static let colorPillDuration = "snap.color.pill-duration"
    static let includeColorPickerLoupeInCaptures = "snap.color.include-loupe-in-captures"
    static let defaultColorPickerZoom = "snap.color.default-zoom"
    static let measureShortcut = "snap.shortcuts.measure"
    static let restoreLastMeasurementShortcut = "snap.shortcuts.restore-last-measurement"
    static let screenshotScreenShortcut = "snap.shortcuts.screenshot-screen"
    static let screenshotSelectionShortcut = "snap.shortcuts.screenshot-selection"
    static let screenshotWindowShortcut = "snap.shortcuts.screenshot-window"
    static let screenshotPageShortcut = "snap.shortcuts.screenshot-page"
    static let screenshotFullPageShortcut = "snap.shortcuts.screenshot-full-page"
    static let selectionRecordingShortcut = "snap.shortcuts.selection-recording"
    static let fullScreenRecordingShortcut = "snap.shortcuts.full-screen-recording"
    static let alternateRecordingFormatShortcut = "snap.shortcuts.alternate-recording-format"
    static let recognizeTextShortcut = "snap.shortcuts.recognize-text"
    static let pickColorShortcut = "snap.shortcuts.pick-color"
    static let recordingShortcutDefaultsMoved = "snap.shortcuts.recording-defaults-moved"
}

nonisolated enum RecordingFormat: String, CaseIterable, Identifiable, Sendable {
    case mp4
    case gif

    static let defaultValue: Self = .mp4

    var id: String { rawValue }
    var displayName: String { ".\(rawValue)" }

    var alternate: Self {
        switch self {
        case .mp4: return .gif
        case .gif: return .mp4
        }
    }
}

nonisolated enum RecordingAudioSource: String, CaseIterable, Identifiable, Sendable {
    case internalAudio = "internal"
    case microphone
    /// The Mac's sound and the microphone, each on its own track.
    case both

    static let defaultValue: Self = .internalAudio

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .internalAudio: return "Internal"
        case .microphone: return "Microphone"
        case .both: return "Both"
        }
    }

    var capturesSystemAudio: Bool { self != .microphone }
    var capturesMicrophone: Bool { self != .internalAudio }

    /// The Mac's sound is recorded in stereo, the microphone in mono.
    static let systemChannelCount = 2
    static let microphoneChannelCount = 1
}

/// Multiplier applied to display points when sizing recorded video.
/// On most Macs the backing scale is 2×, so 2× is full native resolution.
nonisolated enum RecordingScale: String, CaseIterable, Identifiable, Sendable {
    case twoX = "2x"
    case oneX = "1x"
    case halfX = "0.5x"
    case quarterX = "0.25x"

    static let defaultValue: Self = .twoX

    var id: String { rawValue }
    var displayName: String { rawValue }

    /// Multiplier of AppKit points → output pixels (before even-dimension rounding).
    var multiplier: Double {
        switch self {
        case .twoX: return 2
        case .oneX: return 1
        case .halfX: return 0.5
        case .quarterX: return 0.25
        }
    }

    /// Even H.264-friendly output size for a region measured in points.
    func outputPixelSize(
        pointWidth: Double,
        pointHeight: Double,
        backingScale: Double
    ) -> (width: Int, height: Int) {
        let scale = min(backingScale, multiplier)
        var width = max(2, Int((pointWidth * scale).rounded()))
        var height = max(2, Int((pointHeight * scale).rounded()))
        if width % 2 != 0 { width -= 1 }
        if height % 2 != 0 { height -= 1 }
        return (max(2, width), max(2, height))
    }

    /// Menu label, e.g. `2x · 3024 × 1964`.
    func menuLabel(
        pointWidth: Double,
        pointHeight: Double,
        backingScale: Double
    ) -> String {
        let size = outputPixelSize(
            pointWidth: pointWidth,
            pointHeight: pointHeight,
            backingScale: backingScale
        )
        return "\(rawValue) · \(size.width) × \(size.height)"
    }
}

nonisolated enum PreviewPlacement: String, CaseIterable, Identifiable, Sendable {
    case bottomRight
    case bottomLeft
    case topRight
    case topLeft
    case disabled

    static let defaultValue: Self = .bottomRight

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .bottomRight: return "Bottom Right (default)"
        case .bottomLeft: return "Bottom Left"
        case .topRight: return "Top Right"
        case .topLeft: return "Top Left"
        case .disabled: return "Disabled"
        }
    }

}

nonisolated enum OCRRecognitionMode: String, CaseIterable, Identifiable, Sendable {
    case accurate
    case fast
    case llm

    static let defaultValue: Self = .accurate

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .accurate: return "Accurate"
        case .fast: return "Fast"
        case .llm: return "LLM"
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var restorePreviewAfterDrop: Bool {
        didSet {
            defaults.set(
                restorePreviewAfterDrop,
                forKey: SnapPreferenceKey.restorePreviewAfterDrop
            )
        }
    }

    @Published var dismissPreviewAfterPaste: Bool {
        didSet {
            defaults.set(
                dismissPreviewAfterPaste,
                forKey: SnapPreferenceKey.dismissPreviewAfterPaste
            )
        }
    }

    @Published var restorePreviousApplicationFocus: Bool {
        didSet {
            defaults.set(
                restorePreviousApplicationFocus,
                forKey: SnapPreferenceKey.restorePreviousApplicationFocus
            )
        }
    }

    @Published var dismissPreviewAfterRename: Bool {
        didSet {
            defaults.set(dismissPreviewAfterRename, forKey: SnapPreferenceKey.dismissPreviewAfterRename)
        }
    }

    @Published var renamePreviewShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(renamePreviewShortcut, key: SnapPreferenceKey.renamePreviewShortcut)
        }
    }

    @Published var openPreviewsInEditorShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(openPreviewsInEditorShortcut, key: SnapPreferenceKey.openPreviewsInEditorShortcut)
        }
    }

    @Published var toggleCaptureToolbarShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(toggleCaptureToolbarShortcut, key: SnapPreferenceKey.toggleCaptureToolbarShortcut)
        }
    }

    @Published var keepOriginalOnPreviewRename: Bool {
        didSet {
            defaults.set(keepOriginalOnPreviewRename, forKey: SnapPreferenceKey.keepOriginalOnPreviewRename)
        }
    }

    @Published var keepOriginalOnPreviewConversion: Bool {
        didSet {
            defaults.set(keepOriginalOnPreviewConversion, forKey: SnapPreferenceKey.keepOriginalOnPreviewConversion)
        }
    }

    @Published var lenientTolerance: Int {
        didSet {
            let normalized = Self.normalizedTolerance(lenientTolerance)
            if lenientTolerance != normalized {
                lenientTolerance = normalized
                return
            }
            defaults.set(lenientTolerance, forKey: SnapPreferenceKey.lenientTolerance)
            measurementToleranceDidChange(from: oldValue, to: lenientTolerance)
        }
    }

    @Published var mediumTolerance: Int {
        didSet {
            let normalized = Self.normalizedTolerance(mediumTolerance)
            if mediumTolerance != normalized {
                mediumTolerance = normalized
                return
            }
            defaults.set(mediumTolerance, forKey: SnapPreferenceKey.mediumTolerance)
            measurementToleranceDidChange(from: oldValue, to: mediumTolerance)
        }
    }

    @Published var strictTolerance: Int {
        didSet {
            let normalized = Self.normalizedTolerance(strictTolerance)
            if strictTolerance != normalized {
                strictTolerance = normalized
                return
            }
            defaults.set(strictTolerance, forKey: SnapPreferenceKey.strictTolerance)
            measurementToleranceDidChange(from: oldValue, to: strictTolerance)
        }
    }

    /// When enabled, measure-mode scroll scrubs a continuous 1…100 threshold
    /// instead of cycling the three discrete levels.
    @Published var scrollToScrubTolerances: Bool {
        didSet {
            defaults.set(
                scrollToScrubTolerances,
                forKey: SnapPreferenceKey.scrollToScrubTolerances
            )
            MeasurementSession.shared.measurementScrollModeDidChange()
        }
    }

    /// Starting continuous threshold when scroll-to-scrub is enabled.
    @Published var defaultTolerance: Int {
        didSet {
            let normalized = Self.normalizedContinuousTolerance(defaultTolerance)
            if defaultTolerance != normalized {
                defaultTolerance = normalized
                return
            }
            defaults.set(defaultTolerance, forKey: SnapPreferenceKey.defaultTolerance)
        }
    }

    /// Live measurement tolerance to apply when measure mode starts.
    var initialMeasurementTolerance: MeasurementTolerance {
        if scrollToScrubTolerances {
            return .scrubbing(defaultTolerance)
        }
        return .defaultLevel
    }

    @Published var allowMeasurementsAcrossDisplays: Bool {
        didSet {
            defaults.set(
                allowMeasurementsAcrossDisplays,
                forKey: SnapPreferenceKey.allowMeasurementsAcrossDisplays
            )
            HeldMeasurementSnapshot.shared.updateFromCurrentState()
        }
    }

    @Published var recordingFrameRate: RecordingFrameRate {
        didSet {
            defaults.set(recordingFrameRate.rawValue, forKey: SnapPreferenceKey.recordingFrameRate)
        }
    }

    @Published var recordingFormat: RecordingFormat {
        didSet {
            defaults.set(recordingFormat.rawValue, forKey: SnapPreferenceKey.recordingFormat)
        }
    }

    @Published var recordingScale: RecordingScale {
        didSet {
            defaults.set(recordingScale.rawValue, forKey: SnapPreferenceKey.recordingScale)
        }
    }

    @Published var recordingAudioEnabled: Bool {
        didSet {
            defaults.set(recordingAudioEnabled, forKey: SnapPreferenceKey.recordingAudioEnabled)
        }
    }

    @Published var recordingAudioSource: RecordingAudioSource {
        didSet {
            defaults.set(
                recordingAudioSource.rawValue,
                forKey: SnapPreferenceKey.recordingAudioSource
            )
        }
    }

    @Published var picturePreviewPlacement: PreviewPlacement {
        didSet {
            defaults.set(
                picturePreviewPlacement.rawValue,
                forKey: SnapPreferenceKey.picturePreviewPlacement
            )
        }
    }

    @Published var recordingPreviewPlacement: PreviewPlacement {
        didSet {
            defaults.set(
                recordingPreviewPlacement.rawValue,
                forKey: SnapPreferenceKey.recordingPreviewPlacement
            )
        }
    }

    @Published var freezeScreenWhileSelectingArea: Bool {
        didSet {
            defaults.set(
                freezeScreenWhileSelectingArea,
                forKey: SnapPreferenceKey.freezeScreenWhileSelectingArea
            )
        }
    }

    @Published var pictureIncludesCursor: Bool {
        didSet {
            defaults.set(pictureIncludesCursor, forKey: SnapPreferenceKey.pictureIncludesCursor)
        }
    }

    @Published var pictureFilenameTemplate: String {
        didSet {
            defaults.set(pictureFilenameTemplate, forKey: SnapPreferenceKey.pictureFilenameTemplate)
        }
    }

    @Published var recordingFilenameTemplate: String {
        didSet {
            defaults.set(recordingFilenameTemplate, forKey: SnapPreferenceKey.recordingFilenameTemplate)
        }
    }

    @Published var pictureLowercaseAppName: Bool {
        didSet {
            defaults.set(pictureLowercaseAppName, forKey: SnapPreferenceKey.pictureLowercaseAppName)
        }
    }

    @Published var recordingLowercaseAppName: Bool {
        didSet {
            defaults.set(recordingLowercaseAppName, forKey: SnapPreferenceKey.recordingLowercaseAppName)
        }
    }

    @Published var pictureAutomaticallyCopies: Bool {
        didSet {
            defaults.set(
                pictureAutomaticallyCopies,
                forKey: SnapPreferenceKey.pictureAutomaticallyCopies
            )
        }
    }

    @Published var pictureAutomaticallySaves: Bool {
        didSet {
            defaults.set(
                pictureAutomaticallySaves,
                forKey: SnapPreferenceKey.pictureAutomaticallySaves
            )
        }
    }

    @Published var pictureSaveFolderPath: String {
        didSet {
            defaults.set(pictureSaveFolderPath, forKey: SnapPreferenceKey.pictureSaveFolderPath)
        }
    }

    @Published var recordingAutomaticallyCopies: Bool {
        didSet {
            defaults.set(
                recordingAutomaticallyCopies,
                forKey: SnapPreferenceKey.recordingAutomaticallyCopies
            )
        }
    }

    @Published var recordingAutomaticallySaves: Bool {
        didSet {
            defaults.set(
                recordingAutomaticallySaves,
                forKey: SnapPreferenceKey.recordingAutomaticallySaves
            )
        }
    }

    @Published var recordingSaveFolderPath: String {
        didSet {
            defaults.set(recordingSaveFolderPath, forKey: SnapPreferenceKey.recordingSaveFolderPath)
        }
    }

    @Published var automaticallyStripOCRLineBreaks: Bool {
        didSet {
            defaults.set(
                automaticallyStripOCRLineBreaks,
                forKey: SnapPreferenceKey.automaticallyStripOCRLineBreaks
            )
        }
    }

    /// When enabled, OCR selections also scan for QR codes via Vision and prefer
    /// a decoded payload over plain text when one is found.
    @Published var ocrRecognizeQRCodes: Bool {
        didSet {
            defaults.set(
                ocrRecognizeQRCodes,
                forKey: SnapPreferenceKey.ocrRecognizeQRCodes
            )
        }
    }

    /// When enabled, holding Control at OCR mouse-up sums real numbers in the
    /// selection and copies the total instead of the raw recognized text.
    @Published var ocrSumNumbersWithControl: Bool {
        didSet {
            defaults.set(
                ocrSumNumbersWithControl,
                forKey: SnapPreferenceKey.ocrSumNumbersWithControl
            )
        }
    }

    @Published var ocrUsesCommaDecimalSeparator: Bool {
        didSet {
            defaults.set(
                ocrUsesCommaDecimalSeparator,
                forKey: SnapPreferenceKey.ocrUsesCommaDecimalSeparator
            )
        }
    }

    @Published var ocrRecognitionMode: OCRRecognitionMode {
        didSet {
            defaults.set(ocrRecognitionMode.rawValue, forKey: SnapPreferenceKey.ocrRecognitionMode)
        }
    }

    @Published var colorCopyFormat: ColorCopyFormat {
        didSet {
            defaults.set(colorCopyFormat.rawValue, forKey: SnapPreferenceKey.colorCopyFormat)
        }
    }

    @Published var colorPillDuration: ColorPillDisplayDuration {
        didSet {
            defaults.set(colorPillDuration.rawValue, forKey: SnapPreferenceKey.colorPillDuration)
        }
    }

    @Published var includeColorPickerLoupeInCaptures: Bool {
        didSet {
            defaults.set(
                includeColorPickerLoupeInCaptures,
                forKey: SnapPreferenceKey.includeColorPickerLoupeInCaptures
            )
        }
    }

    @Published var defaultColorPickerZoom: ColorPickerZoom {
        didSet {
            defaults.set(
                defaultColorPickerZoom.rawValue,
                forKey: SnapPreferenceKey.defaultColorPickerZoom
            )
        }
    }

    @Published var measureShortcut: AppShortcut? {
        didSet { shortcutDidChange(measureShortcut, key: SnapPreferenceKey.measureShortcut) }
    }

    @Published var restoreLastMeasurementShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                restoreLastMeasurementShortcut,
                key: SnapPreferenceKey.restoreLastMeasurementShortcut
            )
        }
    }

    @Published var screenshotScreenShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                screenshotScreenShortcut,
                key: SnapPreferenceKey.screenshotScreenShortcut
            )
        }
    }

    @Published var screenshotSelectionShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                screenshotSelectionShortcut,
                key: SnapPreferenceKey.screenshotSelectionShortcut
            )
        }
    }

    @Published var screenshotWindowShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                screenshotWindowShortcut,
                key: SnapPreferenceKey.screenshotWindowShortcut
            )
        }
    }

    @Published var screenshotPageShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                screenshotPageShortcut,
                key: SnapPreferenceKey.screenshotPageShortcut
            )
        }
    }

    @Published var screenshotFullPageShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                screenshotFullPageShortcut,
                key: SnapPreferenceKey.screenshotFullPageShortcut
            )
        }
    }

    @Published var selectionRecordingShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                selectionRecordingShortcut,
                key: SnapPreferenceKey.selectionRecordingShortcut
            )
        }
    }

    @Published var fullScreenRecordingShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                fullScreenRecordingShortcut,
                key: SnapPreferenceKey.fullScreenRecordingShortcut
            )
        }
    }

    @Published var alternateRecordingFormatShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                alternateRecordingFormatShortcut,
                key: SnapPreferenceKey.alternateRecordingFormatShortcut
            )
        }
    }

    @Published var recognizeTextShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                recognizeTextShortcut,
                key: SnapPreferenceKey.recognizeTextShortcut
            )
        }
    }

    @Published var pickColorShortcut: AppShortcut? {
        didSet {
            shortcutDidChange(
                pickColorShortcut,
                key: SnapPreferenceKey.pickColorShortcut
            )
        }
    }

    private let defaults: UserDefaults

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        Self.preserveExistingOptionZAssignment(in: defaults)
        Self.clearReservedMeasurementHistoryShortcuts(in: defaults)
        Self.moveRecordingShortcutsToNewDefaults(in: defaults)
        defaults.register(defaults: Self.shortcutDefaults.mapValues { Self.encodedShortcut($0) })
        defaults.register(defaults: [
            SnapPreferenceKey.restorePreviewAfterDrop: false,
            SnapPreferenceKey.dismissPreviewAfterPaste: true,
            SnapPreferenceKey.dismissPreviewAfterRename: true,
            SnapPreferenceKey.keepOriginalOnPreviewRename: false,
            SnapPreferenceKey.keepOriginalOnPreviewConversion: false,
            SnapPreferenceKey.restorePreviousApplicationFocus: true,
            SnapPreferenceKey.lenientTolerance: 12,
            SnapPreferenceKey.mediumTolerance: 18,
            SnapPreferenceKey.strictTolerance: 26,
            SnapPreferenceKey.scrollToScrubTolerances: false,
            SnapPreferenceKey.defaultTolerance: MeasurementTolerance.continuousDefault,
            SnapPreferenceKey.allowMeasurementsAcrossDisplays: false,
            SnapPreferenceKey.recordingFrameRate: RecordingFrameRate.defaultValue.rawValue,
            SnapPreferenceKey.recordingFormat: RecordingFormat.defaultValue.rawValue,
            SnapPreferenceKey.recordingScale: RecordingScale.defaultValue.rawValue,
            SnapPreferenceKey.recordingAudioEnabled: false,
            SnapPreferenceKey.recordingAudioSource: RecordingAudioSource.defaultValue.rawValue,
            SnapPreferenceKey.picturePreviewPlacement: PreviewPlacement.defaultValue.rawValue,
            SnapPreferenceKey.recordingPreviewPlacement: PreviewPlacement.defaultValue.rawValue,
            SnapPreferenceKey.freezeScreenWhileSelectingArea: false,
            SnapPreferenceKey.pictureIncludesCursor: false,
            SnapPreferenceKey.pictureFilenameTemplate: MediaFilenameTemplate.captureDefault,
            SnapPreferenceKey.recordingFilenameTemplate: MediaFilenameTemplate.recordingDefault,
            SnapPreferenceKey.pictureLowercaseAppName: false,
            SnapPreferenceKey.recordingLowercaseAppName: false,
            SnapPreferenceKey.pictureAutomaticallyCopies: true,
            SnapPreferenceKey.pictureAutomaticallySaves: false,
            SnapPreferenceKey.pictureSaveFolderPath: Self.defaultSaveFolderPath,
            SnapPreferenceKey.recordingAutomaticallyCopies: true,
            SnapPreferenceKey.recordingAutomaticallySaves: true,
            SnapPreferenceKey.recordingSaveFolderPath: Self.defaultSaveFolderPath,
            SnapPreferenceKey.automaticallyStripOCRLineBreaks: true,
            SnapPreferenceKey.ocrRecognizeQRCodes: true,
            SnapPreferenceKey.ocrSumNumbersWithControl: true,
            SnapPreferenceKey.ocrUsesCommaDecimalSeparator: false,
            SnapPreferenceKey.ocrRecognitionMode: OCRRecognitionMode.defaultValue.rawValue,
            SnapPreferenceKey.colorCopyFormat: ColorCopyFormat.defaultValue.rawValue,
            SnapPreferenceKey.colorPillDuration: ColorPillDisplayDuration.defaultValue.rawValue,
            SnapPreferenceKey.includeColorPickerLoupeInCaptures: true,
            SnapPreferenceKey.defaultColorPickerZoom: ColorPickerZoom.defaultValue.rawValue,
        ])

        restorePreviewAfterDrop = defaults.bool(
            forKey: SnapPreferenceKey.restorePreviewAfterDrop
        )
        dismissPreviewAfterPaste = defaults.bool(
            forKey: SnapPreferenceKey.dismissPreviewAfterPaste
        )
        dismissPreviewAfterRename = defaults.bool(forKey: SnapPreferenceKey.dismissPreviewAfterRename)
        keepOriginalOnPreviewRename = defaults.bool(forKey: SnapPreferenceKey.keepOriginalOnPreviewRename)
        keepOriginalOnPreviewConversion = defaults.bool(forKey: SnapPreferenceKey.keepOriginalOnPreviewConversion)
        renamePreviewShortcut = Self.decodedShortcut(
            from: defaults, key: SnapPreferenceKey.renamePreviewShortcut, fallback: .defaultRenamePreview
        )
        openPreviewsInEditorShortcut = Self.decodedShortcut(
            from: defaults, key: SnapPreferenceKey.openPreviewsInEditorShortcut, fallback: .defaultOpenPreviewsInEditor
        )
        toggleCaptureToolbarShortcut = Self.decodedShortcut(
            from: defaults, key: SnapPreferenceKey.toggleCaptureToolbarShortcut, fallback: .defaultToggleCaptureToolbar
        )
        restorePreviousApplicationFocus = defaults.bool(
            forKey: SnapPreferenceKey.restorePreviousApplicationFocus
        )
        lenientTolerance = Self.normalizedTolerance(
            defaults.integer(forKey: SnapPreferenceKey.lenientTolerance)
        )
        mediumTolerance = Self.normalizedTolerance(
            defaults.integer(forKey: SnapPreferenceKey.mediumTolerance)
        )
        strictTolerance = Self.normalizedTolerance(
            defaults.integer(forKey: SnapPreferenceKey.strictTolerance)
        )
        scrollToScrubTolerances = defaults.bool(
            forKey: SnapPreferenceKey.scrollToScrubTolerances
        )
        defaultTolerance = Self.normalizedContinuousTolerance(
            defaults.integer(forKey: SnapPreferenceKey.defaultTolerance)
        )
        allowMeasurementsAcrossDisplays = defaults.bool(
            forKey: SnapPreferenceKey.allowMeasurementsAcrossDisplays
        )
        recordingFrameRate = RecordingFrameRate(
            rawValue: defaults.integer(forKey: SnapPreferenceKey.recordingFrameRate)
        ) ?? .defaultValue
        recordingFormat = RecordingFormat(
            rawValue: defaults.string(forKey: SnapPreferenceKey.recordingFormat) ?? ""
        ) ?? .defaultValue
        recordingScale = RecordingScale(
            rawValue: defaults.string(forKey: SnapPreferenceKey.recordingScale) ?? ""
        ) ?? .defaultValue
        recordingAudioEnabled = defaults.bool(
            forKey: SnapPreferenceKey.recordingAudioEnabled
        )
        recordingAudioSource = RecordingAudioSource(
            rawValue: defaults.string(forKey: SnapPreferenceKey.recordingAudioSource) ?? ""
        ) ?? .defaultValue
        picturePreviewPlacement = PreviewPlacement(
            rawValue: defaults.string(forKey: SnapPreferenceKey.picturePreviewPlacement) ?? ""
        ) ?? .defaultValue
        recordingPreviewPlacement = PreviewPlacement(
            rawValue: defaults.string(forKey: SnapPreferenceKey.recordingPreviewPlacement) ?? ""
        ) ?? .defaultValue
        freezeScreenWhileSelectingArea = defaults.bool(
            forKey: SnapPreferenceKey.freezeScreenWhileSelectingArea
        )
        pictureIncludesCursor = defaults.bool(forKey: SnapPreferenceKey.pictureIncludesCursor)
        let storedPictureFilenameTemplate = defaults.string(
            forKey: SnapPreferenceKey.pictureFilenameTemplate
        ) ?? MediaFilenameTemplate.captureDefault
        let migratedPictureFilenameTemplate = MediaFilenameTemplate.migratingLegacyDatePlaceholder(
            in: storedPictureFilenameTemplate
        )
        let storedRecordingFilenameTemplate = defaults.string(
            forKey: SnapPreferenceKey.recordingFilenameTemplate
        ) ?? MediaFilenameTemplate.recordingDefault
        let migratedRecordingFilenameTemplate = MediaFilenameTemplate.migratingLegacyDatePlaceholder(
            in: storedRecordingFilenameTemplate
        )
        if migratedPictureFilenameTemplate != storedPictureFilenameTemplate {
            defaults.set(
                migratedPictureFilenameTemplate,
                forKey: SnapPreferenceKey.pictureFilenameTemplate
            )
        }
        if migratedRecordingFilenameTemplate != storedRecordingFilenameTemplate {
            defaults.set(
                migratedRecordingFilenameTemplate,
                forKey: SnapPreferenceKey.recordingFilenameTemplate
            )
        }
        pictureFilenameTemplate = migratedPictureFilenameTemplate
        recordingFilenameTemplate = migratedRecordingFilenameTemplate
        pictureLowercaseAppName = defaults.bool(
            forKey: SnapPreferenceKey.pictureLowercaseAppName
        )
        recordingLowercaseAppName = defaults.bool(
            forKey: SnapPreferenceKey.recordingLowercaseAppName
        )
        pictureAutomaticallyCopies = defaults.bool(
            forKey: SnapPreferenceKey.pictureAutomaticallyCopies
        )
        pictureAutomaticallySaves = defaults.bool(
            forKey: SnapPreferenceKey.pictureAutomaticallySaves
        )
        pictureSaveFolderPath = defaults.string(
            forKey: SnapPreferenceKey.pictureSaveFolderPath
        ) ?? Self.defaultSaveFolderPath
        recordingAutomaticallyCopies = defaults.bool(
            forKey: SnapPreferenceKey.recordingAutomaticallyCopies
        )
        recordingAutomaticallySaves = defaults.bool(
            forKey: SnapPreferenceKey.recordingAutomaticallySaves
        )
        recordingSaveFolderPath = defaults.string(
            forKey: SnapPreferenceKey.recordingSaveFolderPath
        ) ?? Self.defaultSaveFolderPath
        automaticallyStripOCRLineBreaks = defaults.bool(
            forKey: SnapPreferenceKey.automaticallyStripOCRLineBreaks
        )
        ocrRecognizeQRCodes = defaults.bool(
            forKey: SnapPreferenceKey.ocrRecognizeQRCodes
        )
        ocrSumNumbersWithControl = defaults.bool(
            forKey: SnapPreferenceKey.ocrSumNumbersWithControl
        )
        ocrUsesCommaDecimalSeparator = defaults.bool(
            forKey: SnapPreferenceKey.ocrUsesCommaDecimalSeparator
        )
        ocrRecognitionMode = OCRRecognitionMode(
            rawValue: defaults.string(forKey: SnapPreferenceKey.ocrRecognitionMode) ?? ""
        ) ?? .defaultValue
        colorCopyFormat = ColorCopyFormat(
            rawValue: defaults.string(forKey: SnapPreferenceKey.colorCopyFormat) ?? ""
        ) ?? .defaultValue
        colorPillDuration = ColorPillDisplayDuration(
            rawValue: defaults.integer(forKey: SnapPreferenceKey.colorPillDuration)
        ) ?? .defaultValue
        includeColorPickerLoupeInCaptures = defaults.bool(
            forKey: SnapPreferenceKey.includeColorPickerLoupeInCaptures
        )
        defaultColorPickerZoom = ColorPickerZoom(
            rawValue: defaults.integer(forKey: SnapPreferenceKey.defaultColorPickerZoom)
        ) ?? .defaultValue
        measureShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.measureShortcut,
            fallback: .defaultMeasure
        )
        restoreLastMeasurementShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.restoreLastMeasurementShortcut,
            fallback: .defaultRestoreLastMeasurement
        )
        screenshotScreenShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.screenshotScreenShortcut,
            fallback: .defaultScreenshotScreen
        )
        screenshotSelectionShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.screenshotSelectionShortcut,
            fallback: .defaultScreenshotSelection
        )
        screenshotWindowShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.screenshotWindowShortcut,
            fallback: .defaultScreenshotWindow
        )
        screenshotPageShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.screenshotPageShortcut,
            fallback: .defaultScreenshotPage
        )
        screenshotFullPageShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.screenshotFullPageShortcut,
            fallback: .defaultScreenshotFullPage
        )
        selectionRecordingShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.selectionRecordingShortcut,
            fallback: .defaultSelectionRecording
        )
        fullScreenRecordingShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.fullScreenRecordingShortcut,
            fallback: .defaultFullScreenRecording
        )
        alternateRecordingFormatShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.alternateRecordingFormatShortcut,
            fallback: .defaultAlternateRecordingFormat
        )
        recognizeTextShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.recognizeTextShortcut,
            fallback: .defaultRecognizeText
        )
        pickColorShortcut = Self.decodedShortcut(
            from: defaults,
            key: SnapPreferenceKey.pickColorShortcut,
            fallback: .defaultPickColor
        )
    }

    func shortcut(for action: AppShortcutAction) -> AppShortcut? {
        switch action {
        case .toggleMeasure: return measureShortcut
        case .restoreLastMeasurement: return restoreLastMeasurementShortcut
        case .screenshotScreen: return screenshotScreenShortcut
        case .screenshotSelection: return screenshotSelectionShortcut
        case .screenshotWindow: return screenshotWindowShortcut
        case .screenshotPage: return screenshotPageShortcut
        case .screenshotFullPage: return screenshotFullPageShortcut
        case .selectionRecording: return selectionRecordingShortcut
        case .fullScreenRecording: return fullScreenRecordingShortcut
        case .alternateRecordingFormat: return alternateRecordingFormatShortcut
        case .recognizeText: return recognizeTextShortcut
        case .pickColor: return pickColorShortcut
        case .renamePreview: return renamePreviewShortcut
        case .openPreviewsInEditor: return openPreviewsInEditorShortcut
        case .toggleCaptureToolbar: return toggleCaptureToolbarShortcut
        }
    }

    func setShortcut(_ shortcut: AppShortcut?, for action: AppShortcutAction) {
        switch action {
        case .toggleMeasure: measureShortcut = shortcut
        case .restoreLastMeasurement: restoreLastMeasurementShortcut = shortcut
        case .screenshotScreen: screenshotScreenShortcut = shortcut
        case .screenshotSelection: screenshotSelectionShortcut = shortcut
        case .screenshotWindow: screenshotWindowShortcut = shortcut
        case .screenshotPage: screenshotPageShortcut = shortcut
        case .screenshotFullPage: screenshotFullPageShortcut = shortcut
        case .selectionRecording: selectionRecordingShortcut = shortcut
        case .fullScreenRecording: fullScreenRecordingShortcut = shortcut
        case .alternateRecordingFormat: alternateRecordingFormatShortcut = shortcut
        case .recognizeText: recognizeTextShortcut = shortcut
        case .pickColor: pickColorShortcut = shortcut
        case .renamePreview: renamePreviewShortcut = shortcut
        case .openPreviewsInEditor: openPreviewsInEditorShortcut = shortcut
        case .toggleCaptureToolbar: toggleCaptureToolbarShortcut = shortcut
        }
    }

    func actionUsingShortcut(
        _ shortcut: AppShortcut,
        excluding excludedAction: AppShortcutAction
    ) -> AppShortcutAction? {
        AppShortcutAction.allCases.first {
            $0 != excludedAction && self.shortcut(for: $0) == shortcut
        }
    }

    private static func normalizedTolerance(_ value: Int) -> Int {
        min(441, max(0, value))
    }

    nonisolated static var defaultSaveFolderPath: String {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
            ?? NSHomeDirectory() + "/Downloads"
    }

    private static func normalizedContinuousTolerance(_ value: Int) -> Int {
        MeasurementTolerance.normalizedContinuous(value)
    }

    private static func encodedShortcut(_ shortcut: AppShortcut?) -> Data {
        // All values are compile-time known and Codable. Falling back to empty
        // data would simply cause the corresponding default to be used.
        (try? JSONEncoder().encode(StoredAppShortcut(shortcut: shortcut))) ?? Data()
    }

    private static func decodedShortcut(
        from defaults: UserDefaults,
        key: String,
        fallback: AppShortcut?
    ) -> AppShortcut? {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode(StoredAppShortcut.self, from: data) else {
            return fallback
        }
        return stored.shortcut
    }

    /// Preserve an existing user-assigned ⌥Z binding when this action first
    /// appears. Persisting nil prevents the registered default from returning.
    private static func preserveExistingOptionZAssignment(in defaults: UserDefaults) {
        guard defaults.object(forKey: SnapPreferenceKey.pickColorShortcut) == nil else {
            return
        }
        let existingKeys = [
            SnapPreferenceKey.measureShortcut,
            SnapPreferenceKey.restoreLastMeasurementShortcut,
            SnapPreferenceKey.screenshotScreenShortcut,
            SnapPreferenceKey.screenshotSelectionShortcut,
            SnapPreferenceKey.screenshotWindowShortcut,
            SnapPreferenceKey.screenshotPageShortcut,
            SnapPreferenceKey.screenshotFullPageShortcut,
            SnapPreferenceKey.selectionRecordingShortcut,
            SnapPreferenceKey.fullScreenRecordingShortcut,
            SnapPreferenceKey.alternateRecordingFormatShortcut,
            SnapPreferenceKey.recognizeTextShortcut,
        ]
        let hasConflict = existingKeys.contains { key in
            guard let data = defaults.data(forKey: key),
                  let stored = try? JSONDecoder().decode(
                    StoredAppShortcut.self,
                    from: data
                  ) else { return false }
            return stored.shortcut == .defaultPickColor
        }
        if hasConflict {
            defaults.set(
                encodedShortcut(nil),
                forKey: SnapPreferenceKey.pickColorShortcut
            )
        }
    }

    private static func clearReservedMeasurementHistoryShortcuts(in defaults: UserDefaults) {
        let keys = [
            SnapPreferenceKey.measureShortcut,
            SnapPreferenceKey.restoreLastMeasurementShortcut,
            SnapPreferenceKey.screenshotScreenShortcut,
            SnapPreferenceKey.screenshotSelectionShortcut,
            SnapPreferenceKey.screenshotWindowShortcut,
            SnapPreferenceKey.screenshotPageShortcut,
            SnapPreferenceKey.screenshotFullPageShortcut,
            SnapPreferenceKey.selectionRecordingShortcut,
            SnapPreferenceKey.fullScreenRecordingShortcut,
            SnapPreferenceKey.alternateRecordingFormatShortcut,
            SnapPreferenceKey.recognizeTextShortcut,
            SnapPreferenceKey.pickColorShortcut,
            SnapPreferenceKey.renamePreviewShortcut,
            SnapPreferenceKey.openPreviewsInEditorShortcut,
            SnapPreferenceKey.toggleCaptureToolbarShortcut,
        ]
        for key in keys {
            guard let data = defaults.data(forKey: key),
                  let stored = try? JSONDecoder().decode(StoredAppShortcut.self, from: data),
                  stored.shortcut?.isMeasurementHistoryShortcut == true else { continue }
            defaults.set(encodedShortcut(nil), forKey: key)
        }
    }

    private static let shortcutDefaults: [String: AppShortcut?] = [
        SnapPreferenceKey.renamePreviewShortcut: .defaultRenamePreview,
        SnapPreferenceKey.openPreviewsInEditorShortcut: .defaultOpenPreviewsInEditor,
        SnapPreferenceKey.toggleCaptureToolbarShortcut: .defaultToggleCaptureToolbar,
        SnapPreferenceKey.measureShortcut: .defaultMeasure,
        SnapPreferenceKey.restoreLastMeasurementShortcut: .defaultRestoreLastMeasurement,
        SnapPreferenceKey.screenshotScreenShortcut: .defaultScreenshotScreen,
        SnapPreferenceKey.screenshotSelectionShortcut: .defaultScreenshotSelection,
        SnapPreferenceKey.screenshotWindowShortcut: .defaultScreenshotWindow,
        SnapPreferenceKey.screenshotPageShortcut: .defaultScreenshotPage,
        SnapPreferenceKey.screenshotFullPageShortcut: .defaultScreenshotFullPage,
        SnapPreferenceKey.selectionRecordingShortcut: .defaultSelectionRecording,
        SnapPreferenceKey.fullScreenRecordingShortcut: .defaultFullScreenRecording,
        SnapPreferenceKey.alternateRecordingFormatShortcut: .defaultAlternateRecordingFormat,
        SnapPreferenceKey.recognizeTextShortcut: .defaultRecognizeText,
        SnapPreferenceKey.pickColorShortcut: .defaultPickColor,
    ]

    /// Once, moves the recording shortcuts still saved on their earlier
    /// defaults (area ⌘⇧7, full screen none, capture toolbar ⌘⇧8) to
    /// ⌘⇧8, ⌘⇧7 and ⌘⇧9. One the user changed stays, and none moves onto
    /// a shortcut another action ends up with.
    private static func moveRecordingShortcutsToNewDefaults(in defaults: UserDefaults) {
        guard !defaults.bool(forKey: SnapPreferenceKey.recordingShortcutDefaultsMoved) else { return }
        defaults.set(true, forKey: SnapPreferenceKey.recordingShortcutDefaultsMoved)

        let moves: [(key: String, previous: AppShortcut?)] = [
            (SnapPreferenceKey.fullScreenRecordingShortcut, nil),
            (SnapPreferenceKey.selectionRecordingShortcut, .previousDefaultSelectionRecording),
            (SnapPreferenceKey.toggleCaptureToolbarShortcut, .previousDefaultToggleCaptureToolbar),
        ]
        func sameKeys(_ lhs: AppShortcut?, _ rhs: AppShortcut?) -> Bool {
            lhs?.keyCode == rhs?.keyCode && lhs?.modifierFlagsRawValue == rhs?.modifierFlagsRawValue
        }
        func stored(_ key: String) -> AppShortcut?? {
            guard let data = defaults.data(forKey: key),
                  let stored = try? JSONDecoder().decode(StoredAppShortcut.self, from: data) else { return nil }
            return .some(stored.shortcut)
        }

        // What each action ends up with: its saved shortcut, or its default.
        var outcome = shortcutDefaults
        for key in shortcutDefaults.keys {
            if let saved = stored(key) { outcome.updateValue(saved, forKey: key) }
        }
        var moving = Set(moves.compactMap { move -> String? in
            guard let saved = stored(move.key), sameKeys(saved, move.previous) else { return nil }
            outcome.updateValue(shortcutDefaults[move.key] ?? nil, forKey: move.key)
            return move.key
        })
        // Give up any move that clashes, until none do.
        var changed = true
        while changed {
            changed = false
            for move in moves where moving.contains(move.key) {
                let next = outcome[move.key] ?? nil
                let clashes = outcome.contains { key, value in
                    key != move.key && value != nil && sameKeys(value, next)
                }
                guard clashes else { continue }
                moving.remove(move.key)
                outcome.updateValue(move.previous, forKey: move.key)
                changed = true
            }
        }
        for key in moving {
            defaults.set(encodedShortcut(outcome[key] ?? nil), forKey: key)
        }
    }

    private func shortcutDidChange(_ shortcut: AppShortcut?, key: String) {
        defaults.set(Self.encodedShortcut(shortcut), forKey: key)
        HotkeyManager.shared.shortcutsDidChange()
    }

    private func measurementToleranceDidChange(from oldValue: Int, to newValue: Int) {
        guard oldValue != newValue else { return }
        MeasurementSession.shared.measurementTolerancePreferencesDidChange()
    }
}
