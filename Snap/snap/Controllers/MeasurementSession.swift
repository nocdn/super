//
//  MeasurementSession.swift
//  snap
//
//  Coordinates capture, edge detection, mouse tracking, and overlay lifecycle.
//

import AppKit
import Combine
import CoreGraphics
import Foundation
import QuartzCore

private struct DetectionRequest: Sendable {
    let id: Int
    let cursor: CGPoint
    let target: DisplayCaptureTarget
    let guides: [Guide]
    let tolerance: MeasurementTolerance
    let toleranceRevision: Int
    let includeRayCaps: Bool
    let excludedWindowNumbers: Set<Int>
    var forceRefresh: Bool
    let cursorMoved: Bool
}

private actor EdgeDetectionService {
    static let shared = EdgeDetectionService()

    func measure(
        at point: CGPoint,
        in buffer: PixelBuffer,
        guides: [Guide],
        tolerance: MeasurementTolerance,
        includeRayCaps: Bool
    ) -> OverlayFrame {
        EdgeDetector.measure(
            atGlobal: point,
            in: buffer,
            guides: guides,
            tolerance: tolerance,
            includeRayCaps: includeRayCaps
        )
    }

    func shrinkWrap(
        selection: CGRect,
        in buffer: PixelBuffer,
        tolerance: MeasurementTolerance
    ) -> MeasurementBounds? {
        EdgeDetector.shrinkWrap(
            selectionGlobal: selection,
            in: buffer,
            tolerance: tolerance
        )
    }
}

private struct MeasurementClickCandidate {
    let frame: OverlayFrame
    let visibleAxes: MeasurementRayAxes
    let tolerance: MeasurementTolerance
}

private struct HeldPillFallbackClickCandidate {
    let measurementID: UUID
    let mouseDownLocation: CGPoint
    let sourceWindowNumber: Int
    let sessionRevision: Int
}

@MainActor
final class MeasurementSession: NSObject, ObservableObject {
    static let shared = MeasurementSession()

    private enum SelectionRecordingPhase: Equatable {
        case idle
        case starting(UUID)
        case recording(UUID)
        case finalizing(UUID)
    }

    private var clickMonitor: Any?
    private var localClickMonitor: Any?
    private var scrollMonitor: Any?
    private var localScrollMonitor: Any?
    private var toleranceScrollResetTask: Task<Void, Never>?
    private var toleranceScrollAccumulator: CGFloat = 0
    private var toleranceScrollGestureHandled = false
    private var toleranceScrubFeedbackTask: Task<Void, Never>?
    private var toleranceScrollTarget: UUID?
    private var toleranceScrollGestureActive = false
    private var heldOptionKeyState = HeldMeasurementOptionKeyState()
    private var heldOptionTimer: Timer?
    private var lastObservedHeldOptionPressed: Bool?
    private var heldMeasurementEditTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingHeldMeasurements: [UUID: HeldMeasurement] = [:]
    private var heldToleranceFeedbackTasks: [UUID: Task<Void, Never>] = [:]
#if DEBUG
    private var heldMeasurementTestBuffer: PixelBuffer?
#endif
    @Published private var selectionRecordingPhase = SelectionRecordingPhase.idle {
        didSet { HotkeyManager.shared.recordingStateDidChange() }
    }
    private var clickCandidate: MeasurementClickCandidate?
    private var heldPillFallbackClickCandidate: HeldPillFallbackClickCandidate?
    private var isRunning = false
    private(set) var isLiveMeasurementActive = false
    private var isRestoredSelectionMode = false
    var isStartingSelectionRecording: Bool {
        if case .starting = selectionRecordingPhase { return true }
        return false
    }
    var isSelectionRecordingActive: Bool {
        selectionRecordingPhase != .idle
    }
    var isRecordingSelection: Bool {
        if case .recording = selectionRecordingPhase { return true }
        return false
    }
    var isFinalizingSelectionRecording: Bool {
        if case .finalizing = selectionRecordingPhase { return true }
        return false
    }
    private(set) var isSelectionRecordingPaused = false
    private var selectionWorkTask: Task<Void, Never>?
    private var detectionTask: Task<Void, Never>?
    private var captureConfigurationTask: Task<Void, Never>?
    private var pendingDetection: DetectionRequest?
    private var latestDetectionID = 0
    private var toleranceRevision = 0
    private var sessionRevision = 0
    private var lastDetectionCursor = CGPoint(
        x: CGFloat.greatestFiniteMagnitude,
        y: CGFloat.greatestFiniteMagnitude
    )
    private var lastCaptureRefreshTime = CFTimeInterval.zero
    private var forceRefreshRequested = false
    private var overlayRenderRequested = false

    // Display-link-driven animations. Visual state advances exactly once per
    // display refresh instead of using independent Task.sleep loops.
    private var selectionRectAnimation: RectDisplayAnimation?
    private var selectionFadeAnimation: ScalarDisplayAnimation?
    private var snapChromeAnimation: ScalarDisplayAnimation?
    private var rayCapAnimation: ScalarDisplayAnimation?
    private var heldRayCapAnimations: [UUID: ScalarDisplayAnimation] = [:]
    private var horizontalRayAnimation: ScalarDisplayAnimation?
    private var verticalRayAnimation: ScalarDisplayAnimation?
    private var transientChromeAnimation: ScalarDisplayAnimation?
    private var persistentChromeAnimation: ScalarDisplayAnimation?
    private var retiringSelectionAnimation: ScalarDisplayAnimation?
    private var heldMeasurementRemovalAnimations: [UUID: ScalarDisplayAnimation] = [:]
    /// A frozen measurement's snowflake, springing in or out. Each settles
    /// on `destination`.
    private var heldFreezeAnimations: [UUID: (sample: (CFTimeInterval) -> (value: CGFloat, finished: Bool), destination: CGFloat)] = [:]
    /// Whether each placed measurement was frozen when last seen, so any
    /// change (a ⌥-click, undo, redo) animates its snowflake.
    private var knownFrozenMeasurements: [UUID: Bool] = [:]
    private var transientChromeAnimationCompletion: (() -> Void)?
    private var persistentChromeAnimationCompletion: (() -> Void)?
    /// Keeps detection active while measure mode waits for drawable ray geometry.
    private var isSnapChromeRevealPending = false
    private var isRayCapRevealPending = false
    private var isEscapeTransitioning = false

    // Stability: stop half-second flicker when the pointer is idle.
    private var lastPublishedBounds: MeasurementBounds?
    private var candidateBounds: MeasurementBounds?
    private var candidateHits = 0
    private var lastCursorSample = CGPoint.zero
    private var stationaryFlipLogBudget = 0

    // Option-expand: after a successful wrap, Option+move grows the selection
    // symmetrically from the wrapped rect's center.
    private var hasExpandableSelection = false
    private var expandCenter: CGPoint = .zero
    private var expandMinHalfWidth: CGFloat = 0
    private var expandMinHalfHeight: CGFloat = 0
    private var expandBaseHalfWidth: CGFloat = 0
    private var expandBaseHalfHeight: CGFloat = 0
    private var isOptionExpanding = false
    private var optionExpandOrigin: CGPoint = .zero
    private var focusRestoration: ApplicationFocusRestoration?

    private let overlayController = OverlayWindowController()

    /// Cursor must move at least this far (points) to count as "moving".
    private let cursorMoveEpsilon: CGFloat = 0.75
    /// Pixel edge change ignored while stationary unless it persists.
    private let stationaryConfirmFrames = 2
    /// One quick trackpad gesture changes exactly one discrete tolerance level.
    private let toleranceScrollThreshold: CGFloat = 12
    /// Finer steps so continuous 1…100 scrubbing feels fluid.
    private let continuousToleranceScrollThreshold: CGFloat = 3.5
    /// How long the dimensions pill keeps showing “Tolerance: N” after scrubbing.
    private let toleranceScrubFeedbackDurationNanoseconds: UInt64 = 1_000_000_000

    private override init() {
        super.init()
    }

    func start(restoredSelection: CGRect? = nil) {
        guard !isRunning else { return }
        isRunning = true
        heldOptionKeyState = HeldMeasurementOptionKeyState()
        _ = heldOptionKeyState.update(isPressed: NSEvent.modifierFlags.contains(.option), hoveredMeasurementID: nil)
        isRestoredSelectionMode = restoredSelection != nil
        sessionRevision += 1
        toleranceRevision += 1
        AppState.shared.measurementTolerance = AppSettings.shared.initialMeasurementTolerance
        AppState.shared.toleranceScrubDisplayValue = nil
        isLiveMeasurementActive = true
        isSnapChromeRevealPending = !isRestoredSelectionMode
        isRayCapRevealPending = false
        resetStability()
        HotkeyManager.shared.resetMeasurementRayKeys()
        HotkeyManager.shared.setEscapeEnabled(true)
        HotkeyManager.shared.setToleranceAdjustmentEnabled(!isRestoredSelectionMode)
        SnapLog.info(.session, isRestoredSelectionMode ? "restored selection START" : "measure mode START")
        activateApplicationForMeasurement()

        if !isRestoredSelectionMode, !AppState.shared.hasScreenPermission {
            Task {
                let ok = await PermissionService.requestScreenRecordingOnLaunch()
                if !ok {
                    AppState.shared.showToast("Grant Screen Recording in System Settings")
                }
            }
        }

        overlayController.show()
        overlayController.makeCursorWindowKey(containing: NSEvent.mouseLocation)
        publishExcludedWindows()
        installMouseMonitors()
        lastCursorSample = NSEvent.mouseLocation
        lastDetectionCursor = CGPoint(
            x: CGFloat.greatestFiniteMagnitude,
            y: CGFloat.greatestFiniteMagnitude
        )
        lastCaptureRefreshTime = 0
        forceRefreshRequested = !isRestoredSelectionMode
        overlayRenderRequested = true
        overlayController.startDisplayLink { [weak self] timestamp in
            self?.displayTick(timestamp: timestamp)
        }
        if let restoredSelection {
            restoreSelection(restoredSelection)
        }
    }

    func stop() {
        guard isRunning else { return }
        let hadSelectionRecording = selectionRecordingPhase != .idle
        isRunning = false
        heldOptionTimer?.invalidate()
        heldOptionTimer = nil
        lastObservedHeldOptionPressed = nil
        cancelHeldMeasurementEdits()
        isRestoredSelectionMode = false
        sessionRevision += 1
        isLiveMeasurementActive = false
        if case let .starting(operationID) = selectionRecordingPhase {
            RegionRecorder.shared.cancelStart(operationID: operationID)
            Task { await RegionRecorder.shared.discardRecording(operationID: operationID) }
        } else if case let .recording(operationID) = selectionRecordingPhase {
            Task { await RegionRecorder.shared.discardRecording(operationID: operationID) }
        }
        selectionRecordingPhase = .idle
        isSelectionRecordingPaused = false
        HotkeyManager.shared.setEscapeEnabled(false)
        HotkeyManager.shared.setToleranceAdjustmentEnabled(false)
        HotkeyManager.shared.setPostSelectionShortcutsEnabled(false)
        overlayController.stopDisplayLink()
        selectionWorkTask?.cancel()
        selectionWorkTask = nil
        detectionTask?.cancel()
        detectionTask = nil
        pendingDetection = nil
        clickCandidate = nil
        heldPillFallbackClickCandidate = nil
        selectionRectAnimation = nil
        selectionFadeAnimation = nil
        snapChromeAnimation = nil
        rayCapAnimation = nil
        horizontalRayAnimation = nil
        verticalRayAnimation = nil
        transientChromeAnimation = nil
        persistentChromeAnimation = nil
        retiringSelectionAnimation = nil
        heldMeasurementRemovalAnimations.removeAll()
        heldFreezeAnimations.removeAll()
        knownFrozenMeasurements.removeAll()
        transientChromeAnimationCompletion = nil
        persistentChromeAnimationCompletion = nil
        isSnapChromeRevealPending = false
        isRayCapRevealPending = false
        isEscapeTransitioning = false
        HotkeyManager.shared.resetMeasurementRayKeys()
        clearExpandableSelection()
        removeMouseMonitors()
        overlayController.hide()
        let previousCaptureConfiguration = captureConfigurationTask
        captureConfigurationTask = Task {
            if let previousCaptureConfiguration {
                await previousCaptureConfiguration.value
            }
            await ScreenCaptureService.shared.reset()
        }
        resetStability()
        if hadSelectionRecording {
            RecordingStopStatusItem.shared.hide()
        }
        restorePreviouslyActiveApplication()
        SnapLog.info(.session, "measure mode STOP")
    }

