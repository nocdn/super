//
//  SystemScreenshotService.swift
//  snap
//
//  Clipboard-only system screenshots via ScreenCaptureKit.
//

import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

@MainActor
enum SystemScreenshotService {
    private static var areaCaptureTask: Task<Void, Never>?
    private static var areaCaptureGeneration = 0

    /// Full display under the mouse (or main display) → clipboard. No UI.
    static func captureScreenToClipboard() async {
        let pickerLease = ColorPickerSession.shared.beginCaptureLease()
        defer { ColorPickerSession.shared.endCaptureLease(pickerLease) }
        let focusRestoration = prepareMeasurementSession()
        defer { focusRestoration?.restore() }
        guard await ensurePermission() else { return }
        let mouse = NSEvent.mouseLocation
        let screen = pickerLease.displayID.flatMap {
            ScreenGeometry.screen(displayID: $0)
        } ?? ScreenGeometry.screen(containing: mouse)
        guard let screen else {
            SnapLog.warning(.capture, "screen capture: no display")
            return
        }
        do {
            let captured = try await captureDisplay(screen, pickerLease: pickerLease)
            let image = HeldMeasurementScreenshotRenderer.compositingPersistentChrome(
                captured,
                captureFrame: screen.frame,
                displayFrame: screen.frame,
                displayID: screen.displayID
            )
            try await ScreenshotDeliveryService.deliver(
                image,
                from: screen.frame,
                on: screen
            )
            SnapLog.info(.capture, "screen capture delivered \(image.width)×\(image.height)")
        } catch {
            SnapLog.error(.capture, "screen capture failed: \(error.localizedDescription)")
        }
    }

    /// Custom direct-manipulation selection → clipboard + preview.
    static func captureSelectionToClipboard() async {
        await startAreaCapture(repeatsLastArea: false)
    }

    /// Fresh pixels from the last area selection → the normal flash and preview.
    static func recaptureLastSelectionToClipboard() async {
        await startAreaCapture(repeatsLastArea: true)
    }

    private static func startAreaCapture(repeatsLastArea: Bool) async {
        if repeatsLastArea,
           (AreaScreenshotController.shared.hasActiveNonScreenshotSelection
                || MeasurementSession.shared.isSelectionRecordingActive
                || FullScreenRecordingService.shared.isActive) {
            NSSound.beep()
            SnapLog.warning(.capture, "repeat area capture ignored during active OCR or recording")
            return
        }
        areaCaptureTask?.cancel()
        AreaScreenshotController.shared.cancelActiveScreenshotSelection()
        areaCaptureGeneration &+= 1
        let generation = areaCaptureGeneration
        let task = Task { @MainActor in
            if repeatsLastArea {
                await performLastAreaRecapture()
            } else {
                await performSelectionCapture()
            }
        }
        areaCaptureTask = task
        await task.value
        if areaCaptureGeneration == generation {
            areaCaptureTask = nil
        }
    }

    private static func performSelectionCapture() async {
        let focusRestoration = prepareMeasurementSession()
        defer { focusRestoration?.restore() }
        guard await ensurePermission() else { return }
        guard !Task.isCancelled else { return }
        let frozenDisplays: [AreaScreenshotController.FrozenDisplay]
        if AppSettings.shared.freezeScreenWhileSelectingArea {
            // Capture the desktop in the same inactive-app state shown during
            // selection, rather than visually replaying the prior focus state.
            SnapApplicationActivation.activateForTransientUI()
            frozenDisplays = await captureFrozenDisplays()
        } else {
            frozenDisplays = []
        }
        guard !Task.isCancelled else { return }
        guard let selection = await AreaScreenshotController.shared.selectRegion(
            frozenDisplays: frozenDisplays
        ) else {
            SnapLog.info(.capture, "selection capture cancelled")
            return
        }
        defer {
            AreaScreenshotController.shared.finishCapture(selection)
            selection.restoreApplicationFocus()
        }

        do {
            try Task.checkCancellation()
            let image: CGImage
            if let frozenImage = selection.frozenImage {
                image = frozenImage
            } else {
                let captured = try await captureGlobalRect(
                    selection.rect,
                    displayID: selection.displayID,
                    showsCursor: showsSystemCursor
                )
                let displayFrame = ScreenGeometry.screen(
                    displayID: selection.displayID,
                    intersecting: selection.rect
                )?.frame ?? selection.rect
                image = HeldMeasurementScreenshotRenderer.compositingPersistentChrome(
                    captured,
                    captureFrame: selection.rect,
                    displayFrame: displayFrame,
                    displayID: selection.displayID
                )
            }
            try Task.checkCancellation()
            try await ScreenshotDeliveryService.deliver(
                image,
                from: selection.rect,
                feedbackTrace: selection.feedbackTrace
            )
            SnapLog.info(
                .capture,
                "selection capture delivered \(image.width)×\(image.height) \(SnapLog.r(selection.rect))"
            )
        } catch is CancellationError {
            SnapLog.info(.capture, "selection capture superseded")
        } catch {
            SnapLog.error(.capture, "selection capture failed: \(error.localizedDescription)")
        }
    }

    private static func performLastAreaRecapture() async {
        guard !ColorSamplerService.shared.isActive else {
            NSSound.beep()
            return
        }
        guard let lastArea = AppState.shared.lastAreaCapture else {
            NSSound.beep()
            SnapLog.warning(.capture, "repeat area capture: no previous selection")
            return
        }
        let focusRestoration = prepareMeasurementSession()
        defer { focusRestoration?.restore() }
        guard await ensurePermission(), !Task.isCancelled else { return }

        do {
            let target = try await captureLastArea(
                lastArea,
                showsCursor: showsSystemCursor
            )
            try Task.checkCancellation()
            let image = HeldMeasurementScreenshotRenderer.compositingPersistentChrome(
                target.image,
                captureFrame: target.rect,
                displayFrame: target.screen.frame,
                displayID: lastArea.displayID
            )
            try Task.checkCancellation()
            // ScreenshotPreviewController supplies the same white source flash
            // and corner transition used after a manual area selection.
            try await ScreenshotDeliveryService.deliver(
                image,
                from: target.rect,
                on: target.screen
            )
            SnapLog.info(
                .capture,
                "repeat area capture delivered \(image.width)×\(image.height) "
                    + SnapLog.r(target.rect)
            )
        } catch is CancellationError {
            SnapLog.info(.capture, "repeat area capture superseded")
        } catch let error as ScreenshotError {
            if case .noDisplay = error {
                AppState.shared.clearLastAreaCapture()
            } else if case .invalidRegion = error {
                AppState.shared.clearLastAreaCapture()
            }
            SnapLog.error(.capture, "repeat area capture failed: \(error.localizedDescription)")
        } catch {
            SnapLog.error(.capture, "repeat area capture failed: \(error.localizedDescription)")
        }
    }

