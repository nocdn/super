//
//  CaptureOptions.swift
//  snap
//
//  The options a capture reads as it starts. Normally they're the saved
//  settings; the capture toolbar's right-click sets them for one capture
//  only, never saved.
//

import Foundation

nonisolated struct CaptureOptions: Equatable, Sendable {
    var recordingFormat: RecordingFormat
    var recordingFrameRate: RecordingFrameRate
    var recordingAudioEnabled: Bool
    var recordingAudioSource: RecordingAudioSource
    var recordingScale: RecordingScale
    var pictureIncludesCursor: Bool
    var pictureAutomaticallyCopies: Bool
    var pictureAutomaticallySaves: Bool
    var ocrRecognitionMode: OCRRecognitionMode
    var automaticallyStripOCRLineBreaks: Bool
    var colorCopyFormat: ColorCopyFormat
}

@MainActor
extension AppSettings {
    /// The saved settings, as options.
    var savedCaptureOptions: CaptureOptions {
        CaptureOptions(
            recordingFormat: recordingFormat,
            recordingFrameRate: recordingFrameRate,
            recordingAudioEnabled: recordingAudioEnabled,
            recordingAudioSource: recordingAudioSource,
            recordingScale: recordingScale,
            pictureIncludesCursor: pictureIncludesCursor,
            pictureAutomaticallyCopies: pictureAutomaticallyCopies,
            pictureAutomaticallySaves: pictureAutomaticallySaves,
            ocrRecognitionMode: ocrRecognitionMode,
            automaticallyStripOCRLineBreaks: automaticallyStripOCRLineBreaks,
            colorCopyFormat: colorCopyFormat
        )
    }

    /// Saves `options` as the settings (only what changed, so nothing
    /// else is told).
    func save(_ options: CaptureOptions) {
        if recordingFormat != options.recordingFormat { recordingFormat = options.recordingFormat }
        if recordingFrameRate != options.recordingFrameRate { recordingFrameRate = options.recordingFrameRate }
        if recordingAudioEnabled != options.recordingAudioEnabled { recordingAudioEnabled = options.recordingAudioEnabled }
        if recordingAudioSource != options.recordingAudioSource { recordingAudioSource = options.recordingAudioSource }
        if recordingScale != options.recordingScale { recordingScale = options.recordingScale }
        if pictureIncludesCursor != options.pictureIncludesCursor { pictureIncludesCursor = options.pictureIncludesCursor }
        if pictureAutomaticallyCopies != options.pictureAutomaticallyCopies { pictureAutomaticallyCopies = options.pictureAutomaticallyCopies }
        if pictureAutomaticallySaves != options.pictureAutomaticallySaves { pictureAutomaticallySaves = options.pictureAutomaticallySaves }
        if ocrRecognitionMode != options.ocrRecognitionMode { ocrRecognitionMode = options.ocrRecognitionMode }
        if automaticallyStripOCRLineBreaks != options.automaticallyStripOCRLineBreaks {
            automaticallyStripOCRLineBreaks = options.automaticallyStripOCRLineBreaks
        }
        if colorCopyFormat != options.colorCopyFormat { colorCopyFormat = options.colorCopyFormat }
    }

    /// What the capture starting now uses: one capture's own options while
    /// it starts, otherwise the saved settings.
    var captureOptions: CaptureOptions {
        CaptureOptionsOverride.current ?? savedCaptureOptions
    }

    /// Runs `capture` with `options` in place of the saved settings until
    /// it returns (the capture has started, or finished, or was cancelled).
    func withCaptureOptions(_ options: CaptureOptions, _ capture: () async -> Void) async {
        let token = UUID()
        CaptureOptionsOverride.set(options, token: token)
        await capture()
        CaptureOptionsOverride.clear(token: token)
    }
}

/// One capture's options while it starts. The latest wins; each clears
/// only its own.
@MainActor
private enum CaptureOptionsOverride {
    private static var entry: (options: CaptureOptions, token: UUID)?

    static var current: CaptureOptions? { entry?.options }

    static func set(_ options: CaptureOptions, token: UUID) {
        entry = (options, token)
    }

    static func clear(token: UUID) {
        if entry?.token == token { entry = nil }
    }
}