    /// First Escape fades the live cursor measurement while preserving static
    /// measurements. A second Escape fades that persistent chrome before exit.
    func handleEscape() {
        guard isRunning, !isEscapeTransitioning else { return }
        let state = AppState.shared

        if isFinalizingSelectionRecording {
            sessionRevision += 1
            selectionRecordingPhase = .idle
        }

        guard !state.isRecordingSelection else {
            state.stopMeasuring()
            return
        }

        if isRestoredSelectionMode {
            SnapLog.info(.session, "post-selection Escape")
            isEscapeTransitioning = true
            cancelSelectionRecordingStart(restoreLiveMeasurement: false)
            prepareForEscapeFade()
            HotkeyManager.shared.setPostSelectionShortcutsEnabled(false)
            overlayController.hideSelectionInteraction()
            if !state.guides.isEmpty || !state.heldMeasurements.isEmpty {
                animatePersistentChrome(to: 0)
            }
            animateTransientChrome(to: 0) { [weak self] in
                guard let self, self.isRunning else { return }
                self.isEscapeTransitioning = false
                state.stopMeasuring()
            }
            return
        }

        isEscapeTransitioning = true
        cancelSelectionRecordingStart(restoreLiveMeasurement: false)
        HotkeyManager.shared.setToleranceAdjustmentEnabled(false)
        if isLiveMeasurementActive {
            prepareForEscapeFade()
            animateTransientChrome(to: 0) { [weak self] in
                guard let self, self.isRunning else { return }
                self.isEscapeTransitioning = false
                if !state.heldMeasurements.isEmpty || !state.guides.isEmpty {
                    self.suspendLiveMeasurement()
                } else {
                    state.stopMeasuring()
                }
            }
            return
        }

        overlayController.startDisplayLink { [weak self] timestamp in
            self?.displayTick(timestamp: timestamp)
        }
        animatePersistentChrome(to: 0) { [weak self] in
            guard let self, self.isRunning else { return }
            self.isEscapeTransitioning = false
            state.stopMeasuring()
        }
    }

    /// Give system screenshot workflows the same first-stage dismissal as one
    /// Escape press without allowing an already-suspended session to advance
    /// to the destructive second stage.
    func prepareForSystemCapture() {
        guard isLiveMeasurementActive else { return }
        // The capture workflow owns focus restoration through completion. Do
        // not reactivate the underlying app while its selector is still starting.
        _ = takeFocusRestoration()
        handleEscape()
    }

    /// Native system selectors need Snap chrome and input handling gone before
    /// they begin, rather than waiting for the normal Escape fade to complete.
    func prepareForSystemSelector() {
        guard isLiveMeasurementActive else { return }
        _ = takeFocusRestoration()

        let state = AppState.shared
        if isRestoredSelectionMode
            || (state.heldMeasurements.isEmpty && state.guides.isEmpty) {
            state.stopMeasuring()
        } else {
            suspendLiveMeasurement()
        }
    }

    func withMeasurementOverlaysInvisible<T>(
        _ body: () async throws -> T
    ) async rethrows -> T {
        try await overlayController.withOverlaysInvisible(body)
    }

    private func suspendLiveMeasurement() {
        guard isRunning, isLiveMeasurementActive else { return }
        isLiveMeasurementActive = false
        isEscapeTransitioning = false
        HotkeyManager.shared.setToleranceAdjustmentEnabled(false)

        selectionWorkTask?.cancel()
        selectionWorkTask = nil
        detectionTask?.cancel()
        detectionTask = nil
        pendingDetection = nil
        clickCandidate = nil
        heldPillFallbackClickCandidate = nil
        selectionRectAnimation = nil
        selectionFadeAnimation = nil
        snapChromeAnimation = nil
        rayCapAnimation = nil
        horizontalRayAnimation = nil
        verticalRayAnimation = nil
        transientChromeAnimation = nil
        retiringSelectionAnimation = nil
        transientChromeAnimationCompletion = nil
        isSnapChromeRevealPending = false
        isRayCapRevealPending = false
        clearExpandableSelection()
        removeMouseMonitors()
        if !hasActiveDisplayAnimation {
            overlayController.stopDisplayLink()
        }

        let state = AppState.shared
        state.overlayFrame = nil
        state.rayCapVisibility = 1
        state.isDraggingSelection = false
        state.dragStart = nil
        state.dragCurrent = nil
        state.selectionOpacity = 1
        state.transientChromeOpacity = 0
        state.snapChromeOpacity = 0
        state.retiringSelectionStart = nil
        state.retiringSelectionCurrent = nil
        state.retiringSelectionOpacity = 0
        state.showContextMenu = false
        HotkeyManager.shared.resetMeasurementRayKeys()

        // Static measurements remain visible, but the transparent full-screen
        // overlay must no longer intercept mouse input.
        overlayController.setClickThrough(true)
        restorePreviouslyActiveApplication()
        resetStability()
        overlayController.render(state: state)
        SnapLog.info(
            .session,
            "live measurement suspended; held=\(state.heldMeasurements.count)"
        )
    }

    private func prepareForEscapeFade() {
        selectionWorkTask?.cancel()
        selectionWorkTask = nil
        detectionTask?.cancel()
        detectionTask = nil
        pendingDetection = nil
        selectionRectAnimation = nil
        selectionFadeAnimation = nil
        retiringSelectionAnimation = nil
        clearExpandableSelection()
    }

    func captureCurrent(style: ScreenshotService.Style) async {
        let state = AppState.shared
        if let selection = currentSelectionRect() {
            state.rememberMeasurementSelection(selection)
        }
        guard let rect = currentCaptureRect(),
              let image = await ScreenshotService.capture(rect: rect, style: style) else {
            state.showToast("Nothing to capture")
            SnapLog.warning(.session, "capture aborted — no rect/image")
            return
        }
        ClipboardService.copyImage(image)
        if let url = ScreenshotService.saveToDesktop(
            image,
            capturedContent: CapturedApplicationResolver.info(for: rect)
        ) {
            state.showToast(style == .cleanAsset ? "Asset saved · \(url.lastPathComponent)" : "Annotated shot saved")
            SnapLog.info(.session, "saved \(url.lastPathComponent) style=\(String(describing: style))")
        } else {
            state.showToast("Copied image to clipboard")
        }
        // Match selection copy/save and finished recordings: exit measure mode.
        state.stopMeasuring()
    }

    /// Selection screenshot: clean shot → clipboard, then shared screenshot animation.
    func captureSelectionToClipboard() async {
        let state = AppState.shared
        if state.isRecordingSelection {
            await stopSelectionRecording(destination: .copy)
            return
        }
        guard await copySelectionPicture() else { return }
        // Match stop-recording: hand off to the preview and exit measure mode
        // so measuring does not resume under the thumbnail.
        state.stopMeasuring()
    }

    /// While the area records (the bar's Copy key): a picture of it as it is
    /// now, copied and off to its preview, the recording carrying on.
    func copySelectionPictureWhileRecording() async {
        guard AppState.shared.isRecordingSelection else { return }
        await copySelectionPicture()
    }

    /// Captures the selection, copies it and hands it to its preview.
    @discardableResult
    private func copySelectionPicture() async -> Bool {
        let state = AppState.shared
        guard let rect = currentSelectionRect(),
              let image = await ScreenshotService.capture(rect: rect, style: .cleanAsset) else {
            state.showToast("Nothing to capture")
            SnapLog.warning(.session, "clipboard capture aborted — no rect/image")
            return false
        }
        state.rememberMeasurementSelection(rect)
        guard let cgImage = image.cgImage(
            forProposedRect: nil,
            context: nil,
            hints: nil
        ) else {
            state.showToast("Couldn't copy screenshot")
            SnapLog.error(.session, "clipboard capture failed — could not resolve CGImage")
            return false
        }
        do {
            try await ScreenshotDeliveryService.deliver(
                cgImage,
                from: rect,
                capturedContent: CapturedApplicationResolver.info(for: rect),
                forceCopyToClipboard: true,
                allowsAutomaticSave: false
            )
        } catch {
            state.showToast("Couldn't copy screenshot")
            SnapLog.error(.session, "clipboard capture failed — \(error.localizedDescription)")
            return false
        }
        SnapLog.info(.session, "copied selection \(Int(rect.width.rounded()))×\(Int(rect.height.rounded())) to clipboard")
        return true
    }

    func startSelectionRecording(format: RecordingFormat? = nil) async {
        let state = AppState.shared
        guard selectionRecordingPhase == .idle else { return }
        if state.isRecordingScreen || RegionRecorder.shared.isActive {
            state.showToast("Already recording")
            return
        }
        guard let rect = currentSelectionRect() else {
            state.showToast("Nothing to record")
            return
        }
        state.rememberMeasurementSelection(rect)
        selectionWorkTask?.cancel()
        selectionWorkTask = nil
        selectionRectAnimation = nil
        state.isDraggingSelection = false
        state.dragStart = CGPoint(x: rect.minX, y: rect.minY)
        state.dragCurrent = CGPoint(x: rect.maxX, y: rect.maxY)
        let operationID = UUID()
        selectionRecordingPhase = .starting(operationID)
        HotkeyManager.shared.setToleranceAdjustmentEnabled(false)
        do {
            // Click-through so the user can use the rest of the Mac while recording.
            // The selection's bar stays, as the way to see and stop it.
            overlayController.setClickThrough(true)
            overlayController.hideSelectionInteraction(keepingActionBar: true)
            let recordingFocusRestoration = takeFocusRestoration()
            defer { recordingFocusRestoration?.restore() }
            state.selectionPillLabelOverride = nil
            publishExcludedWindows()
            try await RegionRecorder.shared.start(
                region: rect,
                excludingWindowNumbers: CaptureExclusionRegistry.shared.windowNumbers,
                recordingFormat: format,
                operationID: operationID
            )
            guard isRunning,
                  isLiveMeasurementActive,
                  !isEscapeTransitioning,
                  selectionRecordingPhase == .starting(operationID) else {
                if selectionRecordingPhase == .starting(operationID) {
                    selectionRecordingPhase = .idle
                    restoreSelectionRecordingUI()
                }
                await RegionRecorder.shared.discardRecording(operationID: operationID)
                return
            }
            selectionRecordingPhase = .recording(operationID)
            isSelectionRecordingPaused = false
            RecordingStopStatusItem.shared.show(for: .selection)
            requestOverlayRender()
            SnapLog.info(.session, "selection recording started")
        } catch {
            let shouldHandleFailure = selectionRecordingPhase == .starting(operationID) && isRunning
            if selectionRecordingPhase == .starting(operationID) {
                selectionRecordingPhase = .idle
            }
            guard shouldHandleFailure else { return }
            restoreSelectionRecordingUI()
            state.showToast(RegionRecorder.startFailureMessage(for: error))
            SnapLog.error(.session, "start recording failed: \(error.localizedDescription)")
        }
    }