    /// Single-flight handle so a newer OCR hotkey cancels prior recognition
    /// work and cannot silently overwrite the clipboard later.
    private static var textRecognitionTask: Task<Void, Never>?

    /// Exact, unsnapped blue selection → Vision QR (preferred) or OCR → clipboard.
    /// The saved line-break behavior is inverted while Option is held at mouse-up.
    /// Holding Control (when enabled in Settings) sums real numbers in OCR text.
    ///
    /// Local OCR shows optimistic feedback, or "Preparing OCR model" if a model
    /// isn't ready; LLM OCR waits for the network result before expanding
    /// the loading spinner into "Copied".
    /// `togglesLineBreaks`: the shortcut pressed with Option, for the
    /// other line-break setting.
    static func recognizeSelectionToClipboard(togglesLineBreaks: Bool = false) async {
        textRecognitionTask?.cancel()
        let task = Task { @MainActor in
            await performRecognizeSelectionToClipboard(togglesLineBreaks: togglesLineBreaks)
        }
        textRecognitionTask = task
        await task.value
    }

    /// The text in `rect` (an area already chosen, such as a measure-mode
    /// selection) onto the clipboard, with the "Copied" pill. Whether it
    /// copied anything.
    static func recognizeTextToClipboard(in rect: CGRect) async -> Bool {
        guard await ensurePermission(),
              let screen = ScreenGeometry.screen(for: rect) else { return false }
        do {
            // Pixels for reading, so the cursor stays out.
            let image = try await captureGlobalRect(rect, displayID: screen.displayID, showsCursor: false)
            let options = AppSettings.shared.captureOptions
            let text = try await TextRecognitionService.recognizeText(
                in: image,
                pixelsPerPoint: screen.backingScaleFactor,
                preservesLineBreaks: options.ocrRecognitionMode == .llm || !options.automaticallyStripOCRLineBreaks,
                recognitionMode: options.ocrRecognitionMode,
                onPreparingModel: { StatusPillPresenter.shared.showPreparingOCRModel() }
            )
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                StatusPillPresenter.shared.show(text: "No text found")
                return false
            }
            guard ClipboardService.copy(text) else { return false }
            StatusPillPresenter.shared.show(text: "Copied")
            SnapLog.info(.capture, "selection text copied (\(text.count) characters)")
            return true
        } catch {
            SnapLog.error(.capture, "selection text failed: \(error.localizedDescription)")
            StatusPillPresenter.shared.show(text: "Couldn't read text")
            return false
        }
    }

    private static func performRecognizeSelectionToClipboard(togglesLineBreaks: Bool) async {
        let focusRestoration = prepareMeasurementSession()
        defer { focusRestoration?.restore() }
        guard await ensurePermission() else { return }
        TextRecognitionService.prepare(for: AppSettings.shared.captureOptions.ocrRecognitionMode)
        guard let selection = await AreaScreenshotController.shared.selectTextRegion(
            togglesLineBreaks: togglesLineBreaks
        ) else {
            SnapLog.info(.capture, "OCR selection cancelled")
            return
        }
        defer { selection.restoreApplicationFocus() }
        let selectionID = selection.id

        // Marquee is already ordered out on mouse-up; reassert and yield one
        // frame so the compositor is not still sampling Snap chrome.
        AreaScreenshotController.shared.prepareForOCRCapture()
        try? await Task.sleep(nanoseconds: 20_000_000)
        guard !Task.isCancelled,
              AreaScreenshotController.shared.isActiveOCRSelection(selectionID) else {
            SnapLog.info(.capture, "OCR aborted after selection — superseded or cancelled")
            return
        }

        do {
            let image = try await captureGlobalRect(
                selection.rect,
                displayID: selection.displayID,
                // OCR consumes pixels, not a picture; the cursor can only
                // degrade recognition, so it stays out regardless of Settings.
                showsCursor: false
            )
            selection.restoreApplicationFocus()
            guard !Task.isCancelled,
                  AreaScreenshotController.shared.isActiveOCRSelection(selectionID) else {
                SnapLog.info(.capture, "OCR capture discarded — superseded")
                return
            }
            SnapLog.info(
                .capture,
                "OCR capture \(image.width)×\(image.height) from \(SnapLog.r(selection.rect))"
            )

            // Skip QR when Control-sum is held so the user’s sum intent wins.
            let recognizeQRCodes = AppSettings.shared.ocrRecognizeQRCodes
                && !selection.sumsRecognizedNumbers
            let recognitionMode = AppSettings.shared.captureOptions.ocrRecognitionMode
            let pixelsPerPoint = ScreenGeometry.screen(
                displayID: selection.displayID,
                intersecting: selection.rect
            )?.backingScaleFactor ?? 2
            let showPreparingModel: @MainActor () -> Void = {
                AreaScreenshotController.shared.showOCRPreparingModel(for: selectionID)
            }
            var qrResult: QRCodeRecognitionService.DecodeResult?
            let text: String

            if recognizeQRCodes {
                async let qrTask = QRCodeRecognitionService.recognize(in: image)
                // A locally decoded QR can avoid both an upload and an LLM wait.
                if recognitionMode == .llm {
                    qrResult = try? await qrTask
                    if let qrResult, qrResult.prefersOverOCR {
                        deliverQR(
                            qrResult,
                            selectionID: selectionID,
                            rect: selection.rect,
                            note: "Decoded locally without LLM OCR"
                        )
                        return
                    }
                    try Task.checkCancellation()
                }
                async let ocrTask = TextRecognitionService.recognizeText(
                    in: image,
                    pixelsPerPoint: pixelsPerPoint,
                    preservesLineBreaks: selection.preservesLineBreaks,
                    recognitionMode: recognitionMode,
                    onPreparingModel: showPreparingModel
                )
                do {
                    qrResult = try await qrTask
                } catch {
                    SnapLog.warning(
                        .capture,
                        "QR detect error (falling back to OCR): \(error.localizedDescription)"
                    )
                    qrResult = nil
                }
                // It wins whatever the text says, so it needn't wait for an
                // OCR model that may take half a minute to prepare.
                if let qrResult, qrResult.prefersOverOCR {
                    deliverQR(qrResult, selectionID: selectionID, rect: selection.rect, note: nil)
                    return
                }
                do {
                    text = try await ocrTask
                } catch {
                    if let qrResult,
                       shouldDeliverQR(qrResult, ocrText: ""),
                       deliverQR(
                           qrResult,
                           selectionID: selectionID,
                           rect: selection.rect,
                           note: "OCR errored: \(error.localizedDescription)"
                       ) {
                        return
                    }
                    throw error
                }
            } else {
                qrResult = nil
                text = try await TextRecognitionService.recognizeText(
                    in: image,
                    pixelsPerPoint: pixelsPerPoint,
                    preservesLineBreaks: selection.preservesLineBreaks,
                    recognitionMode: recognitionMode,
                    onPreparingModel: showPreparingModel
                )
            }

            guard !Task.isCancelled,
                  AreaScreenshotController.shared.isActiveOCRSelection(selectionID) else {
                SnapLog.info(.capture, "OCR result discarded — superseded")
                return
            }

            if let qrResult, shouldDeliverQR(qrResult, ocrText: text) {
                if deliverQR(
                    qrResult,
                    selectionID: selectionID,
                    rect: selection.rect,
                    note: text.isEmpty ? nil : "OCR also found \(text.count) characters"
                ) {
                    return
                }
                // deliverQR already showed failure if clipboard write failed.
                if !AreaScreenshotController.shared.isActiveOCRSelection(selectionID) {
                    return
                }
            }

            guard !text.isEmpty else {
                let detail = recognizeQRCodes ? "no QR or text" : "no text"
                SnapLog.error(
                    .capture,
                    "OCR recognition failed: \(detail) in \(SnapLog.r(selection.rect)) "
                        + "(\(image.width)×\(image.height))"
                )
                AreaScreenshotController.shared.showOCRRecognitionFailed()
                return
            }

            let clipboardText: String
            let logDetail: String
            if selection.sumsRecognizedNumbers {
                let usesCommaDecimalSeparator = AppSettings.shared
                    .ocrUsesCommaDecimalSeparator
                let numbers = TextRecognitionService.realNumbers(
                    in: text,
                    usesCommaDecimalSeparator: usesCommaDecimalSeparator
                )
                if numbers.isEmpty {
                    AreaScreenshotController.shared.updateOCRSumOutcome(foundNumbers: false)
                    clipboardText = text
                    logDetail = "\(text.count) characters "
                        + "(sum requested, no numbers; line breaks "
                        + "\(selection.preservesLineBreaks ? "preserved" : "removed"))"
                } else {
                    AreaScreenshotController.shared.updateOCRSumOutcome(foundNumbers: true)
                    let sum = numbers.reduce(0, +)
                    clipboardText = TextRecognitionService.formattedSum(
                        sum,
                        usesCommaDecimalSeparator: usesCommaDecimalSeparator
                    )
                    logDetail = "sum \(clipboardText) from \(numbers.count) number(s)"
                }
            } else {
                clipboardText = text
                logDetail = "\(text.count) characters "
                    + "(line breaks \(selection.preservesLineBreaks ? "preserved" : "removed"))"
            }

            guard deliverClipboard(
                clipboardText,
                selectionID: selectionID,
                success: { AreaScreenshotController.shared.confirmOCRSuccess() },
                failureLog: "OCR recognition failed: clipboard write failed "
                    + "(\(clipboardText.count) characters) from \(SnapLog.r(selection.rect))"
            ) else { return }
            SnapLog.info(
                .capture,
                "OCR → clipboard \(logDetail) from \(SnapLog.r(selection.rect))"
            )
        } catch {
            guard !Task.isCancelled,
                  AreaScreenshotController.shared.isActiveOCRSelection(selectionID) else {
                return
            }
            SnapLog.error(
                .capture,
                "OCR recognition failed: \(error.localizedDescription) "
                    + "from \(SnapLog.r(selection.rect))"
            )
            AreaScreenshotController.shared.showOCRRecognitionFailed()
        }
    }

    /// High-confidence decoded QR wins over OCR; binary/base64 only if OCR empty.
    private static func shouldDeliverQR(
        _ result: QRCodeRecognitionService.DecodeResult,
        ocrText: String
    ) -> Bool {
        if result.prefersOverOCR { return true }
        return ocrText.isEmpty && !result.clipboardText.isEmpty
    }

    @discardableResult
    private static func deliverQR(
        _ result: QRCodeRecognitionService.DecodeResult,
        selectionID: Int,
        rect: CGRect,
        note: String?
    ) -> Bool {
        let ok = deliverClipboard(
            result.clipboardText,
            selectionID: selectionID,
            success: { AreaScreenshotController.shared.confirmOCRSuccess() },
            failureLog: "OCR recognition failed: QR clipboard write failed "
                + "(\(result.clipboardText.count) characters) from \(SnapLog.r(rect))"
        )
        if ok {
            var message = "QR → clipboard \(result.clipboardText.count) characters "
                + "(\(result.payloadCount) payload(s)) from \(SnapLog.r(rect))"
            if let note { message += " (\(note))" }
            SnapLog.info(.capture, message)
        }
        return ok
    }

    /// Writes the clipboard only while this selection is still the active OCR turn.
    @discardableResult
    private static func deliverClipboard(
        _ text: String,
        selectionID: Int,
        success: () -> Void,
        failureLog: String
    ) -> Bool {
        guard !Task.isCancelled,
              AreaScreenshotController.shared.isActiveOCRSelection(selectionID) else {
            SnapLog.info(.capture, "OCR clipboard write skipped — superseded")
            return false
        }
        guard ClipboardService.copy(text) else {
            SnapLog.error(.capture, failureLog)
            if AreaScreenshotController.shared.isActiveOCRSelection(selectionID) {
                AreaScreenshotController.shared.showOCRRecognitionFailed()
            }
            return false
        }
        guard AreaScreenshotController.shared.isActiveOCRSelection(selectionID) else {
            SnapLog.info(.capture, "OCR clipboard write completed but UI superseded")
            return false
        }
        success()
        return true
    }

    /// Frontmost window, entire frame → clipboard + preview: Snap's editor
    /// when it's what's in front, otherwise the frontmost other app's.
    static func captureActiveWindowToClipboard() async {
        let pickerLease = ColorPickerSession.shared.beginCaptureLease()
        defer { ColorPickerSession.shared.endCaptureLease(pickerLease) }
        let focusRestoration = prepareMeasurementSession()
        defer { focusRestoration?.restore() }
        guard await ensurePermission() else { return }
        do {
            var target = try await frontmostEditorWindow()
            if target == nil {
                target = try await frontmostCapturableWindow()
            }
            guard let target else {
                SnapLog.warning(.capture, "window capture: no target window")
                return
            }
            let captured = try await captureWindow(
                target.window,
                appKitFrame: target.appKitFrame,
                showsCursor: showsSystemCursor,
                pickerLease: pickerLease
            )
            let screen = ScreenGeometry.screen(for: target.appKitFrame)
            let displayFrame = screen?.frame ?? target.appKitFrame
            let image = HeldMeasurementScreenshotRenderer.compositingPersistentChrome(
                captured,
                captureFrame: target.appKitFrame,
                displayFrame: displayFrame,
                displayID: screen?.displayID ?? CGMainDisplayID()
            )
            try await ScreenshotDeliveryService.deliver(
                image,
                from: target.appKitFrame,
                capturedContent: CapturedContentInfo(
                    appName: target.window.owningApplication?.applicationName,
                    windowTitle: target.window.title
                )
            )
            let title = target.window.title ?? "?"
            SnapLog.info(.capture, "window capture delivered \(image.width)×\(image.height) “\(title)”")
        } catch {
            SnapLog.error(.capture, "window capture failed: \(error.localizedDescription)")
        }
    }

    /// Webpage content of the frontmost browser window (no tab/toolbar chrome).
    /// Uses Accessibility to find `AXWebArea`, then ScreenCaptureKit to crop.
    /// Falls back to a full window capture when content bounds are unavailable.
    static func captureBrowserPageToClipboard() async {
        let pickerLease = ColorPickerSession.shared.beginCaptureLease()
        defer { ColorPickerSession.shared.endCaptureLease(pickerLease) }
        let focusRestoration = prepareMeasurementSession()
        defer { focusRestoration?.restore() }
        guard await ensurePermission() else { return }
        do {
            guard let target = try await frontmostCapturableWindow() else {
                SnapLog.warning(.capture, "page capture: no target window")
                return
            }

            let pid = target.window.owningApplication?.processID
                ?? FrontmostAppTracker.shared.targetPID(
                    excluding: ProcessInfo.processInfo.processIdentifier
                )
            let bundleID = target.window.owningApplication?.bundleIdentifier
            let appName = target.window.owningApplication?.applicationName
            let windowTitle = target.window.title

            var deliveryFrame = target.appKitFrame
            var usedPageContent = false
            var pageContentFrame: CGRect?

            if let pid {
                let content = BrowserContentLocator.contentBounds(
                    pid: pid,
                    windowAppKitFrame: target.appKitFrame,
                    windowTitle: windowTitle,
                    bundleID: bundleID,
                    promptIfNeeded: true
                )
                if let content {
                    pageContentFrame = content.appKitFrame
                    deliveryFrame = content.appKitFrame
                    usedPageContent = true
                } else if !PermissionService.isAccessibilityTrusted {
                    SnapLog.warning(
                        .capture,
                        "page capture: Accessibility denied — capturing full window; "
                            + "enable Snap Snap in System Settings → Privacy & Security → Accessibility"
                    )
                }
            }

            // Capture the window (not the display) so floating UI from other apps
            // is not composited into the page shot; then crop to AXWebArea.
            let windowImage = try await captureWindow(
                target.window,
                appKitFrame: target.appKitFrame,
                showsCursor: showsSystemCursor,
                pickerLease: pickerLease
            )
            let pageImage: CGImage
            if usedPageContent, let pageContentFrame,
               let cropped = cropWindowImage(
                   windowImage,
                   windowAppKitFrame: target.appKitFrame,
                   contentAppKitFrame: pageContentFrame
               ) {
                pageImage = cropped
            } else {
                if usedPageContent {
                    // Crop failed (coordinate mismatch / off-screen edge) — fall back.
                    SnapLog.warning(
                        .capture,
                        "page capture: window crop failed, delivering full window"
                    )
                    usedPageContent = false
                    deliveryFrame = target.appKitFrame
                }
                pageImage = windowImage
            }

            let screen = ScreenGeometry.screen(for: deliveryFrame)
            let image = HeldMeasurementScreenshotRenderer.compositingPersistentChrome(
                pageImage,
                captureFrame: deliveryFrame,
                displayFrame: screen?.frame ?? deliveryFrame,
                displayID: screen?.displayID ?? CGMainDisplayID()
            )

            try await ScreenshotDeliveryService.deliver(
                image,
                from: deliveryFrame,
                capturedContent: CapturedContentInfo(
                    appName: appName,
                    windowTitle: windowTitle
                )
            )
            let title = windowTitle ?? "?"
            let mode = usedPageContent ? "page content" : "window fallback"
            SnapLog.info(
                .capture,
                "page capture (\(mode)) delivered \(image.width)×\(image.height) “\(title)”"
            )
        } catch {
            SnapLog.error(.capture, "page capture failed: \(error.localizedDescription)")
        }
    }

    /// Full scrolling webpage (Option A scroll + stitch). Requires Accessibility
    /// and an `AXWebArea`. Delivers one tall image via the normal screenshot path.
    static func captureBrowserFullPageToClipboard() async {
        let focusRestoration = prepareMeasurementSession()
        defer { focusRestoration?.restore() }
        guard await ensurePermission() else { return }
        do {
            let result = try await ScrollingPageCaptureService.capture()
            try await ScreenshotDeliveryService.deliver(
                result.image,
                from: result.contentAppKitFrame,
                capturedContent: CapturedContentInfo(
                    appName: result.appName,
                    windowTitle: result.windowTitle
                )
            )
            let title = result.windowTitle ?? "?"
            SnapLog.info(
                .capture,
                "full page capture delivered \(result.image.width)×\(result.image.height) "
                    + "from \(result.frameCount) frames “\(title)”"
            )
        } catch {
            SnapLog.error(.capture, "full page capture failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Shared helpers (page + full-page)

    struct WindowCaptureTarget {
        let window: SCWindow
        let appKitFrame: CGRect
    }

    /// Frontmost capturable window (same rules as Screenshot Window).
    static func resolveFrontmostWindow() async throws -> WindowCaptureTarget? {
        try await frontmostCapturableWindow()
    }

    /// Re-find a window by CGWindowID after scrolling (fresh SCShareableContent).
    static func window(
        id windowID: CGWindowID,
        preferredPID: pid_t?
    ) async throws -> WindowCaptureTarget? {
        for attempt in 0..<3 {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: true
                )
                if let match = content.windows.first(where: {
                    $0.windowID == windowID && $0.isOnScreen
                }),
                preferredPID.map({ match.owningApplication?.processID == $0 }) ?? true {
                    let frame = ScreenGeometry.appKitRect(fromQuartz: match.frame)
                    return WindowCaptureTarget(window: match, appKitFrame: frame)
                }
            } catch {
                if error is CancellationError || attempt == 2 { throw error }
            }

            if attempt < 2 {
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        return nil
    }

    /// Window capture cropped to webpage content bounds (AppKit points).
    static func capturePageContentStrip(
        window: SCWindow,
        windowAppKitFrame: CGRect,
        contentAppKitFrame: CGRect,
        showsCursor: Bool
    ) async throws -> CGImage? {
        let windowImage = try await captureWindow(
            window,
            appKitFrame: windowAppKitFrame,
            showsCursor: showsCursor
        )
        return cropWindowImage(
            windowImage,
            windowAppKitFrame: windowAppKitFrame,
            contentAppKitFrame: contentAppKitFrame
        )
    }

    // MARK: - Capture primitives

    /// Screenshot shortcuts are also a one-way exit from the live measuring
    /// state. This is intentionally idempotent so a later capture cannot clear
    /// measurements that an earlier shortcut already left on screen.
    private static func prepareMeasurementSession() -> ApplicationFocusRestoration? {
        // The picker already owns focus and prepared measurement chrome before
        // it appeared. A nested capture must not supersede that lease or tear
        // down an active selection recording underneath the picker.
        guard !ColorSamplerService.shared.isActive else { return nil }
        let focusRestoration = ApplicationFocusRestoration.capture()
        MeasurementSession.shared.prepareForSystemCapture()
        return focusRestoration
    }

    private static func ensurePermission() async -> Bool {
        let ok = await PermissionService.requestScreenRecordingOnLaunch()
        if !ok {
            SnapLog.warning(.capture, "screenshot blocked — no Screen Recording permission")
        }
        return ok
    }

    private static func captureDisplay(
        _ screen: NSScreen,
        pickerLease: ColorPickerCaptureLease
    ) async throws -> CGImage {
        let content = try await shareableContent(
            requiringWindowNumber: pickerLease.window?.windowNumber
        )
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID })
                ?? content.displays.first else {
            throw ScreenshotError.noDisplay
        }

        let exclude = windowsToExclude(from: content)
        let filter = SCContentFilter(display: display, excludingWindows: exclude)
        let scale = screen.backingScaleFactor
        let config = makeStreamConfiguration(
            width: Int((screen.frame.width * scale).rounded()),
            height: Int((screen.frame.height * scale).rounded()),
            showsCursor: AppSettings.shared.captureOptions.pictureIncludesCursor && pickerLease.showsSystemCursor
        )
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    private static func captureFrozenDisplays() async -> [AreaScreenshotController.FrozenDisplay] {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            let excludedWindows = windowsToExclude(from: content)
            var frozenDisplays: [AreaScreenshotController.FrozenDisplay] = []

            for screen in NSScreen.screens {
                guard let display = content.displays.first(where: {
                    $0.displayID == screen.displayID
                }) else {
                    SnapLog.warning(
                        .capture,
                        "freeze frame: no display for id=\(screen.displayID)"
                    )
                    continue
                }

                do {
                    let filter = SCContentFilter(
                        display: display,
                        excludingWindows: excludedWindows
                    )
                    let scale = screen.backingScaleFactor
                    let config = makeStreamConfiguration(
                        width: Int((screen.frame.width * scale).rounded()),
                        height: Int((screen.frame.height * scale).rounded()),
                        // The pointer is composited at mouse-up so the frozen
                        // desktop never contains a stale cursor ghost.
                        showsCursor: false
                    )
                    let captured = try await SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: config
                    )
                    let image = HeldMeasurementScreenshotRenderer.compositingPersistentChrome(
                        captured,
                        captureFrame: screen.frame,
                        displayFrame: screen.frame,
                        displayID: screen.displayID
                    )
                    frozenDisplays.append(
                        AreaScreenshotController.FrozenDisplay(
                            displayID: screen.displayID,
                            frame: screen.frame,
                            image: image
                        )
                    )
                } catch {
                    SnapLog.warning(
                        .capture,
                        "freeze frame failed display=\(screen.displayID): \(error.localizedDescription)"
                    )
                }
            }

            SnapLog.info(
                .capture,
                "freeze frame ready for \(frozenDisplays.count)/\(NSScreen.screens.count) displays"
            )
            return frozenDisplays
        } catch {
            SnapLog.warning(
                .capture,
                "freeze frame unavailable: \(error.localizedDescription)"
            )
            return []
        }
    }

    /// Captures a selection expressed in AppKit-global points. The selector
    /// constrains the region to one display so ScreenCaptureKit can sample the
    /// underlying pixels while excluding Snap's translucent selection windows.
    private static func captureGlobalRect(
        _ rect: CGRect,
        displayID: CGDirectDisplayID,
        showsCursor: Bool
    ) async throws -> CGImage {
        guard let screen = ScreenGeometry.screen(displayID: displayID, intersecting: rect) else {
            throw ScreenshotError.noDisplay
        }

        let normalized = rect.standardized.intersection(screen.frame).integral
        guard !normalized.isNull,
              normalized.width >= 1,
              normalized.height >= 1 else {
            throw ScreenshotError.invalidRegion
        }

        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID })
                ?? content.displays.first else {
            throw ScreenshotError.noDisplay
        }

        let filter = SCContentFilter(
            display: display,
            excludingWindows: windowsToExclude(from: content)
        )
        let sourceRect = ScreenGeometry.quartzSourceRect(for: normalized, on: screen)
        let scale = screen.backingScaleFactor
        let config = makeStreamConfiguration(
            width: max(1, Int((sourceRect.width * scale).rounded())),
            height: max(1, Int((sourceRect.height * scale).rounded())),
            showsCursor: showsCursor
        )
        config.sourceRect = sourceRect
        return try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
    }

    private static func captureLastArea(
        _ area: LastAreaCapture,
        showsCursor: Bool
    ) async throws -> (image: CGImage, rect: CGRect, screen: NSScreen) {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        guard let screen = NSScreen.screens.first(where: {
            $0.displayID == area.displayID
        }), let rect = area.globalRect(on: screen.frame) else {
            throw ScreenshotError.invalidRegion
        }
        guard let display = content.displays.first(where: {
            $0.displayID == area.displayID
        }) else {
            throw ScreenshotError.noDisplay
        }

        let filter = SCContentFilter(
            display: display,
            excludingWindows: windowsToExclude(from: content)
        )
        let sourceRect = ScreenGeometry.quartzSourceRect(for: rect, on: screen)
        let scale = screen.backingScaleFactor
        let config = makeStreamConfiguration(
            width: max(1, Int((sourceRect.width * scale).rounded())),
            height: max(1, Int((sourceRect.height * scale).rounded())),
            showsCursor: showsCursor
        )
        config.sourceRect = sourceRect
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        guard let currentScreen = NSScreen.screens.first(where: {
            $0.displayID == area.displayID
        }), currentScreen.frame == screen.frame,
              currentScreen.backingScaleFactor == scale,
              area.globalRect(on: currentScreen.frame) == rect else {
            throw ScreenshotError.invalidRegion
        }
        return (image, rect, currentScreen)
    }

    private static func captureWindow(
        _ window: SCWindow,
        appKitFrame: CGRect,
        showsCursor: Bool,
        pickerLease: ColorPickerCaptureLease? = nil
    ) async throws -> CGImage {
        // A picker lease may suppress the pointer, but must never re-enable it
        // when the screenshot request excludes it.
        let effectiveShowsCursor = showsCursor && (pickerLease?.showsSystemCursor ?? true)
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let screen = ScreenGeometry.screen(for: appKitFrame)
        let filterScale = max(1, CGFloat(filter.pointPixelScale))
        let scale = WindowCaptureGeometry.outputScale(
            displayScale: screen?.backingScaleFactor,
            filterScale: filterScale
        )
        let width = max(1, Int((CGFloat(window.frame.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(window.frame.height) * scale).rounded()))
        let needsScaleCorrection = abs(scale - filterScale) > 0.01
        let captured: CGImage

        // macOS 26+: dedicated screenshot config can strip shadow + framing padding.
        // With mismatched display/window scales, use the stream configuration's
        // explicit scaling instead: a correctly sized canvas alone does not
        // guarantee the window fills it in the dedicated screenshot API.
        if #available(macOS 26.0, *), !needsScaleCorrection {
            let config = SCScreenshotConfiguration()
            config.width = width
            config.height = height
            config.showsCursor = effectiveShowsCursor
            config.ignoreShadows = true
            config.ignoreClipping = true
            // Hidden Chromium child surfaces can expand an exact-window capture
            // into a mostly empty, desktop-wide canvas.
            config.includeChildWindows = false
            let output = try await SCScreenshotManager.captureScreenshot(
                contentFilter: filter,
                configuration: config
            )
            if let image = output.sdrImage {
                if WindowCaptureGeometry.hasExpectedImageSize(
                    actualWidth: image.width,
                    actualHeight: image.height,
                    expectedWidth: width,
                    expectedHeight: height
                ) {
                    captured = image
                } else {
                    SnapLog.warning(
                        .capture,
                        "window capture size mismatch expected=\(width)×\(height) "
                            + "actual=\(image.width)×\(image.height); falling back"
                    )
                    captured = try await captureWindowWithStreamConfiguration(
                        filter: filter,
                        width: width,
                        height: height,
                        showsCursor: effectiveShowsCursor
                    )
                }
            } else {
                SnapLog.debug(
                    .capture,
                    "SCScreenshotConfiguration returned no SDR image; falling back"
                )
                captured = try await captureWindowWithStreamConfiguration(
                    filter: filter,
                    width: width,
                    height: height,
                    showsCursor: effectiveShowsCursor
                )
            }
        } else {
            if needsScaleCorrection {
                SnapLog.notice(
                    .capture,
                    "window capture correcting scale window=\(window.windowID) "
                        + "display=\(screen?.displayID ?? 0) filterScale=\(filterScale) "
                        + "displayScale=\(scale) output=\(width)×\(height)"
                )
            }
            captured = try await captureWindowWithStreamConfiguration(
                filter: filter,
                width: width,
                height: height,
                showsCursor: effectiveShowsCursor
            )
        }

        guard WindowCaptureGeometry.hasExpectedImageSize(
            actualWidth: captured.width,
            actualHeight: captured.height,
            expectedWidth: width,
            expectedHeight: height
        ) else {
            SnapLog.warning(
                .capture,
                "window capture rejected size expected=\(width)×\(height) "
                    + "actual=\(captured.width)×\(captured.height)"
            )
            throw ScreenshotError.invalidWindowCaptureDimensions
        }

        let patches = try await colorPickerPatches(
            over: window,
            appKitFrame: appKitFrame,
            pickerWindow: pickerLease?.window
        )
        guard !patches.isEmpty else { return captured }
        guard let composited = compositeWindowPatches(
            patches,
            over: captured,
            windowFrame: appKitFrame
        ) else {
            throw ScreenshotError.imageCompositingFailed
        }
        return composited
    }

    private static func captureWindowWithStreamConfiguration(
        filter: SCContentFilter,
        width: Int,
        height: Int,
        showsCursor: Bool
    ) async throws -> CGImage {
        let config = makeStreamConfiguration(
            width: width,
            height: height,
            showsCursor: showsCursor
        )
        // Independent window capture must fill the requested pixel dimensions,
        // even when its source surface and the display report different scales.
        config.scalesToFit = true
        config.preservesAspectRatio = true
        // Window bounds only — no drop shadow / framing padding around the window.
        if #available(macOS 14.0, *) {
            config.ignoreShadowsSingleWindow = true
            config.capturesShadowsOnly = false
            // Keep off-screen parts of the window rather than expanding/clipping oddly.
            config.ignoreGlobalClipSingleWindow = true
        }
        if #available(macOS 14.2, *) {
            config.includeChildWindows = false
        }
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    private struct ColorPickerWindowPatch {
        let image: CGImage
        let appKitFrame: CGRect
    }

    /// A desktop-independent window filter cannot include Snap's separate loupe
    /// window. Capture only the overlap through each relevant display, then lay
    /// those compositor-rendered pixels back over the complete window image.
    private static func colorPickerPatches(
        over window: SCWindow,
        appKitFrame: CGRect,
        pickerWindow: ColorPickerCaptureWindow?
    ) async throws -> [ColorPickerWindowPatch] {
        guard let pickerWindow,
              pickerWindow.isIncludedInCaptures,
              let pickerWindowID = CGWindowID(exactly: pickerWindow.windowNumber) else {
            return []
        }

        for attempt in 0..<3 {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: false
                )
                guard let currentTarget = content.windows.first(where: {
                    $0.windowID == window.windowID
                }),
                let currentPicker = content.windows.first(where: {
                    $0.windowID == pickerWindowID
                }) else {
                    if attempt < 2 {
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                    continue
                }

                let overlap = pickerWindow.frame.intersection(appKitFrame)
                guard !overlap.isNull,
                      overlap.width >= 1,
                      overlap.height >= 1 else { return [] }

                var patches: [ColorPickerWindowPatch] = []
                for screen in NSScreen.screens where screen.frame.intersects(overlap) {
                    guard let display = content.displays.first(where: {
                        $0.displayID == screen.displayID
                    }) else { continue }
                    let patchFrame = overlap.intersection(screen.frame).integral
                    guard !patchFrame.isNull,
                          patchFrame.width >= 1,
                          patchFrame.height >= 1 else { continue }

                    let filter = SCContentFilter(
                        display: display,
                        including: [currentTarget, currentPicker]
                    )
                    let sourceRect = ScreenGeometry.quartzSourceRect(
                        for: patchFrame,
                        on: screen
                    )
                    let scale = max(1, CGFloat(filter.pointPixelScale))
                    let config = makeStreamConfiguration(
                        width: max(1, Int((sourceRect.width * scale).rounded())),
                        height: max(1, Int((sourceRect.height * scale).rounded())),
                        showsCursor: false
                    )
                    config.sourceRect = sourceRect
                    if #available(macOS 14.2, *) {
                        config.includeChildWindows = true
                    }
                    let image = try await SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: config
                    )
                    patches.append(
                        ColorPickerWindowPatch(image: image, appKitFrame: patchFrame)
                    )
                }
                guard !patches.isEmpty else { throw ScreenshotError.noDisplay }
                return patches
            } catch {
                if attempt < 2 {
                    try? await Task.sleep(for: .milliseconds(16))
                    continue
                }
                SnapLog.warning(
                    .capture,
                    "loupe patch capture failed: \(error.localizedDescription)"
                )
                throw error
            }
        }

        SnapLog.warning(.capture, "loupe window was not shareable in time for window capture")
        throw ScreenshotError.loupeUnavailable
    }

    private static func shareableContent(
        requiringWindowNumber windowNumber: Int?
    ) async throws -> SCShareableContent {
        let requiredWindowID = windowNumber.flatMap(CGWindowID.init(exactly:))
        for attempt in 0..<3 {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            if requiredWindowID == nil
                || content.windows.contains(where: { $0.windowID == requiredWindowID }) {
                return content
            }
            if attempt < 2 {
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        throw ScreenshotError.loupeUnavailable
    }

    private static func compositeWindowPatches(
        _ patches: [ColorPickerWindowPatch],
        over image: CGImage,
        windowFrame: CGRect
    ) -> CGImage? {
        guard windowFrame.width > 0,
              windowFrame.height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: image.width,
                  height: image.height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        context.scaleBy(
            x: CGFloat(image.width) / windowFrame.width,
            y: CGFloat(image.height) / windowFrame.height
        )
        let graphicsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        defer { NSGraphicsContext.restoreGraphicsState() }

        NSImage(cgImage: image, size: windowFrame.size).draw(
            in: CGRect(origin: .zero, size: windowFrame.size),
            from: .zero,
            operation: .copy,
            fraction: 1
        )
        for patch in patches {
            let destination = CGRect(
                x: patch.appKitFrame.minX - windowFrame.minX,
                y: patch.appKitFrame.minY - windowFrame.minY,
                width: patch.appKitFrame.width,
                height: patch.appKitFrame.height
            )
            NSImage(cgImage: patch.image, size: patch.appKitFrame.size).draw(
                in: destination,
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
        }
        graphicsContext.flushGraphics()
        return context.makeImage()
    }

    private static func makeStreamConfiguration(
        width: Int,
        height: Int,
        showsCursor: Bool
    ) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.scalesToFit = false
        config.showsCursor = showsCursor
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        if #available(macOS 14.0, *) {
            config.captureResolution = .best
        }
        return config
    }

    /// Overlay / selection chrome that must never land on the clipboard.
    private static func windowsToExclude(from content: SCShareableContent) -> [SCWindow] {
        CaptureExclusionRegistry.shared.windows(in: content)
    }

    private static func scaleForFrame(_ frame: CGRect) -> CGFloat {
        let screen = ScreenGeometry.screen(for: frame)
        return screen?.backingScaleFactor ?? 2
    }

    private static var showsSystemCursor: Bool {
        CapturePointerPolicy.showsSystemCursor(
            colorPickerIsVisible: ColorPickerSession.shared.isMagnifierVisible,
            includeCursor: AppSettings.shared.captureOptions.pictureIncludesCursor
        )
    }

    /// Crops a window screenshot to a content rect expressed in AppKit global points.
    /// Window images from ScreenCaptureKit are top-left origin matching the window top.
    private static func cropWindowImage(
        _ image: CGImage,
        windowAppKitFrame: CGRect,
        contentAppKitFrame: CGRect
    ) -> CGImage? {
        let clipped = contentAppKitFrame.intersection(windowAppKitFrame).integral
        guard !clipped.isNull,
              clipped.width >= 1,
              clipped.height >= 1 else {
            return nil
        }

        let scaleX = CGFloat(image.width) / max(1, windowAppKitFrame.width)
        let scaleY = CGFloat(image.height) / max(1, windowAppKitFrame.height)

        // AppKit: origin bottom-left, Y up. Image: origin top-left of window, Y down.
        let pixelX = (clipped.minX - windowAppKitFrame.minX) * scaleX
        let pixelY = (windowAppKitFrame.maxY - clipped.maxY) * scaleY
        let pixelW = clipped.width * scaleX
        let pixelH = clipped.height * scaleY

        var crop = CGRect(x: pixelX, y: pixelY, width: pixelW, height: pixelH).integral
        crop = crop.intersection(
            CGRect(x: 0, y: 0, width: image.width, height: image.height)
        )
        guard crop.width >= 1, crop.height >= 1 else { return nil }
        return image.cropping(to: crop)
    }

    /// Snap's editor window, when Snap is the app in front and an editor is
    /// its main window.
    private static func frontmostEditorWindow() async throws -> WindowCaptureTarget? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID,
              let window = NSApp.mainWindow ?? NSApp.keyWindow,
              CaptureViewerWindowController.editorWindowNumbers.contains(window.windowNumber),
              let windowID = CGWindowID(exactly: window.windowNumber) else { return nil }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let shareable = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
        SnapLog.debug(.capture, "window target: the editor id=\(windowID)")
        return WindowCaptureTarget(window: shareable, appKitFrame: window.frame)
    }

    private static func frontmostCapturableWindow() async throws -> WindowCaptureTarget? {
        let ourPID = ProcessInfo.processInfo.processIdentifier
        guard let targetPID = FrontmostAppTracker.shared.targetPID(excluding: ourPID) else {
            return nil
        }
        let displayFrames = NSScreen.screens.map(\.frame)
        var focusedWindowFrame: CGRect?
        var didResolveFocusedWindow = false

        for attempt in 0..<3 {
            let content: SCShareableContent
            do {
                content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: true
                )
            } catch {
                if error is CancellationError || attempt == 2 { throw error }
                try await Task.sleep(for: .milliseconds(16))
                continue
            }
            let list = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
            ) as? [[String: Any]] ?? []

            let shareableWindows = content.windows.reduce(into: [CGWindowID: SCWindow]()) {
                $0[$1.windowID] = $1
            }
            let candidates = list.enumerated().compactMap { index, entry -> WindowCaptureCandidate? in
                guard let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
                      let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                      let cgLayer = entry[kCGWindowLayer as String] as? Int,
                      let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                      let quartzFrame = CGRect(
                          dictionaryRepresentation: bounds as CFDictionary
                      ),
                      let window = shareableWindows[windowID] else {
                    return nil
                }
                let title = window.title ?? entry[kCGWindowName as String] as? String
                return WindowCaptureCandidate(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    cgLayer: cgLayer,
                    shareableOwnerPID: window.owningApplication?.processID,
                    shareableLayer: window.windowLayer,
                    alpha: CGFloat(
                        (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
                    ),
                    cgFrame: ScreenGeometry.appKitRect(fromQuartz: quartzFrame),
                    shareableFrame: ScreenGeometry.appKitRect(fromQuartz: window.frame),
                    isOnScreen: window.isOnScreen,
                    isActive: window.isActive,
                    hasTitle: !(title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
                    zOrder: index
                )
            }

            if !didResolveFocusedWindow,
               candidates.filter({
                   $0.ownerPID == targetPID && $0.shareableOwnerPID == targetPID
               }).count > 1 {
                focusedWindowFrame = BrowserContentLocator.focusedWindowFrame(pid: targetPID)
                didResolveFocusedWindow = true
            }

            let selected = WindowCaptureSelection.select(
                targetPID: targetPID,
                candidates: candidates,
                focusedWindowFrame: focusedWindowFrame,
                displayFrames: displayFrames
            )
            if let selected, let window = shareableWindows[selected.windowID] {
                SnapLog.debug(
                    .capture,
                    "window target id=\(selected.windowID) pid=\(targetPID) "
                        + "frame=\(SnapLog.r(selected.shareableFrame)) "
                        + "active=\(selected.isActive)"
                )
                return WindowCaptureTarget(
                    window: window,
                    appKitFrame: selected.shareableFrame
                )
            }

            if attempt < 2 {
                try await Task.sleep(for: .milliseconds(16))
            }
        }

        SnapLog.warning(.capture, "window capture: no valid window for pid=\(targetPID)")
        return nil
    }

    enum ScreenshotError: LocalizedError {
        case noDisplay
        case invalidRegion
        case loupeUnavailable
        case imageCompositingFailed
        case invalidWindowCaptureDimensions

        var errorDescription: String? {
            switch self {
            case .noDisplay: return "No display available"
            case .invalidRegion: return "Invalid capture region"
            case .loupeUnavailable: return "The color picker loupe was not available for capture"
            case .imageCompositingFailed: return "Could not composite the color picker loupe"
            case .invalidWindowCaptureDimensions: return "Window capture returned an invalid size"
            }
        }
    }
}

// MARK: - Frontmost app (menu bar doesn’t steal window target)

/// Remembers the last frontmost app that isn’t Snap Snap, so “Screenshot Window”
/// from the menu still targets the previously active app.
@MainActor
final class FrontmostAppTracker {
    static let shared = FrontmostAppTracker()

    var lastForeignPID: pid_t?
    private var observer: NSObjectProtocol?

    private init() {}

    func start() {
        guard observer == nil else { return }
        let ourPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ourPID {
            lastForeignPID = front.processIdentifier
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            MainActor.assumeIsolated {
                guard pid != ProcessInfo.processInfo.processIdentifier else { return }
                FrontmostAppTracker.shared.lastForeignPID = pid
            }
        }
    }

    func stop() {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.observer = nil
        }
    }

    func targetPID(excluding ourPID: pid_t) -> pid_t? {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ourPID {
            lastForeignPID = front.processIdentifier
            return front.processIdentifier
        }
        if let lastForeignPID, lastForeignPID != ourPID {
            return lastForeignPID
        }
        return nil
    }
}
