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

    @Published var guides: [Guide] = []
    @Published var heldMeasurements: [HeldMeasurement] = [] {
        didSet {
            // Keep the recorder-visible snapshot in sync so video frames
            // composited off the main actor match the on-screen chrome.
            HeldMeasurementSnapshot.shared.updateFromCurrentState()
        }
    }
    @Published private(set) var lastMeasurementSelection: CGRect?

    // MARK: - Live overlay data

    var overlayFrame: OverlayFrame?
    var measurementTolerance: MeasurementTolerance = .defaultLevel
    /// When non-nil, the live size pill shows continuous-scrub feedback
    /// (`Tolerance: N`) instead of dimensions.
    var toleranceScrubDisplayValue: Int?
    /// Option temporarily restores the original thin-ray detection and hides
    /// the perpendicular endpoint caps.
    var showsRayCaps = true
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

    private func resetMeasurementState() {
        overlayFrame = nil
        measurementTolerance = AppSettings.shared.initialMeasurementTolerance
        toleranceScrubDisplayValue = nil
        showsRayCaps = true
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
        guides.append(Guide(orientation: orientation, position: position, displayID: displayID))
        MeasurementSession.shared.requestOverlayRender()
        showToast(orientation == .horizontal ? "Horizontal guide added" : "Vertical guide added")
    }

    func clearGuides() {
        guides.removeAll()
        MeasurementSession.shared.requestOverlayRender()
        showToast("Guides cleared")
    }

    func removeNearestGuide(to point: CGPoint, maxDistance: CGFloat = 12) {
        guard let index = guides.enumerated().min(by: { a, b in
            distance(from: point, to: a.element) < distance(from: point, to: b.element)
        })?.offset else { return }
        let g = guides[index]
        if distance(from: point, to: g) <= maxDistance {
            guides.remove(at: index)
            MeasurementSession.shared.requestOverlayRender()
            showToast("Guide removed")
        }
    }

    func holdHorizontalDistance() {
        guard let frame = overlayFrame, let bounds = frame.bounds else { return }
        let y = frame.cursorGlobal.y
        let x1 = bounds.rect.minX
        let x2 = bounds.rect.maxX
        let px = bounds.pixelWidth
        let held = HeldMeasurement(
            kind: .horizontal(y: y, x1: x1, x2: x2),
            label: "\(px) px"
        )
        heldMeasurements.append(held)
        MeasurementSession.shared.requestOverlayRender()
        showToast("Horizontal distance held")
    }

    func holdVerticalDistance() {
        guard let frame = overlayFrame, let bounds = frame.bounds else { return }
        let x = frame.cursorGlobal.x
        let y1 = bounds.rect.minY
        let y2 = bounds.rect.maxY
        let px = bounds.pixelHeight
        let held = HeldMeasurement(
            kind: .vertical(x: x, y1: y1, y2: y2),
            label: "\(px) px"
        )
        heldMeasurements.append(held)
        MeasurementSession.shared.requestOverlayRender()
        showToast("Vertical distance held")
    }

    func holdCurrentBox() {
        guard let bounds = overlayFrame?.bounds ?? overlayFrame?.objectBox else { return }
        heldMeasurements.append(HeldMeasurement(kind: .box(bounds), label: bounds.dimensionString))
        MeasurementSession.shared.requestOverlayRender()
        showToast("Measurement held")
    }

    func pinSnapMeasurement(_ frame: OverlayFrame) {
        guard let bounds = frame.bounds else { return }
        heldMeasurements.append(
            HeldMeasurement(
                kind: .pinnedSnap(
                    cursor: frame.cursorGlobal,
                    bounds: bounds,
                    drawsRayCaps: frame.includesRayCaps
                ),
                label: bounds.dimensionString
            )
        )
        MeasurementSession.shared.requestOverlayRender()
    }

    func clearHeldMeasurements() {
        heldMeasurements.removeAll()
        MeasurementSession.shared.requestOverlayRender()
        showToast("Held measurements cleared")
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

    private func distance(from point: CGPoint, to guide: Guide) -> CGFloat {
        switch guide.orientation {
        case .horizontal: return abs(point.y - guide.position)
        case .vertical: return abs(point.x - guide.position)
        }
    }

}