    /// Stop uses automatic settings. ⌘C forces copy and ⌘S forces save while
    /// preserving the other automatic setting in both cases.
    func stopSelectionRecording(
        destination: RecordingDeliveryIntent = .automatic,
        outputFormat: RecordingFormat? = nil
    ) async {
        let state = AppState.shared
        if isStartingSelectionRecording {
            cancelSelectionRecordingStart(restoreLiveMeasurement: true)
            return
        }
        // Claim the operation immediately so every stop trigger shares one handoff.
        guard case let .recording(operationID) = selectionRecordingPhase else { return }
        let completionFocusRestoration = ColorSamplerService.shared.isActive
            ? nil
            : ApplicationFocusRestoration.capture()
        defer { completionFocusRestoration?.restore() }
        let recordingSessionRevision = sessionRevision
        let recordedRegion = currentSelectionRect()
        selectionRecordingPhase = .finalizing(operationID)
        isSelectionRecordingPaused = false
        RecordingStopStatusItem.shared.hide()
        defer {
            if selectionRecordingPhase == .finalizing(operationID) {
                selectionRecordingPhase = .idle
            }
        }

        requestOverlayRender()

        let previewPlacement = AppSettings.shared.recordingPreviewPlacement
        let convertsToGIF = (outputFormat ?? RegionRecorder.shared.currentRecordingFormat) == .gif
        let pendingPreview = RegionRecorder.shared.endTakingFrames()
        var conversionToken: RecordingPreviewToken?
        // Off to the corner at once, as the bar went, from the first frame;
        // the file is finished (and delivered) behind it.
        if previewPlacement != .disabled, let recordedRegion, let pendingPreview {
            // One start for the preview and the bar going with it, set off now.
            let flightBeginTime = CACurrentMediaTime() + ScreenshotFeedbackStyle.flashLeadInDuration
            conversionToken = ScreenshotPreviewController.shared.presentPendingRecording(
                pendingPreview.image,
                duration: pendingPreview.duration,
                from: recordedRegion,
                placement: previewPlacement,
                convertsToGIF: convertsToGIF,
                flightBeginTime: flightBeginTime
            )
            if let conversionToken {
                SelectionActionBarController.shared.dismiss(
                    flyingFrom: recordedRegion,
                    to: conversionToken.landingFrame,
                    beginningAt: flightBeginTime
                )
                state.stopMeasuring()
            }
        }
        if conversionToken == nil {
            // No early preview to go with: out of the way at once, as before.
            SelectionActionBarController.shared.dismissForAction(flyingTo: previewPlacement)
        }
        do {
            let outcome = try await RecordingDeliveryService.finish(
                operationID: operationID,
                destination: destination,
                generatePreview: previewPlacement != .disabled,
                outputFormat: outputFormat
            ) { preview, lease in
                if let conversionToken {
                    ScreenshotPreviewController.shared.attachRecordingPlayback(conversionToken, lease: lease)
                    return
                }
                guard let recordedRegion else {
                    lease.markPreviewDismissed()
                    return
                }
                conversionToken = ScreenshotPreviewController.shared.presentPendingRecording(
                    preview.image,
                    duration: preview.duration,
                    from: recordedRegion,
                    placement: previewPlacement,
                    convertsToGIF: true
                )
                if let conversionToken {
                    ScreenshotPreviewController.shared.attachRecordingPlayback(conversionToken, lease: lease)
                    state.stopMeasuring()
                } else {
                    lease.markPreviewDismissed()
                }
            }

            let canReportDeliveryFailure = conversionToken != nil
                || isCurrentRecordingFinalization(
                    operationID: operationID,
                    sessionRevision: recordingSessionRevision
                )
            if canReportDeliveryFailure {
                if outcome.didAttemptSave, !outcome.didSave,
                   outcome.didAttemptCopy, !outcome.didCopyToClipboard {
                    state.showToast("Couldn't save or copy recording")
                } else if outcome.didAttemptSave, !outcome.didSave {
                    state.showToast("Couldn't save recording")
                } else if outcome.didAttemptCopy, !outcome.didCopyToClipboard {
                    state.showToast("Couldn't copy recording")
                    SnapLog.error(
                        .session,
                        "clipboard write failed for \(outcome.url.lastPathComponent)"
                    )
                }
            }
            if let error = outcome.conversionError {
                state.showToast("Couldn't convert to GIF; kept MP4")
                SnapLog.error(.session, error.localizedDescription)
            }

            if let conversionToken {
                if outcome.didCopyToClipboard {
                    ScreenshotPreviewController.shared.markPreviewAsPasteDismissable(conversionToken)
                }
                _ = ScreenshotPreviewController.shared.completeRecordingPreview(
                    conversionToken,
                    finalURL: outcome.url,
                    showsSaveButton: !outcome.didSave
                )
                SnapLog.info(
                    .session,
                    "selection recording \(outcome.logAction) \(outcome.url.lastPathComponent)"
                )
                return
            }

            if let recordedRegion {
                if previewPlacement == .disabled {
                    guard isCurrentRecordingFinalization(
                        operationID: operationID,
                        sessionRevision: recordingSessionRevision
                    ) else { return }
                    state.stopMeasuring()
                } else if let preview = outcome.preview {
                    guard isCurrentRecordingFinalization(
                        operationID: operationID,
                        sessionRevision: recordingSessionRevision
                    ) else { return }
                    ScreenshotPreviewController.shared.presentVideo(
                        preview.image,
                        videoURL: outcome.url,
                        duration: preview.duration,
                        from: recordedRegion,
                        placement: previewPlacement,
                        showsSaveButton: !outcome.didSave,
                        dismissOnPaste: outcome.didCopyToClipboard
                    )
                    state.stopMeasuring()
                } else {
                    if isCurrentRecordingFinalization(
                        operationID: operationID,
                        sessionRevision: recordingSessionRevision
                    ) {
                        restoreAfterFailedRecordingStop(
                            selection: recordedRegion,
                            sessionRevision: recordingSessionRevision,
                            operationID: operationID
                        )
                        if !outcome.hadDeliveryFailure {
                            state.showSelectionPillMessage(outcome.fallbackMessage)
                        }
                    }
                    if let error = outcome.previewError {
                        SnapLog.warning(
                            .capture,
                            "\(outcome.logAction) recording preview failed: \(error.localizedDescription)"
                        )
                    }
                }
            } else if isCurrentRecordingFinalization(
                operationID: operationID,
                sessionRevision: recordingSessionRevision
            ) {
                restoreAfterFailedRecordingStop(
                    selection: nil,
                    sessionRevision: recordingSessionRevision,
                    operationID: operationID
                )
                if !outcome.hadDeliveryFailure {
                    state.showSelectionPillMessage(outcome.fallbackMessage)
                }
            }
            SnapLog.notice(
                .session,
                "selection recording \(outcome.logAction) \(outcome.url.lastPathComponent)"
            )
        } catch {
            if let conversionToken {
                if let deliveryError = error as? RecordingDeliveryService.DeliveryError {
                    _ = ScreenshotPreviewController.shared.completeRecordingPreview(
                        conversionToken,
                        finalURL: deliveryError.recoverableURL,
                        showsSaveButton: deliveryError.showsSaveButton
                    )
                    state.showToast(deliveryError.localizedDescription)
                    SnapLog.error(.session, "recording delivery failed: \(error.localizedDescription)")
                    return
                }
                // It flew before the file was finished; it goes with it.
                ScreenshotPreviewController.shared.failRecordingPreview(conversionToken)
            }
            let shouldReportError = conversionToken != nil
                || isCurrentRecordingFinalization(
                    operationID: operationID,
                    sessionRevision: recordingSessionRevision
                )
            restoreAfterFailedRecordingStop(
                selection: recordedRegion,
                sessionRevision: recordingSessionRevision,
                operationID: operationID
            )
            // File often still lands even if the writer reports a racey status.
            SnapLog.error(.session, "stop recording failed: \(error.localizedDescription)")
            guard shouldReportError else { return }
            switch destination {
            case .automatic:
                let settings = AppSettings.shared
                if settings.recordingAutomaticallySaves {
                    state.showToast("Couldn't save recording")
                } else if settings.recordingAutomaticallyCopies {
                    state.showToast("Couldn't copy recording")
                } else {
                    state.showToast("Couldn't finish recording")
                }
            case .save:
                state.showToast("Couldn't save recording")
            case .copy:
                if case let RecordingDeliveryService.DeliveryError.clipboardWriteFailed(
                    _,
                    savedToDownloads
                ) = error,
                   savedToDownloads {
                    state.showToast("Couldn't copy; saved to Downloads")
                } else {
                    state.showToast("Couldn't copy recording")
                }
            }
        }
    }

    private func restoreAfterFailedRecordingStop(
        selection: CGRect?,
        sessionRevision expectedRevision: Int,
        operationID: UUID
    ) {
        guard isCurrentRecordingFinalization(
            operationID: operationID,
            sessionRevision: expectedRevision
        ) else { return }
        selectionRectAnimation = nil
        guard isRunning, isLiveMeasurementActive else { return }
        let state = AppState.shared
        if let selection {
            state.dragStart = selection.origin
            state.dragCurrent = CGPoint(x: selection.maxX, y: selection.maxY)
            state.selectionOpacity = 1
        }
        activateApplicationForMeasurement()
        restoreMeasurementInputState()
        requestOverlayRender()
    }

    func setSelectionRecordingPaused(_ paused: Bool) {
        let paused = paused && isRecordingSelection
        guard paused != isSelectionRecordingPaused else { return }
        isSelectionRecordingPaused = paused
        renderOverlayImmediately()
    }

    @discardableResult
    func recordingCaptureDidFail(operationID: UUID) -> Bool {
        guard selectionRecordingPhase == .starting(operationID)
                || selectionRecordingPhase == .recording(operationID) else { return false }
        selectionRecordingPhase = .idle
        isSelectionRecordingPaused = false
        restoreSelectionRecordingUI()
        AppState.shared.showToast("Recording stopped unexpectedly")
        return true
    }

    private func isCurrentRecordingFinalization(
        operationID: UUID,
        sessionRevision expectedRevision: Int
    ) -> Bool {
        sessionRevision == expectedRevision
            && selectionRecordingPhase == .finalizing(operationID)
    }

    private func cancelSelectionRecordingStart(restoreLiveMeasurement: Bool) {
        guard case let .starting(operationID) = selectionRecordingPhase else { return }
        selectionRecordingPhase = .idle
        RegionRecorder.shared.cancelStart(operationID: operationID)
        Task { await RegionRecorder.shared.discardRecording(operationID: operationID) }

        RecordingStopStatusItem.shared.hide()
        if restoreLiveMeasurement,
           isRunning,
           isLiveMeasurementActive,
           !isEscapeTransitioning {
            activateApplicationForMeasurement()
            restoreMeasurementInputState()
        }
        requestOverlayRender()
    }

    private func restoreSelectionRecordingUI() {
        RecordingStopStatusItem.shared.hide()
        if isLiveMeasurementActive, !isEscapeTransitioning {
            activateApplicationForMeasurement()
            restoreMeasurementInputState()
        }
        requestOverlayRender()
    }

    private func restoreMeasurementInputState() {
        HotkeyManager.shared.setToleranceAdjustmentEnabled(!isRestoredSelectionMode)
        if isRestoredSelectionMode {
            overlayController.setClickThrough(true)
            if let selection = currentSelectionRect() {
                overlayController.showSelectionInteraction(for: selection, focus: true)
            }
        } else {
            overlayController.setClickThrough(false)
            overlayController.makeCursorWindowKey(containing: NSEvent.mouseLocation)
        }
    }

    /// True when a committed selection marquee is on screen.
    var hasCommittedSelection: Bool {
        currentSelectionRect() != nil
    }

    var committedSelectionRect: CGRect? {
        currentSelectionRect()
    }

    private func currentCaptureRect() -> CGRect? {
        if let selection = currentSelectionRect() {
            return selection
        }
        return AppState.shared.overlayFrame?.bounds?.rect
    }

    private func currentSelectionRect() -> CGRect? {
        let state = AppState.shared
        guard !state.isDraggingSelection,
              let s = state.dragStart,
              let c = state.dragCurrent else { return nil }
        let rect = CGRect(
            x: min(s.x, c.x),
            y: min(s.y, c.y),
            width: abs(c.x - s.x),
            height: abs(c.y - s.y)
        )
        guard rect.width >= 3, rect.height >= 3 else { return nil }
        return rect
    }

    func restoreSelection(_ selection: CGRect) {
        guard isRunning, isLiveMeasurementActive else { return }
        let selection = constrainedSelectionRect(selection)
        guard selection.width >= 3, selection.height >= 3 else {
            AppState.shared.showToast("Last measurement is no longer on screen")
            return
        }

        selectionWorkTask?.cancel()
        selectionWorkTask = nil
        selectionRectAnimation = nil
        selectionFadeAnimation = nil
        retiringSelectionAnimation = nil
        clearExpandableSelection()

        let state = AppState.shared
        state.isDraggingSelection = false
        state.dragStart = selection.origin
        state.dragCurrent = CGPoint(x: selection.maxX, y: selection.maxY)
        state.selectionOpacity = 1
        state.transientChromeOpacity = 1
        state.rememberMeasurementSelection(selection)
        commitExpandableSelection(selection)
        hideSnapChrome()
        enterPostSelectionMode()
        requestOverlayRender()
        SnapLog.info(.session, "restored selection \(SnapLog.r(selection))")
    }

    private func enterPostSelectionMode() {
        guard isRunning else { return }
        isRestoredSelectionMode = true
        isSnapChromeRevealPending = false
        forceRefreshRequested = false
        pendingDetection = nil
        detectionTask?.cancel()
        detectionTask = nil
        HotkeyManager.shared.resetMeasurementRayKeys()
        HotkeyManager.shared.setToleranceAdjustmentEnabled(false)
        HotkeyManager.shared.setPostSelectionShortcutsEnabled(true)
        removeMouseMonitors()

        let state = AppState.shared
        state.enterPostSelection()
        state.overlayFrame = nil
        state.isDraggingSelection = false
        state.snapChromeOpacity = 0
        overlayController.setClickThrough(true)
        if let selection = currentSelectionRect() {
            overlayController.showSelectionInteraction(for: selection, focus: true)
        }
        overlayRenderRequested = true
        SnapLog.info(.session, "post-selection overlay active")
    }

    // MARK: - Mouse

