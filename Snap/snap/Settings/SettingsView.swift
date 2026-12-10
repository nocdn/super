//
//  SettingsView.swift
//  snap
//

import AppKit
import SharedUI
import FinderSync
import SwiftUI

private enum SettingsLayout {
    static let windowWidth: CGFloat = 570
    static let horizontalPadding: CGFloat = 24
    static let contentWidth = windowWidth - (horizontalPadding * 2)
}

struct SettingsView: View {
    let selectedTab: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Color.clear
                .frame(height: 14)

            switch selectedTab {
            case 0:
                MeasuringSettingsView()
            case 1:
                PicturesSettingsView()
            case 2:
                RecordingSettingsView()
            case 3:
                ScrollView {
                    ExtractSettingsView()
                        .padding(.bottom, 8)
                }
                .frame(height: min(680, (NSScreen.main?.visibleFrame.height ?? 900) - 140))
            case 4:
                GeneralSettingsView()
            default:
                EmptyView()
            }
        }
        .frame(width: SettingsLayout.contentWidth, alignment: .topLeading)
        .padding(SettingsLayout.horizontalPadding)
        .settingsAvoidsInitialTextFieldFocus()
    }
}

private struct GeneralSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var motionSettings = MotionSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SwitchSettingRow(
                isOn: $settings.restorePreviewAfterDrop,
                title: "Return preview after drop",
                subtitle: "Animates a dropped capture back to its preview instead of dismissing it."
            )

            SwitchSettingRow(
                isOn: $settings.dismissPreviewAfterPaste,
                title: "Dismiss preview after paste",
                subtitle: "Hides the latest preview when you paste the capture."
            )

            SnapKeyboardShortcutSettingRow(action: .renamePreview)
            SnapKeyboardShortcutSettingRow(action: .openPreviewsInEditor)

            SwitchSettingRow(
                isOn: $settings.dismissPreviewAfterRename,
                title: "Dismiss preview after rename",
                subtitle: "Hides the preview after the renamed capture is saved."
            )

            SwitchSettingRow(
                isOn: $settings.keepOriginalOnPreviewRename,
                title: "Keep original when renaming",
                subtitle: "Saves a separate copy when only the capture's filename changes."
            )

            SwitchSettingRow(
                isOn: $settings.keepOriginalOnPreviewConversion,
                title: "Keep original when converting",
                subtitle: "Keeps both files when a preview is converted to another format."
            )

            SwitchSettingRow(
                isOn: $settings.restorePreviousApplicationFocus,
                title: "Return focus to previous app",
                subtitle: "Returns keyboard focus to the app you were using after Snap finishes an action."
            )

            FinderContextMenuSettingRow()

            UpdateSettingsRows(appName: "Snap Snap")

            SwitchSettingRow(
                isOn: $motionSettings.isDebugModeEnabled,
                title: "Debug mode",
                subtitle: "Reveals development options for captures and animations."
            )

            if motionSettings.isDebugModeEnabled {
                VStack(alignment: .leading, spacing: 16) {
                    SwitchSettingRow(
                        isOn: $motionSettings.slowAnimationsEnabled,
                        title: "Slow animations",
                        subtitle: "Runs app animations at five times their normal duration."
                    )

                    SwitchSettingRow(
                        isOn: $motionSettings.showPreviewsInFutureCaptures,
                        title: "Show previews in future screenshots",
                        subtitle: "Includes preview rectangles and their animations in later captures and recordings."
                    )

                    SwitchSettingRow(
                        isOn: $motionSettings.hidePreviewShadow,
                        title: "Hide preview shadow",
                        subtitle: "Removes shadows from previews while they animate and after they settle."
                    )

                    SwitchSettingRow(
                        isOn: $motionSettings.showAppInMeetingCaptures,
                        title: "Show app in meeting captures",
                        subtitle: "Lets screen sharing in apps like Google Meet show Snap's overlays, animations, and previews."
                    )
                }
                .padding(.leading, 16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct FinderContextMenuSettingRow: View {
    @State private var isEnabled = FIFinderSyncController.isExtensionEnabled

    var body: some View {
        HStack {
            SettingLabel(
                title: "Finder context menu",
                subtitle: isEnabled
                    ? "Convert to is available when you right-click supported media files."
                    : "Enable the Snap Snap Finder extension to add Convert to."
            )
            Spacer()
            Text(isEnabled ? "On" : "Off")
                .foregroundStyle(isEnabled ? .settingsStatusGranted : .secondary)
            Button(isEnabled ? "Manage…" : "Enable…") {
                FIFinderSyncController.showExtensionManagementInterface()
            }
        }
        .onAppear(perform: refresh)
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.didActivateApplicationNotification
            )
        ) { _ in
            refresh()
        }
    }

    private func refresh() {
        isEnabled = FIFinderSyncController.isExtensionEnabled
    }
}

