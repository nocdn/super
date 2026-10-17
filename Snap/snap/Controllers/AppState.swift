//
//  AppState.swift
//  snap
//
//  Central observable state for the menu-bar measurement tool.
//

import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import IOKit.hidsystem

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    // MARK: - Session

    @Published var isMeasuring = false
    @Published private(set) var isShowingRestoredSelection = false
    @Published var hasScreenPermission = false
    /// Trusted Accessibility client (needed for Screenshot Page content bounds).
    @Published var hasAccessibilityPermission = false
    /// Input Monitoring (needed to see ⌘V / paste in other apps).
    @Published var hasInputMonitoringPermission = false
    /// TCC Input Monitoring at process start. If this is false and IM later
    /// becomes granted, Snap must relaunch so global key monitors see the grant.
    let launchedWithInputMonitoringPermission: Bool
    var toastMessage: String?
    var showContextMenu = false
    var contextMenuLocation: CGPoint = .zero

    // MARK: - Guides & held measurements

    @Published var guides: [Guide] = [] {
        didSet {
            // Keep capture-time video compositing in lockstep with the guides
            // visible in the measurement overlay.
            HeldMeasurementSnapshot.shared.updateFromCurrentState()
        }
    }
    @Published var heldMeasurements: [HeldMeasurement] = [] {
        didSet {
            // Keep the recorder-visible snapshot in sync so video frames
            // composited off the main actor match the on-screen chrome.
            HeldMeasurementSnapshot.shared.updateFromCurrentState()
            // Live ones are watched on the displays they're on.
            HeldMeasurementTracker.shared.measurementsDidChange()
        }
    }
    private(set) var retiringHeldMeasurements: [HeldMeasurement] = []
    private(set) var retiringHeldMeasurementOpacities: [UUID: CGFloat] = [:]
    @Published private(set) var lastMeasurementSelection: CGRect?
    @Published private(set) var lastAreaCapture: LastAreaCapture?

    // MARK: - Live overlay data

    var overlayFrame: OverlayFrame?
    var measurementTolerance: MeasurementTolerance = .defaultLevel
    /// When non-nil, the live size pill shows continuous-scrub feedback
    /// (`Tolerance: N`) instead of dimensions.
    var toleranceScrubDisplayValue: Int?
    var heldMeasurementToleranceFeedback: [UUID: String] = [:]
    /// Overrides the committed cap state only while placed T-caps animate.
    var heldRayCapVisibility: [UUID: CGFloat] = [:]
    /// Overrides a frozen measurement's pause mark only while it animates.
    var heldFreezeVisibility: [UUID: CGFloat] = [:]
    /// Option temporarily restores the original thin-ray detection and hides
    /// the perpendicular endpoint caps.
    var showsRayCaps = true
    var visibleRayAxes: MeasurementRayAxes = .both
    var horizontalRayVisibility: CGFloat = 1
    var verticalRayVisibility: CGFloat = 1
    /// Display-linked visual progress for the live endpoint caps. Detector mode
    /// still follows `showsRayCaps` immediately.
    var rayCapVisibility: CGFloat = 1
    var isDraggingSelection = false
    var dragStart: CGPoint?
    var dragCurrent: CGPoint?
    var selectionVisualStyle: SelectionVisualStyle = .measurement
    var selectionOpacity: CGFloat = 1
    /// First-stage Escape fade shared by live rays and selection chrome.
    var transientChromeOpacity: CGFloat = 1
    /// Live snap rays / T-caps / live size pill. Every appearance fades in from hidden.
    var snapChromeOpacity: CGFloat = 0
    /// Guides and held measurements left behind after live measuring is dismissed.
    var persistentChromeOpacity: CGFloat = 1
    /// Previous selection fading out when a new drag begins.
    var retiringSelectionStart: CGPoint?
    var retiringSelectionCurrent: CGPoint?
    var retiringSelectionOpacity: CGFloat = 0

    /// True while a selection-region recording is in progress.
    var isRecordingSelection: Bool {
        MeasurementSession.shared.isRecordingSelection
    }
    var isSelectionRecordingPaused: Bool {
        MeasurementSession.shared.isSelectionRecordingPaused
    }
    var hasActiveMeasurementUI: Bool {
        isMeasuring || isShowingRestoredSelection
    }
    /// True while a full-display screen recording is in progress.
    @Published var isRecordingScreen = false
    /// Temporary selection-pill label (e.g. "Copied") instead of size / actions.
    var selectionPillLabelOverride: String?

    private var toastGeneration = 0
    private var selectionPillLabelTask: Task<Void, Never>?
    private struct MeasurementEditSnapshot: Equatable {
        let guides: [Guide]
        let heldMeasurements: [HeldMeasurement]
    }
    private var measurementEditHistory = MeasurementEditHistory<MeasurementEditSnapshot>()

    private init() {
        // Remove guide data written by older builds. Measurement state is now
        // deliberately session-only.
        UserDefaults.standard.removeObject(forKey: "snap.guides")
        // Seed TCC flags before launch Tasks / becomeActive run. Otherwise the
        // first refresh looks like a fresh Input Monitoring grant and relaunches
        // in a loop.
        hasScreenPermission = CGPreflightScreenCaptureAccess()
        hasAccessibilityPermission = AXIsProcessTrusted()
        let inputMonitoringGranted =
            IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        hasInputMonitoringPermission = inputMonitoringGranted
        launchedWithInputMonitoringPermission = inputMonitoringGranted
    }

    // MARK: - Actions

    func toggleMeasuring() {
        if isMeasuring {
            stopMeasuring()
        } else {
            startMeasuring()
        }
    }

    func startMeasuring() {
        guard !isMeasuring else { return }
        if isShowingRestoredSelection {
            stopMeasuring()
        }
        resetMeasurementState()
        isMeasuring = true
        MeasurementSession.shared.start()
    }

    func stopMeasuring() {
        guard hasActiveMeasurementUI else { return }
        isMeasuring = false
        isShowingRestoredSelection = false
        MeasurementSession.shared.stop()
        resetMeasurementState()
    }

    func restoreLastMeasurement() {
        guard let selection = lastMeasurementSelection else {
            NSSound.beep()
            return
        }
        guard !isShowingRestoredSelection else { return }
        presentSelection(selection)
    }

    /// Places an exact region into the shared post-selection workflow. Both
    /// restored measurements and the drag-to-record shortcut use this entry
    /// point so recording controls and delivery behavior cannot diverge.
    func presentSelection(
        _ selection: CGRect,
        visualStyle: SelectionVisualStyle = .measurement
    ) {
        ScreenshotPreviewController.shared.dismissIfPresented()
        if hasActiveMeasurementUI {
            stopMeasuring()
        }
        resetMeasurementState()
        selectionVisualStyle = visualStyle
        isShowingRestoredSelection = true
        MeasurementSession.shared.start(restoredSelection: selection)
    }

    func enterPostSelection() {
        isMeasuring = false
        isShowingRestoredSelection = true
    }

    func rememberMeasurementSelection(_ selection: CGRect) {
        let selection = selection.standardized
        guard selection.width >= 3, selection.height >= 3 else { return }
        if lastMeasurementSelection != selection {
            lastMeasurementSelection = selection
        }
    }

    func rememberAreaCapture(_ capture: LastAreaCapture) {
        if lastAreaCapture != capture {
            lastAreaCapture = capture
        }
    }

    func clearLastAreaCapture() {
        lastAreaCapture = nil
    }

    private func resetMeasurementState() {
        overlayFrame = nil
        measurementTolerance = AppSettings.shared.initialMeasurementTolerance
        toleranceScrubDisplayValue = nil
        heldMeasurementToleranceFeedback.removeAll()
        heldRayCapVisibility.removeAll()
        heldFreezeVisibility.removeAll()
        showsRayCaps = true
        visibleRayAxes = .both
        horizontalRayVisibility = 1
        verticalRayVisibility = 1
        rayCapVisibility = 1
        isDraggingSelection = false
        dragStart = nil
        dragCurrent = nil
        selectionVisualStyle = .measurement
        selectionOpacity = 1
        transientChromeOpacity = 1
        snapChromeOpacity = 0
        persistentChromeOpacity = 1
        retiringSelectionStart = nil
        retiringSelectionCurrent = nil
        retiringSelectionOpacity = 0
        selectionPillLabelTask?.cancel()
        selectionPillLabelTask = nil
        selectionPillLabelOverride = nil
        showContextMenu = false
        contextMenuLocation = .zero
        guides.removeAll()
        heldMeasurements.removeAll()
        retiringHeldMeasurements.removeAll()
        retiringHeldMeasurementOpacities.removeAll()
        measurementEditHistory.reset()
        toastGeneration += 1
        toastMessage = nil
    }

    /// Show a short status string on the selection size pill, then restore size.
    func showSelectionPillMessage(_ text: String, duration: TimeInterval = 0.75) {
        selectionPillLabelTask?.cancel()
        selectionPillLabelOverride = text
        MeasurementSession.shared.requestOverlayRender()
        selectionPillLabelTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.selectionPillLabelOverride = nil
            self.selectionPillLabelTask = nil
            MeasurementSession.shared.requestOverlayRender()
        }
    }

    func addGuide(orientation: GuideOrientation, at point: CGPoint, displayID: CGDirectDisplayID) {
        let position = orientation == .horizontal ? point.y : point.x
        applyMeasurementEdit {
            guides.append(Guide(orientation: orientation, position: position, displayID: displayID))
        }
    }

    func clearGuides() {
        if applyMeasurementEdit({ guides.removeAll() }) {
            showToast("Guides cleared")
        }
    }

    func holdHorizontalDistance() {
        guard let frame = overlayFrame, let bounds = frame.bounds else { return }
        let y = frame.cursorGlobal.y
        let x1 = bounds.rect.minX
        let x2 = bounds.rect.maxX
        let px = bounds.pixelWidth
        let held = HeldMeasurement(
            kind: .horizontal(y: y, x1: x1, x2: x2, drawsCaps: showsRayCaps && frame.includesRayCaps),
            label: "\(px) px",
            tolerance: measurementTolerance,
            detectionOrigin: frame.cursorGlobal
        )
        applyMeasurementEdit { heldMeasurements.append(held) }
        showToast("Horizontal distance held")
    }

    func holdVerticalDistance() {
        guard let frame = overlayFrame, let bounds = frame.bounds else { return }
        let x = frame.cursorGlobal.x
        let y1 = bounds.rect.minY
        let y2 = bounds.rect.maxY
        let px = bounds.pixelHeight
        let held = HeldMeasurement(
            kind: .vertical(x: x, y1: y1, y2: y2, drawsCaps: showsRayCaps && frame.includesRayCaps),
            label: "\(px) px",
            tolerance: measurementTolerance,
            detectionOrigin: frame.cursorGlobal
        )
        applyMeasurementEdit { heldMeasurements.append(held) }
        showToast("Vertical distance held")
    }

    func holdCurrentBox() {
        guard let bounds = overlayFrame?.bounds ?? overlayFrame?.objectBox else { return }
        applyMeasurementEdit {
            heldMeasurements.append(
                HeldMeasurement(kind: .box(bounds), label: bounds.dimensionString, tolerance: measurementTolerance)
            )
        }
        showToast("Measurement held")
    }

    func pinSnapMeasurement(
        _ frame: OverlayFrame,
        visibleAxes: MeasurementRayAxes,
        tolerance: MeasurementTolerance
    ) {
        guard let held = HeldMeasurement.pinned(
            from: frame,
            visibleAxes: visibleAxes,
            tolerance: tolerance
        ) else { return }
        applyMeasurementEdit { heldMeasurements.append(held) }
    }

    func replaceHeldMeasurement(_ original: HeldMeasurement, with updated: HeldMeasurement) {
        guard original.id == updated.id,
              let index = heldMeasurements.firstIndex(of: original) else { return }
        applyMeasurementEdit { heldMeasurements[index] = updated }
    }

    /// ⌥-click on a placed measurement's pill: it stops following what's
    /// under it (or starts again). Undoable, as other edits are.
    func toggleHeldMeasurementFrozen(id: UUID) {
        guard let index = heldMeasurements.firstIndex(where: { $0.id == id }) else { return }
        applyMeasurementEdit { heldMeasurements[index].isFrozen.toggle() }
        SnapLog.notice(.measure, "held measurement frozen=\(heldMeasurements[index].isFrozen) id=\(id)")
    }

    /// A live measurement following what's under it: not an edit, so it
    /// isn't undone (undo goes back over what the user did).
    func applyLiveHeldMeasurement(_ updated: HeldMeasurement) {
        guard let index = heldMeasurements.firstIndex(where: { $0.id == updated.id }),
              heldMeasurements[index] != updated else { return }
        heldMeasurements[index] = updated
        MeasurementSession.shared.requestOverlayRender()
    }

    func clearHeldMeasurements() {
        if applyMeasurementEdit({ heldMeasurements.removeAll() }) {
            showToast("Held measurements cleared")
        }
    }

    func removeHeldMeasurement(id: UUID) {
        guard heldMeasurements.contains(where: { $0.id == id }) else {
            SnapLog.warning(.measure, "held pill remove missed id=\(id)")
            return
        }
        guard applyMeasurementEdit({
            heldMeasurements.removeAll(where: { $0.id == id })
        }) else { return }
        SnapLog.notice(.measure, "held measurement removed id=\(id)")
    }

    func beginRetiringHeldMeasurement(_ measurement: HeldMeasurement) -> Bool {
        guard !retiringHeldMeasurements.contains(where: { $0.id == measurement.id }) else {
            return false
        }
        retiringHeldMeasurements.append(measurement)
        retiringHeldMeasurementOpacities[measurement.id] = 1
        return true
    }

    func setRetiringHeldMeasurementOpacity(_ opacity: CGFloat, for id: UUID) {
        guard retiringHeldMeasurementOpacities[id] != nil else { return }
        retiringHeldMeasurementOpacities[id] = min(1, max(0, opacity))
    }

    func finishRetiringHeldMeasurement(id: UUID) {
        retiringHeldMeasurements.removeAll(where: { $0.id == id })
        retiringHeldMeasurementOpacities[id] = nil
        MeasurementSession.shared.requestOverlayRender()
    }

    @discardableResult
    func undoMeasurementEdit() -> Bool {
        MeasurementSession.shared.cancelHeldMeasurementEdits()
        guard let previous = measurementEditHistory.undo(
            current: measurementEditSnapshot
        ) else { return false }
        restoreMeasurementEditSnapshot(previous)
        SnapLog.notice(.measure, "measurement edit undo")
        showToast("Undid measurement change")
        return true
    }

    @discardableResult
    func redoMeasurementEdit() -> Bool {
        MeasurementSession.shared.cancelHeldMeasurementEdits()
        guard let next = measurementEditHistory.redo(
            current: measurementEditSnapshot
        ) else { return false }
        restoreMeasurementEditSnapshot(next)
        SnapLog.notice(.measure, "measurement edit redo")
        showToast("Redid measurement change")
        return true
    }

    func showToast(_ message: String) {
        toastGeneration += 1
        let generation = toastGeneration
        toastMessage = message
        MeasurementSession.shared.requestOverlayRender()
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if toastGeneration == generation, toastMessage == message {
                toastMessage = nil
                MeasurementSession.shared.requestOverlayRender()
            }
        }
    }

    // MARK: - Helpers

    private var measurementEditSnapshot: MeasurementEditSnapshot {
        MeasurementEditSnapshot(
            guides: guides,
            heldMeasurements: heldMeasurements
        )
    }

    @discardableResult
    private func applyMeasurementEdit(_ edit: () -> Void) -> Bool {
        let previous = measurementEditSnapshot
        edit()
        guard measurementEditHistory.recordChange(
            from: previous,
            to: measurementEditSnapshot
        ) else { return false }
        // The session first, so animations an edit starts (a pause mark
        // springing in) are set up before the overlay draws it, rather
        // than its end state flashing up for a frame.
        MeasurementSession.shared.measurementEditStateDidChange()
        MeasurementSession.shared.requestOverlayRender()
        return true
    }

    private func restoreMeasurementEditSnapshot(_ snapshot: MeasurementEditSnapshot) {
        guides = snapshot.guides
        heldMeasurements = snapshot.heldMeasurements
        MeasurementSession.shared.measurementEditStateDidChange()
        MeasurementSession.shared.requestOverlayRender()
    }

}