    private func installMouseMonitors() {
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown]) { [weak self] event in
            // Use the same global AppKit coordinates as the rays and drag
            // updates. Capture before dispatch so a later cursor move cannot
            // change which display owns the mouse-down point.
            let location = NSEvent.mouseLocation
            Task { @MainActor in
                self?.handleClick(event, at: location)
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown]) { [weak self] event in
            self?.handleClick(event, at: NSEvent.mouseLocation)
            return event
        }
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            Task { @MainActor in
                self?.handleToleranceScroll(event)
            }
        }
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.handleToleranceScroll(event) == true ? nil : event
        }
    }

    private func removeMouseMonitors() {
        [clickMonitor, localClickMonitor, scrollMonitor, localScrollMonitor]
            .compactMap { $0 }
            .forEach {
                NSEvent.removeMonitor($0)
            }
        clickMonitor = nil
        localClickMonitor = nil
        scrollMonitor = nil
        localScrollMonitor = nil
        heldPillFallbackClickCandidate = nil
        toleranceScrollResetTask?.cancel()
        toleranceScrollResetTask = nil
        toleranceScrollAccumulator = 0
        toleranceScrollGestureHandled = false
        toleranceScrollGestureActive = false
        toleranceScrollTarget = nil
        toleranceScrubFeedbackTask?.cancel()
        toleranceScrubFeedbackTask = nil
    }

    @discardableResult
    func handleToleranceScroll(_ event: NSEvent, heldMeasurementID: UUID? = nil) -> Bool {
        guard isRunning,
              !isEscapeTransitioning,
              !isSelectionRecordingActive,
              !overlayController.isMenuOpen else { return false }

        let hoveredID = heldMeasurementID ?? self.heldMeasurementID(at: NSEvent.mouseLocation)
        if !event.hasPreciseScrollingDeltas || event.phase.contains(.began) || !toleranceScrollGestureActive {
            if toleranceScrollTarget != hoveredID {
                toleranceScrollAccumulator = 0
                toleranceScrollGestureHandled = false
            }
            toleranceScrollTarget = hoveredID
        }
        let target = toleranceScrollTarget
        guard target != nil || (isLiveMeasurementActive && !isRestoredSelectionMode) else { return false }
        toleranceScrollGestureActive = event.hasPreciseScrollingDeltas
        scheduleToleranceScrollReset()

        if AppSettings.shared.scrollToScrubTolerances {
            handleContinuousToleranceScroll(event, heldMeasurementID: target)
        } else {
            handleDiscreteToleranceScroll(event, heldMeasurementID: target)
        }
        return target != nil
    }

    private func handleDiscreteToleranceScroll(_ event: NSEvent, heldMeasurementID: UUID?) {
        if event.phase.contains(.began) {
            toleranceScrollAccumulator = 0
            toleranceScrollGestureHandled = false
        }

        let rawY = event.scrollingDeltaY
        guard abs(rawY) > abs(event.scrollingDeltaX), abs(rawY) > 0 else { return }

        if !event.hasPreciseScrollingDeltas {
            if rawY < 0 {
                adjustTolerance(by: 1, heldMeasurementID: heldMeasurementID)
            } else {
                adjustTolerance(by: -1, heldMeasurementID: heldMeasurementID)
            }
            return
        }

        guard !toleranceScrollGestureHandled else { return }

        toleranceScrollAccumulator += rawY
        guard abs(toleranceScrollAccumulator) >= toleranceScrollThreshold else { return }

        toleranceScrollGestureHandled = true
        if toleranceScrollAccumulator < 0 {
            adjustTolerance(by: 1, heldMeasurementID: heldMeasurementID)
        } else {
            adjustTolerance(by: -1, heldMeasurementID: heldMeasurementID)
        }
    }

    /// Continuous mode: allow multiple steps per gesture so the full 1…100
    /// range can be scrubbed fluidly.
    private func handleContinuousToleranceScroll(_ event: NSEvent, heldMeasurementID: UUID?) {
        if event.phase.contains(.began) {
            toleranceScrollAccumulator = 0
        }

        let rawY = event.scrollingDeltaY
        guard abs(rawY) > abs(event.scrollingDeltaX), abs(rawY) > 0 else { return }

        if !event.hasPreciseScrollingDeltas {
            adjustTolerance(by: rawY < 0 ? 1 : -1, heldMeasurementID: heldMeasurementID)
            return
        }

        toleranceScrollAccumulator += rawY
        while abs(toleranceScrollAccumulator) >= continuousToleranceScrollThreshold {
            if toleranceScrollAccumulator < 0 {
                adjustTolerance(by: 1, heldMeasurementID: heldMeasurementID)
                toleranceScrollAccumulator += continuousToleranceScrollThreshold
            } else {
                adjustTolerance(by: -1, heldMeasurementID: heldMeasurementID)
                toleranceScrollAccumulator -= continuousToleranceScrollThreshold
            }
        }
    }

    private func scheduleToleranceScrollReset() {
        toleranceScrollResetTask?.cancel()
        toleranceScrollResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.toleranceScrollResetTask = nil
            self.toleranceScrollAccumulator = 0
            self.toleranceScrollGestureHandled = false
            self.toleranceScrollGestureActive = false
            self.toleranceScrollTarget = nil
        }
    }

    private func handleClick(_ event: NSEvent, at loc: CGPoint) {
        guard !isEscapeTransitioning,
              !isStartingSelectionRecording,
              !isFinalizingSelectionRecording else { return }
        let state = AppState.shared
        if let measurementID = overlayController.heldMeasurementInteractionID(
            for: event.window
        ) {
            SnapLog.notice(
                .overlay,
                "held pill monitor event=\(event.type.rawValue) id=\(measurementID)"
            )
            return
        }
        if event.window == nil,
           (event.type == .leftMouseDown || event.type == .leftMouseUp),
           let measurementID = heldMeasurementID(at: loc) {
            if event.type == .leftMouseDown {
                SnapLog.notice(
                    .overlay,
                    "held pill global event delegated id=\(measurementID) point=\(SnapLog.p(loc))"
                )
            }
            return
        }

        if event.type == .rightMouseDown {
            // The menu-bar Stop item is the sole in-app stop control while the
            // desktop and the fixed selection remain usable during recording.
            guard !state.isRecordingSelection else { return }
            clickCandidate = nil
            heldPillFallbackClickCandidate = nil
            state.contextMenuLocation = loc
            state.showContextMenu = true
            if selectionOverlayContains(loc) || selectionPillContains(loc) {
                SnapLog.debug(.session, "selection menu @ \(SnapLog.p(loc))")
                overlayController.showSelectionMenu(at: loc)
            } else {
                // Let the desktop keep context menus outside the dimensions pill.
                guard !state.isRecordingSelection else { return }
                SnapLog.debug(.session, "context menu @ \(SnapLog.p(loc))")
                overlayController.showContextMenu(at: loc)
            }
            return
        }

        if event.type == .leftMouseDown {
            guard !isRestoredSelectionMode else { return }
            clickCandidate = nil
            heldPillFallbackClickCandidate = nil
            state.showContextMenu = false

            // Don't intercept desktop interaction while a recording is active.
            // Stop is handled by the temporary menu-bar status item.
            if state.isRecordingSelection {
                return
            }

            if overlayController.isFullOverlayWindow(event.window),
               let sourceWindowNumber = event.window?.windowNumber,
               let measurementID = heldMeasurementID(at: loc) {
                heldPillFallbackClickCandidate = HeldPillFallbackClickCandidate(
                    measurementID: measurementID,
                    mouseDownLocation: loc,
                    sourceWindowNumber: sourceWindowNumber,
                    sessionRevision: sessionRevision
                )
                SnapLog.notice(
                    .overlay,
                    "held pill fallback mouseDown id=\(measurementID) point=\(SnapLog.p(loc))"
                )
                return
            }

            // Non-held pills remain passive and must not begin a selection drag.
            if selectionPillContains(loc) {
                SnapLog.notice(.overlay, "selection pill click point=\(SnapLog.p(loc))")
                return
            }
            if liveMeasurementPillContains(loc) {
                SnapLog.notice(.overlay, "live pill click point=\(SnapLog.p(loc))")
                return
            }

            // Preserve the coherent live measurement shown at mouse-down. If
            // mouse-up remains within the click threshold, this exact ray,
            // cursor intersection, and dimension pill become a held snapshot.
            clickCandidate = state.overlayFrame.map { frame in
                var frame = frame
                frame.includesRayCaps = state.showsRayCaps && frame.includesRayCaps
                return MeasurementClickCandidate(
                    frame: frame,
                    visibleAxes: state.visibleRayAxes,
                    tolerance: state.measurementTolerance
                )
            }

            selectionWorkTask?.cancel()
            selectionWorkTask = nil
            selectionRectAnimation = nil
            selectionFadeAnimation = nil

            // Committed (or post-mouseup) selection: fade it out and restore rays.
            let hasExistingSelection = state.dragStart != nil
                && state.dragCurrent != nil
                && !state.isDraggingSelection
            if hasExistingSelection {
                beginRetiringSelection(
                    start: state.dragStart!,
                    current: state.dragCurrent!
                )
                clearExpandableSelection()
            } else {
                clearExpandableSelection()
            }
            // Every drag hides the live rays while the marquee is active.
            hideSnapChrome()

            state.selectionOpacity = 1
            state.isDraggingSelection = true
            state.dragStart = loc
            state.dragCurrent = loc
            requestOverlayRender()
            SnapLog.debug(.session, "drag select start @ \(SnapLog.p(loc)) existing=\(hasExistingSelection)")
            return
        }

        if event.type == .leftMouseUp {
            if let fallback = heldPillFallbackClickCandidate,
               event.window?.windowNumber == fallback.sourceWindowNumber {
                heldPillFallbackClickCandidate = nil
                let accepted = fallback.sessionRevision == sessionRevision
                    && isRunning
                    && isLiveMeasurementActive
                    && !isRestoredSelectionMode
                    && hypot(
                        loc.x - fallback.mouseDownLocation.x,
                        loc.y - fallback.mouseDownLocation.y
                    ) < 3
                SnapLog.notice(
                    .overlay,
                    "held pill fallback mouseUp id=\(fallback.measurementID) accepted=\(accepted)"
                )
                if accepted {
                    if event.modifierFlags.contains(.option) {
                        toggleHeldMeasurementFrozen(id: fallback.measurementID)
                    } else {
                        fadeOutHeldMeasurement(id: fallback.measurementID)
                    }
                }
                return
            }
            if state.isDraggingSelection {
                let candidate = clickCandidate
                self.clickCandidate = nil
                guard let start = state.dragStart else { return }
                let dragLocation = constrainedSelectionPoint(loc, start: start)
                state.dragCurrent = dragLocation
                state.isDraggingSelection = false
                requestOverlayRender()

                let selection = CGRect(
                    x: min(start.x, dragLocation.x),
                    y: min(start.y, dragLocation.y),
                    width: abs(dragLocation.x - start.x),
                    height: abs(dragLocation.y - start.y)
                )
                guard selection.width >= 3, selection.height >= 3 else {
                    state.dragStart = nil
                    state.dragCurrent = nil
                    clearExpandableSelection()
                    // Plain click — bring the rays back.
                    revealSnapChrome()
                    if let candidate, candidate.frame.bounds != nil {
                        state.pinSnapMeasurement(
                            candidate.frame,
                            visibleAxes: candidate.visibleAxes,
                            tolerance: candidate.tolerance
                        )
                        SnapLog.info(
                            .session,
                            "pinned snap measurement @ \(SnapLog.p(candidate.frame.cursorGlobal))"
                        )
                    } else {
                        SnapLog.debug(.session, "plain click — no measurement to pin")
                    }
                    return
                }
                // Keep rays faded once a real selection is underway / committed.
                hideSnapChrome()
                refineAndAnimateSelection(selection)
            }
        }
    }

    // MARK: - Display-linked update pipeline

    /// May be called by low-frequency state changes (toast, guides, capture
    /// completion). The next display callback publishes one coherent snapshot.
    func requestOverlayRender() {
        if isRunning, !isLiveMeasurementActive {
            overlayController.render(state: AppState.shared)
            return
        }
        overlayRenderRequested = true
    }

    func setVisibleRayAxes(
        _ axes: MeasurementRayAxes,
        animated: Bool
    ) {
        let state = AppState.shared
        state.visibleRayAxes = axes
        let horizontalTarget: CGFloat = axes.contains(.horizontal) ? 1 : 0
        let verticalTarget: CGFloat = axes.contains(.vertical) ? 1 : 0
        let shouldAnimate = animated
            && isRunning
            && isLiveMeasurementActive
            && !isRestoredSelectionMode
            && !isEscapeTransitioning
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        updateHorizontalRayVisibility(to: horizontalTarget, animated: shouldAnimate)
        updateVerticalRayVisibility(to: verticalTarget, animated: shouldAnimate)
        overlayRenderRequested = true
    }

    private func updateHorizontalRayVisibility(to target: CGFloat, animated: Bool) {
        let state = AppState.shared
        let initial = state.horizontalRayVisibility
        guard animated, abs(initial - target) > 0.001 else {
            state.horizontalRayVisibility = target
            horizontalRayAnimation = nil
            return
        }
        guard horizontalRayAnimation?.destination != target else { return }
        horizontalRayAnimation = ScalarDisplayAnimation(
            source: initial,
            destination: target,
            startedAt: CACurrentMediaTime(),
            duration: MotionSpec.rayCapToggle,
            curve: target > initial ? .easeOut : .easeIn
        )
    }

    private func updateVerticalRayVisibility(to target: CGFloat, animated: Bool) {
        let state = AppState.shared
        let initial = state.verticalRayVisibility
        guard animated, abs(initial - target) > 0.001 else {
            state.verticalRayVisibility = target
            verticalRayAnimation = nil
            return
        }
        guard verticalRayAnimation?.destination != target else { return }
        verticalRayAnimation = ScalarDisplayAnimation(
            source: initial,
            destination: target,
            startedAt: CACurrentMediaTime(),
            duration: MotionSpec.rayCapToggle,
            curve: target > initial ? .easeOut : .easeIn
        )
    }

    /// Publish the current state synchronously when two excluded overlay
    /// windows need to exchange visual ownership without a blank or doubled
    /// compositor frame.
    func renderOverlayImmediately() {
        guard isRunning else { return }
        overlayRenderRequested = false
        overlayController.render(state: AppState.shared)
    }

    func forceRefreshScreenBuffer() {
        forceRefreshRequested = true
        overlayRenderRequested = true
    }

    func fadeOutHeldMeasurement(id: UUID) {
        let state = AppState.shared
        guard isRunning,
              !isEscapeTransitioning,
              !isStartingSelectionRecording,
              !isFinalizingSelectionRecording,
              let measurement = state.heldMeasurements.first(where: { $0.id == id }),
              state.beginRetiringHeldMeasurement(measurement) else { return }
        activateForHeldMeasurementInteraction()
        heldMeasurementRemovalAnimations[id] = ScalarDisplayAnimation(
            source: 1,
            destination: 0,
            startedAt: CACurrentMediaTime(),
            duration: MotionSpec.chromeFade,
            curve: .easeOut
        )
        state.removeHeldMeasurement(id: id)
        if !isLiveMeasurementActive {
            overlayController.startDisplayLink { [weak self] timestamp in
                self?.displayTick(timestamp: timestamp)
            }
        }
        overlayRenderRequested = true
        overlayController.render(state: state)
    }

    /// ⌥-click on a placed measurement's pill: freeze it where it is, or let
    /// it follow the screen again. The ⌥ press was for the click, so its
    /// release leaves the caps alone.
    func toggleHeldMeasurementFrozen(id: UUID) {
        heldOptionKeyState.optionClickDidHappen()
        guard canEditHeldMeasurements,
              !isStartingSelectionRecording,
              !isFinalizingSelectionRecording else { return }
        AppState.shared.toggleHeldMeasurementFrozen(id: id)
    }

    /// Placed measurements may follow the screen while measure mode is up
    /// (never in the synthetic-pixel regression, which captures nothing).
    var tracksHeldMeasurements: Bool {
#if DEBUG
        isRunning && heldMeasurementTestBuffer == nil
#else
        isRunning
#endif
    }

    /// A tolerance or caps edit is measuring it again: following the screen
    /// waits, rather than racing it.
    func hasPendingHeldMeasurementEdit(id: UUID) -> Bool {
        heldMeasurementEditTasks[id] != nil
    }

    /// The snowflake springs in on a measurement just frozen and out of one
    /// let go (its pill dipping just past its plain width, then settling),
    /// however it changed.
    private func animateHeldFreezeChanges() {
        let state = AppState.shared
        let now = CACurrentMediaTime()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var known: [UUID: Bool] = [:]
        var started = false
        for measurement in state.heldMeasurements {
            let id = measurement.id
            known[id] = measurement.isFrozen
            guard let wasFrozen = knownFrozenMeasurements[id], wasFrozen != measurement.isFrozen else { continue }
            let target: CGFloat = measurement.isFrozen ? 1 : 0
            let current = heldFreezeAnimations[id]?.sample(now).value ?? (wasFrozen ? 1 : 0)
            guard !reduceMotion else {
                heldFreezeAnimations[id] = nil
                state.heldFreezeVisibility[id] = nil
                continue
            }
            // Going, only the pill moves, so its dip gets a little more bounce
            // to be seen at all.
            let spring = SpringDisplayAnimation(
                source: current,
                destination: target,
                startedAt: now,
                perceptualDuration: MotionSpec.heldFreeze,
                bounce: measurement.isFrozen ? 0.32 : 0.4
            )
            heldFreezeAnimations[id] = (spring.sample, target)
            state.heldFreezeVisibility[id] = current
            started = true
        }
        knownFrozenMeasurements = known
        for id in heldFreezeAnimations.keys where known[id] == nil {
            heldFreezeAnimations[id] = nil
            state.heldFreezeVisibility[id] = nil
        }
        if started, !isLiveMeasurementActive {
            overlayController.startDisplayLink { [weak self] timestamp in
                self?.displayTick(timestamp: timestamp)
            }
        }
    }

    func measurementEditStateDidChange() {
        guard isRunning else { return }
        let state = AppState.shared
        animateHeldFreezeChanges()
        updateHeldOptionMonitor()
        let restoredIDs = state.retiringHeldMeasurements.compactMap { measurement in
            state.heldMeasurements.contains(where: { $0.id == measurement.id })
                ? measurement.id
                : nil
        }
        for id in restoredIDs {
            heldMeasurementRemovalAnimations[id] = nil
            state.finishRetiringHeldMeasurement(id: id)
        }
        stopDisplayLinkIfSuspendedAndIdle()

        guard MeasurementSessionPolicy.shouldStopAfterEdit(
            isLiveMeasurementActive: isLiveMeasurementActive,
            isRestoredSelectionMode: isRestoredSelectionMode,
            isEscapeTransitioning: isEscapeTransitioning,
            hasHeldMeasurements: !state.heldMeasurements.isEmpty,
            hasGuides: !state.guides.isEmpty,
            hasRetiringHeldMeasurements: !state.retiringHeldMeasurements.isEmpty
        ) else { return }
        state.stopMeasuring()
    }

    private func stopDisplayLinkIfSuspendedAndIdle() {
        guard isRunning,
              !isLiveMeasurementActive,
              !isEscapeTransitioning,
              !hasActiveDisplayAnimation else { return }
        overlayController.stopDisplayLink()
    }

    private var hasActiveDisplayAnimation: Bool {
        selectionRectAnimation != nil
            || selectionFadeAnimation != nil
            || snapChromeAnimation != nil
            || rayCapAnimation != nil
            || !heldRayCapAnimations.isEmpty
            || horizontalRayAnimation != nil
            || verticalRayAnimation != nil
            || transientChromeAnimation != nil
            || persistentChromeAnimation != nil
            || retiringSelectionAnimation != nil
            || !heldMeasurementRemovalAnimations.isEmpty
            || !heldFreezeAnimations.isEmpty
    }

    func makeToleranceStricter() {
        adjustTolerance(by: 1)
    }

    func makeToleranceMoreLenient() {
        adjustTolerance(by: -1)
    }

    func measurementTolerancePreferencesDidChange() {
        toleranceRevision += 1
        forceRefreshRequested = true
        requestOverlayRender()
    }

    /// Settings toggle for continuous vs discrete scroll mode.
    func measurementScrollModeDidChange() {
        guard isRunning else { return }
        let state = AppState.shared
        let next = AppSettings.shared.initialMeasurementTolerance
        if state.measurementTolerance != next {
            state.measurementTolerance = next
        }
        state.toleranceScrubDisplayValue = nil
        toleranceScrubFeedbackTask?.cancel()
        toleranceScrubFeedbackTask = nil
        toleranceScrollAccumulator = 0
        toleranceScrollGestureHandled = false
        toleranceRevision += 1
        forceRefreshRequested = true
        requestOverlayRender()
    }

    private var canEditHeldMeasurements: Bool {
        isRunning && !isEscapeTransitioning && !isSelectionRecordingActive
            && !AppState.shared.isDraggingSelection && !overlayController.isMenuOpen
    }

    private func updateHeldOptionMonitor() {
        guard isRunning, !AppState.shared.heldMeasurements.isEmpty else {
            heldOptionTimer?.invalidate()
            heldOptionTimer = nil
            lastObservedHeldOptionPressed = nil
            return
        }
        guard heldOptionTimer == nil else { return }
        // Nonactivating pills cannot rely on receiving modifier events while
        // another app owns keyboard focus. Keep this alive after live mode exits.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollHeldOptionFlags() }
        }
        RunLoop.main.add(timer, forMode: .common)
        heldOptionTimer = timer
    }

    private func pollHeldOptionFlags(_ flags: NSEvent.ModifierFlags? = nil, at point: CGPoint? = nil) {
        let flags = flags ?? NSEvent.modifierFlags
        guard flags.contains(.option) != lastObservedHeldOptionPressed else { return }
        handleHeldMeasurementOptionFlags(
            flags, allowsEditing: HotkeyManager.shared.allowsHeldMeasurementEditing, at: point
        )
    }

    func handleHeldMeasurementOptionFlags(
        _ flags: NSEvent.ModifierFlags,
        allowsEditing: Bool,
        at point: CGPoint? = nil
    ) {
        lastObservedHeldOptionPressed = flags.contains(.option)
        let hoveredID = allowsEditing && canEditHeldMeasurements
            ? heldMeasurementID(at: point ?? NSEvent.mouseLocation) : nil
        guard let id = heldOptionKeyState.update(
            isPressed: flags.contains(.option), hoveredMeasurementID: hoveredID
        ), var measurement = editableHeldMeasurement(id: id) else { return }
        SnapLog.notice(.measure, "held Option toggle id=\(id) caps=\(!measurement.drawsRayCaps)")
        measurement.toggleRayCaps()
        remeasureHeldMeasurement(measurement)
    }

    private func editableHeldMeasurement(id: UUID) -> HeldMeasurement? {
        guard canEditHeldMeasurements,
              let current = AppState.shared.heldMeasurements.first(where: { $0.id == id }) else { return nil }
        return pendingHeldMeasurements[id] ?? current
    }

    private func adjustHeldMeasurementTolerance(id: UUID, by offset: Int) {
        guard var measurement = editableHeldMeasurement(id: id) else { return }
        var current = measurement.tolerance
        if AppSettings.shared.scrollToScrubTolerances, !current.isContinuous {
            current = .scrubbing(Int(current.edgeThreshold.rounded()))
        } else if !AppSettings.shared.scrollToScrubTolerances, current.isContinuous {
            current = .defaultLevel
        }
        let next = current.stepped(by: offset)
        showHeldToleranceFeedback(next.displayName, id: id)
        guard next != measurement.tolerance else { return }
        measurement.tolerance = next
        if !next.isContinuous {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
        remeasureHeldMeasurement(measurement)
    }

    private func showHeldToleranceFeedback(_ text: String, id: UUID) {
        AppState.shared.heldMeasurementToleranceFeedback[id] = text
        requestOverlayRender()
        heldToleranceFeedbackTasks[id]?.cancel()
        heldToleranceFeedbackTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.heldToleranceFeedbackTasks[id] = nil
            AppState.shared.heldMeasurementToleranceFeedback[id] = nil
            self.requestOverlayRender()
        }
    }

    private func remeasureHeldMeasurement(_ desired: HeldMeasurement) {
        let state = AppState.shared
        guard canEditHeldMeasurements,
              let original = state.heldMeasurements.first(where: { $0.id == desired.id }),
              let target = DisplayCaptureTarget.containing(desired.detectionOrigin) else { return }
#if DEBUG
        if heldMeasurementTestBuffer == nil { activateForHeldMeasurementInteraction() }
#else
        activateForHeldMeasurementInteraction()
#endif
        let revision = sessionRevision
        let guides = state.guides
        let excludedWindows = CaptureExclusionRegistry.shared.windowNumbers
        pendingHeldMeasurements[desired.id] = desired
        SnapLog.notice(.measure, "held edit requested id=\(desired.id) tolerance=\(desired.tolerance.displayName) caps=\(desired.drawsRayCaps) live=\(isLiveMeasurementActive)")
        // Finish the in-flight capture instead of cancelling it on every scroll
        // tick. Detection then uses the newest requested settings on those pixels.
        guard heldMeasurementEditTasks[desired.id] == nil else { return }
        heldMeasurementEditTasks[desired.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.heldMeasurementEditTasks[desired.id] = nil
                    self.pendingHeldMeasurements[desired.id] = nil
                }
            }
            if let configuration = self.captureConfigurationTask { await configuration.value }
            guard !Task.isCancelled else { return }
            let buffer: PixelBuffer?