private struct MeasuringSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SnapKeyboardShortcutSettingRow(action: .toggleMeasure)
            SnapKeyboardShortcutSettingRow(action: .restoreLastMeasurement)

            SwitchSettingRow(
                isOn: $settings.allowMeasurementsAcrossDisplays,
                title: "Allow measurements across displays",
                subtitle: "Lets selected measurements extend onto another display."
            )

            SwitchSettingRow(
                isOn: $settings.scrollToScrubTolerances,
                title: "Scroll to scrub tolerances",
                subtitle: "Scrub through the whole range 1–100 of tolerances."
            )

            if settings.scrollToScrubTolerances {
                settingRow(
                    "Default tolerance",
                    subtitle: "Starting edge sensitivity when measure mode begins.",
                    value: $settings.defaultTolerance
                )
            } else {
                settingRow(
                    "Lenient",
                    subtitle: "Detects subtle color changes as edges.",
                    value: $settings.lenientTolerance
                )
                settingRow(
                    "Medium",
                    subtitle: "Balances edge sensitivity and noise.",
                    value: $settings.mediumTolerance
                )
                settingRow(
                    "Strict",
                    subtitle: "Detects only stronger color changes.",
                    value: $settings.strictTolerance
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingRow(
        _ title: String,
        subtitle: String,
        value: Binding<Int>
    ) -> some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()
            TextField(title, value: value, format: .number)
                .labelsHidden()
                .frame(width: 72, alignment: .trailing)
                .settingsResignsFocusOnCommit()
        }
    }
}