#if DEBUG
            if let testBuffer = self.heldMeasurementTestBuffer {
                buffer = testBuffer
            } else {
                buffer = await ScreenCaptureService.shared.buffer(
                    for: target, forceRefresh: false, allowStaleWhileRefreshing: false,
                    excludingWindowNumbers: excludedWindows
                )
            }
#else
            buffer = await ScreenCaptureService.shared.buffer(
                for: target, forceRefresh: false, allowStaleWhileRefreshing: false,
                excludingWindowNumbers: excludedWindows
            )
#endif
            guard !Task.isCancelled else { return }
            guard let buffer else {
                SnapLog.warning(.measure, "held edit capture failed id=\(desired.id)")
                state.showToast("Could not refresh this measurement")
                return
            }
            var expectedOriginal = original
            while let latest = self.pendingHeldMeasurements[desired.id] {
                let frame = await EdgeDetectionService.shared.measure(
                    at: latest.detectionOrigin,
                    in: buffer,
                    guides: guides,
                    tolerance: latest.tolerance,
                    includeRayCaps: latest.drawsRayCaps
                )
                guard !Task.isCancelled else { return }
                guard self.isRunning, self.sessionRevision == revision,
                      !self.isEscapeTransitioning, !self.isSelectionRecordingActive,
                      state.guides == guides,
                      state.heldMeasurements.contains(expectedOriginal) else {
                    SnapLog.notice(.measure, "held edit discarded id=\(desired.id) session=\(self.sessionRevision == revision) original=\(state.heldMeasurements.contains(expectedOriginal))")
                    return
                }
                guard let updated = latest.remeasured(with: frame) else {
                    state.showToast("Could not refresh this measurement")
                    return
                }
                if expectedOriginal.drawsRayCaps != updated.drawsRayCaps {
                    self.animateHeldRayCaps(from: expectedOriginal, to: updated)
                }
                state.replaceHeldMeasurement(expectedOriginal, with: updated)
                SnapLog.notice(.measure, "held edit applied id=\(updated.id) dimensions=\(updated.label) tolerance=\(updated.tolerance.displayName) caps=\(updated.drawsRayCaps)")
                expectedOriginal = updated
                if self.pendingHeldMeasurements[desired.id] == latest {
                    self.pendingHeldMeasurements[desired.id] = nil
                }
            }
        }
    }

    func cancelHeldMeasurementEdits() {
        heldMeasurementEditTasks.values.forEach { $0.cancel() }
        heldMeasurementEditTasks.removeAll()
        pendingHeldMeasurements.removeAll()
        heldToleranceFeedbackTasks.values.forEach { $0.cancel() }
        heldToleranceFeedbackTasks.removeAll()
        AppState.shared.heldMeasurementToleranceFeedback.removeAll()
        heldRayCapAnimations.removeAll()
        AppState.shared.heldRayCapVisibility.removeAll()
        stopDisplayLinkIfSuspendedAndIdle()
        requestOverlayRender()
    }

    private func adjustTolerance(by offset: Int, heldMeasurementID: UUID? = nil) {
        if let heldMeasurementID {
            adjustHeldMeasurementTolerance(id: heldMeasurementID, by: offset)
            return
        }
        guard isRunning,
              isLiveMeasurementActive,
              !isEscapeTransitioning,
              !isStartingSelectionRecording,
              !isFinalizingSelectionRecording,
              !AppState.shared.isRecordingSelection else { return }

        let state = AppState.shared
        // Keep live mode in sync if settings flipped mid-session.
        var current = state.measurementTolerance
        let wantsContinuous = AppSettings.shared.scrollToScrubTolerances
        if wantsContinuous, !current.isContinuous {
            current = AppSettings.shared.initialMeasurementTolerance
            state.measurementTolerance = current
        } else if !wantsContinuous, current.isContinuous {
            current = .defaultLevel
            state.measurementTolerance = current
            state.toleranceScrubDisplayValue = nil
        }

        let next = current.stepped(by: offset)
        guard next != state.measurementTolerance else {
            if next.isContinuous, let value = next.continuousValue {
                showToleranceScrubFeedback(value)
            }
            return
        }

        state.measurementTolerance = next
        toleranceRevision += 1
        pendingDetection = nil
        lastDetectionCursor = CGPoint(
            x: CGFloat.greatestFiniteMagnitude,
            y: CGFloat.greatestFiniteMagnitude
        )
        resetStability()
        overlayRenderRequested = true

        if let value = next.continuousValue {
            showToleranceScrubFeedback(value)
            // Avoid a haptic storm while scrubbing through dozens of values.
        } else {
            NSHapticFeedbackManager.defaultPerformer.perform(
                .levelChange,
                performanceTime: .now
            )
        }
        SnapLog.info(
            .measure,
            "tolerance \(next.displayName.lowercased()) threshold=\(Int(next.edgeThreshold))"
        )
    }

    private func showToleranceScrubFeedback(_ value: Int) {
        let state = AppState.shared
        state.toleranceScrubDisplayValue = value
        overlayRenderRequested = true
        toleranceScrubFeedbackTask?.cancel()
        toleranceScrubFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: self?.toleranceScrubFeedbackDurationNanoseconds ?? 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.toleranceScrubFeedbackTask = nil
            guard AppState.shared.toleranceScrubDisplayValue == value else { return }
            AppState.shared.toleranceScrubDisplayValue = nil
            self.overlayRenderRequested = true
        }
    }

    /// Option is a momentary precision override: hide caps and use the legacy
    /// one-pixel detector for as long as the modifier remains down. Polling on
    /// the display clock also catches modifier changes while the pointer is
    /// stationary or the overlay is not the key window.
    private func updateRayCapMode() -> Bool {
        let optionHeld = NSEvent.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .contains(.option)
        let shouldShowRayCaps = !optionHeld || heldOptionKeyState.targetsHeldMeasurement
        let state = AppState.shared
        guard state.showsRayCaps != shouldShowRayCaps else { return false }

        state.showsRayCaps = shouldShowRayCaps
        if shouldShowRayCaps {
            if let frame = state.overlayFrame,
               frame.includesRayCaps,
               frame.bounds != nil {
                animateRayCaps(to: 1)
            } else {
                isRayCapRevealPending = true
                rayCapAnimation = nil
                state.rayCapVisibility = 0
            }
        } else {
            isRayCapRevealPending = false
            animateRayCaps(to: 0)
        }
        pendingDetection = nil
        lastDetectionCursor = CGPoint(
            x: CGFloat.greatestFiniteMagnitude,
            y: CGFloat.greatestFiniteMagnitude
        )
        resetStability()
        overlayRenderRequested = true
        SnapLog.debug(
            .measure,
            shouldShowRayCaps ? "ray caps enabled" : "Option thin-ray override"
        )
        return true
    }

    private func displayTick(timestamp: CFTimeInterval) {
        guard isRunning else { return }
        let state = AppState.shared
        var changed = updateAnimations(at: timestamp)
        guard isRunning else { return }
        if !isLiveMeasurementActive || isEscapeTransitioning {
            if changed || overlayRenderRequested {
                overlayRenderRequested = false
                overlayController.render(state: state)
            }
            return
        }

        if isFinalizingSelectionRecording {
            if changed || overlayRenderRequested {
                overlayRenderRequested = false
                overlayController.render(state: state)
            }
            return
        }

        if isRestoredSelectionMode {
            let cursor = NSEvent.mouseLocation
            overlayController.updateDisplayLinkScreen(containing: cursor)
            let oldStart = state.dragStart
            let oldCurrent = state.dragCurrent
            updateOptionExpand(cursor: cursor)
            changed = changed || oldStart != state.dragStart || oldCurrent != state.dragCurrent
            if changed || overlayRenderRequested {
                overlayRenderRequested = false
                overlayController.render(state: state)
            }
            return
        }

        changed = updateRayCapMode() || changed

        let cursor = NSEvent.mouseLocation
        overlayController.updateDisplayLinkScreen(containing: cursor)

        if state.isDraggingSelection {
            let dragCursor = state.dragStart.map {
                constrainedSelectionPoint(cursor, start: $0)
            } ?? cursor
            if state.dragCurrent != dragCursor {
                state.dragCurrent = dragCursor
                changed = true
            }
        } else {
            let oldStart = state.dragStart
            let oldCurrent = state.dragCurrent
            updateOptionExpand(cursor: cursor)
            changed = changed || oldStart != state.dragStart || oldCurrent != state.dragCurrent
        }

        // Cursor chrome follows the display clock even if the latest edge result
        // is still crossing an actor boundary. Bounds catch up independently.
        if state.snapChromeOpacity > 0.001,
           var liveFrame = state.overlayFrame,
           liveFrame.cursorGlobal != cursor {
            liveFrame.cursorGlobal = cursor
            state.overlayFrame = liveFrame
            changed = true
        }

        let cursorMovedForDetection = hypot(
            cursor.x - lastDetectionCursor.x,
            cursor.y - lastDetectionCursor.y
        ) >= cursorMoveEpsilon
        let refreshDue = timestamp - lastCaptureRefreshTime >= 0.35
        let chromeNeedsMeasurement = !state.isRecordingSelection
            && (state.snapChromeOpacity > 0.001 || isSnapChromeRevealPending)
        let shouldDetect = forceRefreshRequested
            || (chromeNeedsMeasurement
                && (cursorMovedForDetection || refreshDue || state.overlayFrame == nil))

        if shouldDetect, let target = DisplayCaptureTarget.containing(cursor) {
            let force = forceRefreshRequested || refreshDue
            forceRefreshRequested = false
            if force { lastCaptureRefreshTime = timestamp }
            enqueueDetection(
                cursor: cursor,
                target: target,
                guides: state.guides,
                tolerance: state.measurementTolerance,
                toleranceRevision: toleranceRevision,
                includeRayCaps: state.showsRayCaps,
                forceRefresh: force,
                cursorMoved: hypot(
                    cursor.x - lastCursorSample.x,
                    cursor.y - lastCursorSample.y
                ) >= cursorMoveEpsilon
            )
        }

        if changed || overlayRenderRequested {
            overlayRenderRequested = false
            overlayController.render(state: state)
        }
    }

    private func enqueueDetection(
        cursor: CGPoint,
        target: DisplayCaptureTarget,
        guides: [Guide],
        tolerance: MeasurementTolerance,
        toleranceRevision: Int,
        includeRayCaps: Bool,
        forceRefresh: Bool,
        cursorMoved: Bool
    ) {
        latestDetectionID += 1
        lastDetectionCursor = cursor
        var request = DetectionRequest(
            id: latestDetectionID,
            cursor: cursor,
            target: target,
            guides: guides,
            tolerance: tolerance,
            toleranceRevision: toleranceRevision,
            includeRayCaps: includeRayCaps,
            excludedWindowNumbers: CaptureExclusionRegistry.shared.windowNumbers,
            forceRefresh: forceRefresh,
            cursorMoved: cursorMoved
        )
        if let pendingDetection, pendingDetection.forceRefresh {
            request.forceRefresh = true
        }
        pendingDetection = request
        startNextDetectionIfNeeded()
    }

    private func startNextDetectionIfNeeded() {
        guard detectionTask == nil, let request = pendingDetection else { return }
        pendingDetection = nil
        detectionTask = Task { [weak self] in
            guard let self else { return }
            if let captureConfigurationTask = self.captureConfigurationTask {
                await captureConfigurationTask.value
            }
            let buffer = await ScreenCaptureService.shared.buffer(
                for: request.target,
                forceRefresh: request.forceRefresh,
                allowStaleWhileRefreshing: true,
                excludingWindowNumbers: request.excludedWindowNumbers
            )
            let frame: OverlayFrame?
            if let buffer, !Task.isCancelled {
                frame = await EdgeDetectionService.shared.measure(
                    at: request.cursor,
                    in: buffer,
                    guides: request.guides,
                    tolerance: request.tolerance,
                    includeRayCaps: request.includeRayCaps
                )
            } else {
                frame = nil
            }
            guard !Task.isCancelled else { return }
            self.completeDetection(request, frame: frame)
        }
    }

    private func completeDetection(_ request: DetectionRequest, frame: OverlayFrame?) {
        detectionTask = nil
        defer { startNextDetectionIfNeeded() }
        // Requests are executed serially, so publishing each completed frame
        // preserves order and avoids starvation when detection takes slightly
        // longer than one 120Hz interval. A single pending slot still ensures
        // intermediate cursor positions are coalesced.
        guard isRunning,
              isLiveMeasurementActive,
              !isRestoredSelectionMode,
              request.toleranceRevision == toleranceRevision,
              request.includeRayCaps == AppState.shared.showsRayCaps else { return }

        var published = frame ?? OverlayFrame(
            cursorGlobal: request.cursor,
            bounds: nil,
            leftDistance: nil,
            rightDistance: nil,
            topDistance: nil,
            bottomDistance: nil,
            objectBox: nil,
            displayScale: request.target.scale,
            includesRayCaps: request.includeRayCaps
        )
        published.bounds = stabilize(
            published.bounds,
            cursor: request.cursor,
            cursorMoved: request.cursorMoved
        )
        if request.cursorMoved {
            lastCursorSample = request.cursor
        }
        published.cursorGlobal = NSEvent.mouseLocation
        let state = AppState.shared
        state.overlayFrame = published
        if request.includeRayCaps,
           published.bounds != nil,
           isRayCapRevealPending {
            isRayCapRevealPending = false
            animateRayCaps(to: 1)
        }
        if isSnapChromeRevealPending,
           published.bounds != nil,
           !state.isDraggingSelection,
           state.dragStart == nil,
           !state.isRecordingSelection {
            revealSnapChrome()
        } else if state.snapChromeOpacity > 0.001 {
            overlayRenderRequested = true
        }
    }

    // MARK: - Smart drag selection

    private func refineAndAnimateSelection(_ selection: CGRect) {
        selectionWorkTask?.cancel()
        guard let target = DisplayCaptureTarget.containing(
            CGPoint(x: selection.midX, y: selection.midY)
        ) else {
            beginFadeOutSelection()
            return
        }
        let excludedWindowNumbers = CaptureExclusionRegistry.shared.windowNumbers
        let tolerance = AppState.shared.measurementTolerance
        let toleranceRevision = self.toleranceRevision
        selectionWorkTask = Task { [weak self] in
            guard let self else { return }
            guard let buffer = await ScreenCaptureService.shared.buffer(
                for: target,
                forceRefresh: true,
                excludingWindowNumbers: excludedWindowNumbers
            ) else {
                guard !Task.isCancelled else { return }
                beginFadeOutSelection()
                return
            }
            let wrapped = await EdgeDetectionService.shared.shrinkWrap(
                selection: selection,
                in: buffer,
                tolerance: tolerance
            )
            guard !Task.isCancelled else { return }
            guard toleranceRevision == self.toleranceRevision else {
                self.refineAndAnimateSelection(selection)
                return
            }
            guard let wrapped else {
                SnapLog.info(.measure, "selection found no enclosed edges — fading out")
                beginFadeOutSelection()
                return
            }

            SnapLog.info(
                .measure,
                "selection \(SnapLog.r(selection)) → \(SnapLog.bounds(wrapped))"
            )
            beginSelectionAnimation(from: selection, to: wrapped.rect)
        }
    }

    private func beginSelectionAnimation(from source: CGRect, to destination: CGRect) {
        selectionFadeAnimation = nil
        selectionRectAnimation = RectDisplayAnimation(
            source: source,
            destination: destination,
            startedAt: CACurrentMediaTime(),
            duration: MotionSpec.selectionSnap
        )
        overlayRenderRequested = true
    }

    private func beginFadeOutSelection() {
        let state = AppState.shared
        selectionRectAnimation = nil
        selectionFadeAnimation = ScalarDisplayAnimation(
            source: state.selectionOpacity,
            destination: 0,
            startedAt: CACurrentMediaTime(),
            duration: MotionSpec.chromeFade,
            curve: .easeOut
        )
        overlayRenderRequested = true
    }

    /// Snapshot the old selection so it can fade while a new drag starts.
    private func beginRetiringSelection(start: CGPoint, current: CGPoint) {
        let state = AppState.shared
        state.retiringSelectionStart = start
        state.retiringSelectionCurrent = current
        state.retiringSelectionOpacity = state.selectionOpacity

        retiringSelectionAnimation = ScalarDisplayAnimation(
            source: state.retiringSelectionOpacity,
            destination: 0,
            startedAt: CACurrentMediaTime(),
            duration: MotionSpec.chromeFade,
            curve: .easeOut
        )
        overlayRenderRequested = true
    }

    /// Remember the wrapped rect so Option+move can grow it from its center.
    private func commitExpandableSelection(_ rect: CGRect) {
        expandCenter = CGPoint(x: rect.midX, y: rect.midY)
        expandMinHalfWidth = max(1, rect.width / 2)
        expandMinHalfHeight = max(1, rect.height / 2)
        expandBaseHalfWidth = expandMinHalfWidth
        expandBaseHalfHeight = expandMinHalfHeight
        hasExpandableSelection = true
        isOptionExpanding = false
        SnapLog.debug(
            .session,
            "expandable selection center=\(SnapLog.p(expandCenter)) half=\(Int(expandMinHalfWidth.rounded()))×\(Int(expandMinHalfHeight.rounded()))"
        )
    }

    private func clearExpandableSelection() {
        hasExpandableSelection = false
        isOptionExpanding = false
        expandCenter = .zero
        expandMinHalfWidth = 0
        expandMinHalfHeight = 0
        expandBaseHalfWidth = 0
        expandBaseHalfHeight = 0
        optionExpandOrigin = .zero
    }

    /// While Option is held after a successful wrap, mouse deltas grow/shrink the
    /// selection from the wrap center: +X expands left+right, +Y expands up+down.
    private func updateOptionExpand(cursor: CGPoint) {
        // Region is fixed at record start — don't reshape the marquee mid-take.
        guard !AppState.shared.isRecordingSelection else {
            endOptionExpandIfNeeded()
            return
        }
        guard hasExpandableSelection else {
            endOptionExpandIfNeeded()
            return
        }

        let optionHeld = NSEvent.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .contains(.option)

        guard optionHeld else {
            endOptionExpandIfNeeded()
            return
        }

        let state = AppState.shared

        if !isOptionExpanding {
            // Begin a new expand gesture from the current selection size.
            isOptionExpanding = true
            optionExpandOrigin = cursor
            if let s = state.dragStart, let c = state.dragCurrent {
                let width = abs(c.x - s.x)
                let height = abs(c.y - s.y)
                expandBaseHalfWidth = max(expandMinHalfWidth, width / 2)
                expandBaseHalfHeight = max(expandMinHalfHeight, height / 2)
            } else {
                expandBaseHalfWidth = expandMinHalfWidth
                expandBaseHalfHeight = expandMinHalfHeight
            }
            // Rays stay faded while a selection is active.
            hideSnapChrome()
        }

        let dx = cursor.x - optionExpandOrigin.x
        let dy = cursor.y - optionExpandOrigin.y
        // AppKit: +Y is up. Moving right/up grows; left/down shrinks (clamped).
        let half = SymmetricExpansion.halfSize(
            base: CGSize(width: expandBaseHalfWidth, height: expandBaseHalfHeight),
            delta: CGSize(width: dx, height: dy),
            minimum: CGSize(width: expandMinHalfWidth, height: expandMinHalfHeight)
        )
        let halfW = half.width
        let halfH = half.height

        let expanded = constrainedSelectionRect(
            CGRect(
                x: expandCenter.x - halfW,
                y: expandCenter.y - halfH,
                width: halfW * 2,
                height: halfH * 2
            ),
            anchoredAt: expandCenter
        )
        state.dragStart = expanded.origin
        state.dragCurrent = CGPoint(x: expanded.maxX, y: expanded.maxY)
        state.selectionOpacity = 1
        state.rememberMeasurementSelection(expanded)
        if isRestoredSelectionMode {
            overlayController.showSelectionInteraction(for: expanded, focus: false)
        }
    }

    private func constrainedSelectionPoint(_ point: CGPoint, start: CGPoint) -> CGPoint {
        guard !AppSettings.shared.allowMeasurementsAcrossDisplays,
              let frame = ScreenGeometry.screenExactly(containing: start)?.frame else {
            return point
        }
        return CGPoint(
            x: min(max(point.x, frame.minX), frame.maxX),
            y: min(max(point.y, frame.minY), frame.maxY)
        )
    }

    private func constrainedSelectionRect(
        _ rect: CGRect,
        anchoredAt anchor: CGPoint? = nil
    ) -> CGRect {
        let rect = rect.standardized
        guard !AppSettings.shared.allowMeasurementsAcrossDisplays else { return rect }
        let screen = anchor.flatMap(ScreenGeometry.screenExactly(containing:))
            ?? ScreenGeometry.screen(for: rect)
        guard let screen else { return rect }
        let constrained = rect.intersection(screen.frame)
        return constrained.isNull ? .zero : constrained
    }

    private func endOptionExpandIfNeeded() {
        guard isOptionExpanding else { return }
        isOptionExpanding = false
        // Selection still owns the chrome — leave rays faded.
    }

    // MARK: - Selection size pill

    /// Global frame of the selection size pill, matching `OverlayView` layout.
    private func selectionPillGlobalFrame() -> CGRect? {
        let state = AppState.shared
        // Status overrides still occupy the pill frame for right-click hit testing.
        guard !state.isDraggingSelection,
              let s = state.dragStart,
              let c = state.dragCurrent else { return nil }

        let selection = CGRect(
            x: min(s.x, c.x),
            y: min(s.y, c.y),
            width: abs(c.x - s.x),
            height: abs(c.y - s.y)
        )
        guard selection.width >= 3, selection.height >= 3 else { return nil }

        let screen = ScreenGeometry.screen(for: selection)
        let scale = screen?.backingScaleFactor ?? 2
        let clamp = screen?.frame
        return MeasurementPillLayout.selectionPillFrame(
            selection: selection,
            scale: scale,
            clampTo: clamp,
            committed: true
        )
    }

    private func selectionPillContains(_ point: CGPoint) -> Bool {
        selectionPillGlobalFrame()?.contains(point) == true
    }

    private func liveMeasurementPillContains(_ point: CGPoint) -> Bool {
        let state = AppState.shared
        guard state.snapChromeOpacity * state.transientChromeOpacity > 0.001,
              let frame = state.overlayFrame,
              let bounds = frame.bounds,
              let screen = ScreenGeometry.screenExactly(containing: frame.cursorGlobal) else {
            return false
        }
        let text = state.visibleRayAxes.dimensionLabel(
            width: bounds.pixelWidth,
            height: bounds.pixelHeight
        )
        return MeasurementPillLayout.measurementPillFrame(
            for: text,
            near: CGPoint(x: frame.cursorGlobal.x + 14, y: frame.cursorGlobal.y + 14),
            clampTo: screen.frame
        ).contains(point)
    }

    private func heldMeasurementID(at point: CGPoint) -> UUID? {
        let state = AppState.shared
        guard state.persistentChromeOpacity > 0.001,
              let screen = ScreenGeometry.screenExactly(containing: point) else { return nil }
        return state.heldMeasurements.reversed().first(where: { measurement in
            MeasurementChromeRenderer.heldMeasurementIsVisible(
                measurement,
                on: screen.frame,
                allowAcrossDisplays: AppSettings.shared.allowMeasurementsAcrossDisplays
            ) && MeasurementChromeRenderer.heldMeasurementPillFrame(
                measurement,
                clampTo: screen.frame,
                freezeProgress: measurement.isFrozen ? 1 : 0
            ).insetBy(dx: -3, dy: -3).contains(point)
        })?.id
    }

    private func selectionOverlayContains(_ point: CGPoint) -> Bool {
        currentSelectionRect()?.insetBy(dx: -1, dy: -1).contains(point) == true
    }

    private func activateApplicationForMeasurement() {
        focusRestoration = ApplicationFocusRestoration.capture()
        SnapApplicationActivation.activateForTransientUI()
    }

    func activateForHeldMeasurementInteraction() {
        guard !NSApp.isActive else { return }
        focusRestoration = ApplicationFocusRestoration.capture()
        SnapApplicationActivation.activateForTransientUI()
    }

    @discardableResult
    private func takeFocusRestoration() -> ApplicationFocusRestoration? {
        let focusRestoration = focusRestoration
        self.focusRestoration = nil
        return focusRestoration
    }

    private func restorePreviouslyActiveApplication() {
        takeFocusRestoration()?.restore()
    }

    /// Reveal only once ray geometry exists so a delayed first detection cannot
    /// finish the opacity animation invisibly and then pop in at full strength.
    private func revealSnapChrome() {
        let state = AppState.shared
        guard state.overlayFrame?.bounds != nil else {
            isSnapChromeRevealPending = true
            forceRefreshRequested = true
            return
        }
        isSnapChromeRevealPending = false
        animateSnapChrome(to: 1)
    }

    private func hideSnapChrome() {
        isSnapChromeRevealPending = false
        animateSnapChrome(to: 0)
    }

    /// Fade live rays out with the existing curve and back in with its exact
    /// time reverse, keeping both directions visually balanced.
    private func animateSnapChrome(to target: CGFloat) {
        let initial = AppState.shared.snapChromeOpacity
        guard abs(initial - target) > 0.001 else {
            AppState.shared.snapChromeOpacity = target
            snapChromeAnimation = nil
            return
        }
        snapChromeAnimation = ScalarDisplayAnimation(
            source: initial,
            destination: target,
            startedAt: CACurrentMediaTime(),
            duration: MotionSpec.chromeFade,
            curve: target > initial ? .easeIn : .easeOut
        )
        overlayRenderRequested = true
    }

    private func animateRayCaps(to target: CGFloat) {
        let state = AppState.shared
        RayCapMotion.retarget(
            &rayCapAnimation,
            visibility: &state.rayCapVisibility,
            to: target
        )
        overlayRenderRequested = true
    }

    private func animateHeldRayCaps(from original: HeldMeasurement, to updated: HeldMeasurement) {
        let state = AppState.shared
        let id = updated.id
        var visibility = state.heldRayCapVisibility[id] ?? (original.drawsRayCaps ? 1 : 0)
        RayCapMotion.retarget(
            &heldRayCapAnimations[id],
            visibility: &visibility,
            to: updated.drawsRayCaps ? 1 : 0
        )
        state.heldRayCapVisibility[id] = heldRayCapAnimations[id] == nil ? nil : visibility
        if !isLiveMeasurementActive, heldRayCapAnimations[id] != nil {
            overlayController.startDisplayLink { [weak self] timestamp in
                self?.displayTick(timestamp: timestamp)
            }
        }
        overlayRenderRequested = true
    }

    private func animateTransientChrome(to target: CGFloat, completion: (() -> Void)? = nil) {
        let initial = AppState.shared.transientChromeOpacity
        transientChromeAnimationCompletion = nil
        guard abs(initial - target) > 0.001 else {
            AppState.shared.transientChromeOpacity = target
            transientChromeAnimation = nil
            completion?()
            return
        }
        transientChromeAnimationCompletion = completion
        transientChromeAnimation = ScalarDisplayAnimation(
            source: initial,
            destination: target,
            startedAt: CACurrentMediaTime(),
            duration: MotionSpec.chromeFade,
            curve: .easeOut
        )
        overlayRenderRequested = true
    }

    private func animatePersistentChrome(to target: CGFloat, completion: (() -> Void)? = nil) {
        let initial = AppState.shared.persistentChromeOpacity
        persistentChromeAnimationCompletion = nil
        guard abs(initial - target) > 0.001 else {
            AppState.shared.persistentChromeOpacity = target
            persistentChromeAnimation = nil
            completion?()
            return
        }
        persistentChromeAnimationCompletion = completion
        persistentChromeAnimation = ScalarDisplayAnimation(
            source: initial,
            destination: target,
            startedAt: CACurrentMediaTime(),
            duration: MotionSpec.chromeFade,
            curve: .easeOut
        )
        overlayRenderRequested = true
    }

    /// Advance every active visual transition from the same display timestamp.
    /// This keeps coordinate and opacity changes atomic and aligned to ProMotion.
    private func updateAnimations(at timestamp: CFTimeInterval) -> Bool {
        let state = AppState.shared
        var changed = false

        if let animation = selectionRectAnimation {
            let sample = animation.sample(at: timestamp)
            state.dragStart = sample.rect.origin
            state.dragCurrent = CGPoint(x: sample.rect.maxX, y: sample.rect.maxY)
            changed = true
            if sample.finished {
                selectionRectAnimation = nil
                hideSnapChrome()
                state.rememberMeasurementSelection(animation.destination)
                commitExpandableSelection(animation.destination)
                enterPostSelectionMode()
            }
        }

        if let animation = selectionFadeAnimation {
            let sample = animation.sample(at: timestamp)
            state.selectionOpacity = sample.value
            changed = true
            if sample.finished {
                selectionFadeAnimation = nil
                state.dragStart = nil
                state.dragCurrent = nil
                state.selectionOpacity = 1
                clearExpandableSelection()
                revealSnapChrome()
            }
        }

        if let animation = retiringSelectionAnimation {
            let sample = animation.sample(at: timestamp)
            state.retiringSelectionOpacity = sample.value
            changed = true
            if sample.finished {
                retiringSelectionAnimation = nil
                state.retiringSelectionStart = nil
                state.retiringSelectionCurrent = nil
                state.retiringSelectionOpacity = 0
            }
        }

        if let animation = snapChromeAnimation {
            let sample = animation.sample(at: timestamp)
            state.snapChromeOpacity = sample.value
            changed = true
            if sample.finished {
                snapChromeAnimation = nil
                state.snapChromeOpacity = animation.destination
            }
        }

        changed = RayCapMotion.advance(
            &rayCapAnimation,
            visibility: &state.rayCapVisibility,
            at: timestamp
        ) || changed

        let hadHeldCapAnimations = !heldRayCapAnimations.isEmpty
        for id in Array(heldRayCapAnimations.keys) {
            guard state.heldMeasurements.contains(where: { $0.id == id })
                    || state.retiringHeldMeasurements.contains(where: { $0.id == id }) else {
                heldRayCapAnimations[id] = nil
                state.heldRayCapVisibility[id] = nil
                changed = true
                continue
            }
            var visibility = state.heldRayCapVisibility[id] ?? 0
            changed = RayCapMotion.advance(
                &heldRayCapAnimations[id],
                visibility: &visibility,
                at: timestamp
            ) || changed
            state.heldRayCapVisibility[id] = heldRayCapAnimations[id] == nil ? nil : visibility
        }

        if let animation = horizontalRayAnimation {
            let sample = animation.sample(at: timestamp)
            state.horizontalRayVisibility = sample.value
            changed = true
            if sample.finished {
                horizontalRayAnimation = nil
                state.horizontalRayVisibility = animation.destination
            }
        }

        if let animation = verticalRayAnimation {
            let sample = animation.sample(at: timestamp)
            state.verticalRayVisibility = sample.value
            changed = true
            if sample.finished {
                verticalRayAnimation = nil
                state.verticalRayVisibility = animation.destination
            }
        }

        if let animation = transientChromeAnimation {
            let sample = animation.sample(at: timestamp)
            state.transientChromeOpacity = sample.value
            changed = true
            if sample.finished {
                transientChromeAnimation = nil
                state.transientChromeOpacity = animation.destination
                let completion = transientChromeAnimationCompletion
                transientChromeAnimationCompletion = nil
                completion?()
            }
        }

        if let animation = persistentChromeAnimation {
            let sample = animation.sample(at: timestamp)
            state.persistentChromeOpacity = sample.value
            changed = true
            if sample.finished {
                persistentChromeAnimation = nil
                state.persistentChromeOpacity = animation.destination
                let completion = persistentChromeAnimationCompletion
                persistentChromeAnimationCompletion = nil
                completion?()
            }
        }

        let hadHeldFreezeAnimations = !heldFreezeAnimations.isEmpty
        for (id, animation) in heldFreezeAnimations {
            let sample = animation.sample(timestamp)
            changed = true
            if sample.finished {
                heldFreezeAnimations[id] = nil
                state.heldFreezeVisibility[id] = nil
            } else {
                state.heldFreezeVisibility[id] = sample.value
            }
        }
        if hadHeldFreezeAnimations, heldFreezeAnimations.isEmpty {
            stopDisplayLinkIfSuspendedAndIdle()
        }

        var completedHeldMeasurementIDs: [UUID] = []
        for (id, animation) in heldMeasurementRemovalAnimations {
            guard state.retiringHeldMeasurements.contains(where: { $0.id == id }) else {
                completedHeldMeasurementIDs.append(id)
                continue
            }
            let sample = animation.sample(at: timestamp)
            state.setRetiringHeldMeasurementOpacity(sample.value, for: id)
            changed = true
            if sample.finished {
                completedHeldMeasurementIDs.append(id)
            }
        }
        for id in completedHeldMeasurementIDs {
            heldMeasurementRemovalAnimations[id] = nil
            state.finishRetiringHeldMeasurement(id: id)
        }
        if !completedHeldMeasurementIDs.isEmpty {
            measurementEditStateDidChange()
            stopDisplayLinkIfSuspendedAndIdle()
        }
        if hadHeldCapAnimations, heldRayCapAnimations.isEmpty {
            stopDisplayLinkIfSuspendedAndIdle()
        }

        return changed
    }

    // MARK: - Stationary hysteresis

    private func resetStability() {
        lastPublishedBounds = nil
        candidateBounds = nil
        candidateHits = 0
        stationaryFlipLogBudget = 0
    }

    /// While the cursor is still, only accept a new box after it repeats, so a
    /// single contaminated capture cannot flip the UI every cache refresh.
    private func stabilize(
        _ incoming: MeasurementBounds?,
        cursor: CGPoint,
        cursorMoved: Bool
    ) -> MeasurementBounds? {
        guard let incoming else {
            lastPublishedBounds = nil
            candidateBounds = nil
            candidateHits = 0
            return nil
        }

        if cursorMoved {
            lastPublishedBounds = incoming
            candidateBounds = nil
            candidateHits = 0
            return incoming
        }

        guard let published = lastPublishedBounds else {
            lastPublishedBounds = incoming
            return incoming
        }

        if Self.sameEdges(published, incoming) {
            candidateBounds = nil
            candidateHits = 0
            return published
        }

        // Different while idle — require confirmation across frames.
        if let candidate = candidateBounds, Self.sameEdges(candidate, incoming) {
            candidateHits += 1
        } else {
            candidateBounds = incoming
            candidateHits = 1
            if stationaryFlipLogBudget < 20 {
                stationaryFlipLogBudget += 1
                SnapLog.warning(.measure, 
                    "stationary edge jump #\(self.stationaryFlipLogBudget) cursor=\(SnapLog.p(cursor)) was \(SnapLog.bounds(published)) now \(SnapLog.bounds(incoming)) — holding until confirmed"
                )
            }
        }

        if candidateHits >= stationaryConfirmFrames {
            SnapLog.info(.measure, 
                "stationary edge accepted after \(self.candidateHits) frames → \(SnapLog.bounds(incoming))"
            )
            lastPublishedBounds = incoming
            candidateBounds = nil
            candidateHits = 0
            return incoming
        }

        return published
    }

    private static func sameEdges(_ a: MeasurementBounds, _ b: MeasurementBounds) -> Bool {
        // 1px tolerance for rounding noise across captures.
        abs(a.pixelWidth - b.pixelWidth) <= 1
            && abs(a.pixelHeight - b.pixelHeight) <= 1
            && abs(a.rect.minX - b.rect.minX) <= 1
            && abs(a.rect.minY - b.rect.minY) <= 1
            && abs(a.rect.maxX - b.rect.maxX) <= 1
            && abs(a.rect.maxY - b.rect.maxY) <= 1
    }

    private func publishExcludedWindows() {
        let ids = CaptureExclusionRegistry.shared.windowNumbers
        let previousCaptureConfiguration = captureConfigurationTask
        captureConfigurationTask = Task {
            if let previousCaptureConfiguration {
                await previousCaptureConfiguration.value
            }
            await ScreenCaptureService.shared.setExcludedWindowNumbers(ids)
        }
        SnapLog.debug(.overlay, "overlay windowNumbers=\(ids.sorted().map(String.init).joined(separator: ","))")
    }

}