private struct PicturesSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SnapKeyboardShortcutSettingRow(action: .toggleCaptureToolbar)
            SnapKeyboardShortcutSettingRow(action: .screenshotScreen)
            SnapKeyboardShortcutSettingRow(action: .screenshotSelection)
            SnapKeyboardShortcutSettingRow(action: .screenshotWindow)
            SnapKeyboardShortcutSettingRow(action: .screenshotPage)
            SnapKeyboardShortcutSettingRow(action: .screenshotFullPage)

            SwitchSettingRow(
                isOn: $settings.pictureIncludesCursor,
                title: "Show cursor in captures",
                subtitle: "Includes the mouse pointer in screenshots."
            )

            SwitchSettingRow(
                isOn: $settings.freezeScreenWhileSelectingArea,
                title: "Freeze screen while selecting area",
                subtitle: "Keeps on-screen motion still while you choose a screenshot area."
            )

            SwitchSettingRow(
                isOn: $settings.pictureAutomaticallyCopies,
                title: "Automatically copy to clipboard",
                subtitle: "Copies each new capture to the clipboard."
            )

            SwitchSettingRow(
                isOn: $settings.pictureAutomaticallySaves,
                title: "Automatically save",
                subtitle: "Saves each new capture as a PNG file."
            )

            if settings.pictureAutomaticallySaves {
                FolderPickerSetting(
                    folderPath: $settings.pictureSaveFolderPath,
                    mediaName: "captures"
                )
            }

            PreviewPlacementSettingRow(
                selection: $settings.picturePreviewPlacement,
                subtitle: "Chooses where picture previews appear after capture."
            )

            FilenameTemplateSetting(
                template: $settings.pictureFilenameTemplate,
                lowercaseAppName: $settings.pictureLowercaseAppName,
                subtitle: "Names saved pictures with placeholders; .png is added automatically.",
                defaultTemplate: MediaFilenameTemplate.captureDefault
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RecordingSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SnapKeyboardShortcutSettingRow(action: .selectionRecording)
            SnapKeyboardShortcutSettingRow(action: .fullScreenRecording)
            SnapKeyboardShortcutSettingRow(action: .alternateRecordingFormat)

            SwitchSettingRow(
                isOn: $settings.recordingAutomaticallyCopies,
                title: "Automatically copy to clipboard",
                subtitle: "Copies each finished recording to the clipboard."
            )

            SwitchSettingRow(
                isOn: $settings.recordingAutomaticallySaves,
                title: "Automatically save",
                subtitle: "Saves each finished recording as a file."
            )

            if settings.recordingAutomaticallySaves {
                FolderPickerSetting(
                    folderPath: $settings.recordingSaveFolderPath,
                    mediaName: "recordings"
                )
            }

            SettingsMenuRow(
                title: "Frames per second",
                subtitle: "Sets the maximum recording frame rate. 120 FPS requires a 120 Hz display; GIF exports use up to 50 FPS.",
                selection: $settings.recordingFrameRate,
                items: RecordingFrameRate.allCases.map { (id: $0, title: $0.displayName) }
            )

            SettingsMenuRow(
                title: "Recording format",
                subtitle: "Chooses the file type used for saved recordings.",
                selection: $settings.recordingFormat,
                items: RecordingFormat.allCases.map { (id: $0, title: $0.displayName) }
            )

            PreviewPlacementSettingRow(
                selection: $settings.recordingPreviewPlacement,
                subtitle: "Chooses where recording previews appear after capture."
            )

            FilenameTemplateSetting(
                template: $settings.recordingFilenameTemplate,
                lowercaseAppName: $settings.recordingLowercaseAppName,
                subtitle: "Names saved recordings with placeholders; the extension is added automatically.",
                defaultTemplate: MediaFilenameTemplate.recordingDefault
            )

            SettingsMenuRow(
                title: "Recording scale",
                subtitle: "Sets output resolution as a multiple of screen points. On most Macs, 2× is full native resolution.",
                selection: $settings.recordingScale,
                menuWidth: 168,
                items: RecordingScale.allCases.map { (id: $0, title: recordingScaleMenuLabel($0)) }
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Labels use the main display’s point size (e.g. `2x · 3024 × 1964`).
    private func recordingScaleMenuLabel(_ scale: RecordingScale) -> String {
        let screen = NSScreen.main
        let pointWidth = Double(screen?.frame.width ?? 1512)
        let pointHeight = Double(screen?.frame.height ?? 982)
        let backingScale = Double(screen?.backingScaleFactor ?? 2)
        return scale.menuLabel(
            pointWidth: pointWidth,
            pointHeight: pointHeight,
            backingScale: backingScale
        )
    }
}

private struct PreviewPlacementSettingRow: View {
    @Binding var selection: PreviewPlacement
    let subtitle: String

    var body: some View {
        SettingsMenuRow(
            title: "Preview location",
            subtitle: subtitle,
            selection: $selection,
            menuWidth: 190,
            items: PreviewPlacement.allCases.map { (id: $0, title: $0.displayName) }
        )
    }
}

private struct ExtractSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsSectionHeader(title: "OCR")

            SnapKeyboardShortcutSettingRow(action: .recognizeText)

            SettingsMenuRow(
                title: "Recognition mode",
                subtitle: "Accurate and Fast run on-device. LLM uses OpenAI.",
                selection: $settings.ocrRecognitionMode,
                items: OCRRecognitionMode.allCases.map { (id: $0, title: $0.displayName) }
            )

            if settings.ocrRecognitionMode == .llm {
                LLMOCRSettingsView()

                SettingLabel(
                    title: "Text structure",
                    subtitle: "Keeps paragraphs and code indentation. Hold Option at mouse-up to strip line breaks."
                )
            } else {
                SwitchSettingRow(
                    isOn: $settings.automaticallyStripOCRLineBreaks,
                    title: "Automatically strip line breaks",
                    subtitle: "Joins recognized lines into continuous text. Hold Option at mouse-up to invert."
                )
            }

            SwitchSettingRow(
                isOn: $settings.ocrRecognizeQRCodes,
                title: "Recognize QR codes",
                subtitle: "When a selection contains a QR code, decode it and copy the payload instead of OCR text."
            )

            SwitchSettingRow(
                isOn: $settings.ocrSumNumbersWithControl,
                title: "Sum numbers with Control",
                subtitle: "Hold Control at mouse-up to sum real numbers in the selection and copy the total."
            )

            SwitchSettingRow(
                isOn: $settings.ocrUsesCommaDecimalSeparator,
                title: "Use comma decimal separator",
                subtitle: "Treats commas as decimals and periods as thousands, for example 1.234,56."
            )
            .disabled(!settings.ocrSumNumbersWithControl)

            SettingsSectionHeader(title: "Color picker")

            SnapKeyboardShortcutSettingRow(action: .pickColor)

            SwitchSettingRow(
                isOn: $settings.includeColorPickerLoupeInCaptures,
                title: "Show loupe in captures",
                subtitle: "Includes the color picker loupe in screenshots and recordings while it is active."
            )

            SettingsMenuRow(
                title: "Default zoom",
                subtitle: "Sets the starting magnification. Scroll while picking to adjust it.",
                selection: $settings.defaultColorPickerZoom,
                items: ColorPickerZoom.allCases.map { (id: $0, title: $0.displayName) }
            )

            SettingsMenuRow(
                title: "Copy color as",
                subtitle: "Chooses the text format copied after selecting a color.",
                selection: $settings.colorCopyFormat,
                items: ColorCopyFormat.allCases.map { (id: $0, title: $0.displayName) }
            )

            SettingsMenuRow(
                title: "Pill duration",
                subtitle: "Chooses how long the copied color remains visible.",
                selection: $settings.colorPillDuration,
                items: ColorPillDisplayDuration.allCases.map { (id: $0, title: $0.displayName) }
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