#if DEBUG
extension MeasurementSession {
    /// Exercises suspended-session input through asynchronous publication using
    /// synthetic pixels, without opening overlays, capturing the desktop, or
    /// installing input monitors.
    func runHeldMeasurementEditRegression() async throws {
        func require(_ condition: Bool, _ message: String) throws {
            guard condition else {
                throw NSError(domain: "HeldMeasurementEditRegression", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
        func checkHeldCapAnimation(id: UUID) throws {
            guard let animation = heldRayCapAnimations[id] else {
                try require(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                            "placed caps skipped their animation")
                return
            }
            _ = updateAnimations(at: animation.startedAt + animation.duration / 2)
            let progress = AppState.shared.heldRayCapVisibility[id] ?? -1
            try require(progress > 0 && progress < 1, "placed caps did not animate in suspended mode")
            _ = updateAnimations(at: animation.startedAt + animation.duration + 0.001)
            try require(heldRayCapAnimations[id] == nil && AppState.shared.heldRayCapVisibility[id] == nil,
                        "completed cap animation did not settle to its committed state")
            try require(!hasActiveDisplayAnimation, "completed cap animation kept the display clock active")
        }
        let display = CGRect(x: 0, y: 0, width: 120, height: 100)
        let context = CGContext(
            data: nil, width: 120, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(display)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 10, y: 10, width: 100, height: 80))
        context.setFillColor(gray: 0.95, alpha: 1)
        context.fill(CGRect(x: 30, y: 30, width: 60, height: 40))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 40, y: 54, width: 2, height: 2))
        let buffer = PixelBuffer(cgImage: context.makeImage()!, scale: 1, globalOrigin: .zero,
                                 displayBounds: display, displayID: 42)!
        heldMeasurementTestBuffer = buffer
        isRunning = true
        isLiveMeasurementActive = false
        let state = AppState.shared
        state.isMeasuring = true
        let frame = EdgeDetector.measure(atGlobal: CGPoint(x: 47, y: 50), in: buffer, guides: [],
                                         tolerance: .continuous(10), includeRayCaps: true)
        let original = HeldMeasurement.pinned(from: frame, visibleAxes: .both, tolerance: .continuous(10))!
        state.heldMeasurements = [original]
        let hover = CGPoint(x: original.pillOrigin.x + 8, y: original.pillOrigin.y + 8)
        // No modifier events or prior scroll/activation: poll the first press,
        // just as a background, nonactivating pill must do. A tap toggles the
        // caps as Option is let go.
        pollHeldOptionFlags([], at: hover)
        pollHeldOptionFlags(.option, at: hover)
        try require(state.heldMeasurements[0].drawsRayCaps, "Option press toggled before release")
        pollHeldOptionFlags([], at: hover)
        await heldMeasurementEditTasks[original.id]?.value
        try require(!state.heldMeasurements[0].drawsRayCaps, "first Option tap was ignored")
        try checkHeldCapAnimation(id: original.id)
        let uncapped = state.heldMeasurements[0]
        // Rapid input must keep accumulating while capture/detection is pending.
        for _ in 0..<3 { adjustHeldMeasurementTolerance(id: original.id, by: 30) }
        await heldMeasurementEditTasks[original.id]?.value
        let updated = state.heldMeasurements[0]
        try require(updated.tolerance == .continuous(100), "tolerance did not publish")
        try require(updated.label != uncapped.label, "rays did not move")
        handleHeldMeasurementOptionFlags(.option, allowsEditing: true, at: hover)
        handleHeldMeasurementOptionFlags([], allowsEditing: true, at: hover)
        await heldMeasurementEditTasks[original.id]?.value
        try require(state.heldMeasurements[0].drawsRayCaps, "Option did not enable caps")
        try checkHeldCapAnimation(id: original.id)
        // ⌥-click freezes it, and the Option release leaves the caps alone.
        handleHeldMeasurementOptionFlags(.option, allowsEditing: true, at: hover)
        toggleHeldMeasurementFrozen(id: original.id)
        handleHeldMeasurementOptionFlags([], allowsEditing: true, at: hover)
        await heldMeasurementEditTasks[original.id]?.value
        try require(state.heldMeasurements[0].isFrozen, "Option-click did not freeze")
        try require(state.heldMeasurements[0].drawsRayCaps, "Option-click release changed caps")
        try require(state.undoMeasurementEdit() && !state.heldMeasurements[0].isFrozen, "freezing did not undo")
        heldFreezeAnimations.removeAll()
        state.heldFreezeVisibility.removeAll()
        try require(HeldMeasurementSnapshot.shared.current.measurements == state.heldMeasurements,
                    "capture snapshot did not update")
        cancelHeldMeasurementEdits()
        heldOptionTimer?.invalidate()
        heldOptionTimer = nil
        isRunning = false
    }
}
#endif
