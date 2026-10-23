//
//  ColorPickerSession.swift
//  snap
//

import AppKit
import Carbon.HIToolbox
import QuartzCore

nonisolated struct ColorPickerCaptureWindow: Sendable {
    let windowNumber: Int
    let frame: CGRect
    let isIncludedInCaptures: Bool
}

nonisolated struct ColorPickerCaptureLease: Sendable {
    fileprivate let id: Int
    let showsSystemCursor: Bool
    let window: ColorPickerCaptureWindow?
    let displayID: CGDirectDisplayID?
}

@MainActor
final class ColorPickerSession: NSObject {
    static let shared = ColorPickerSession()

    private enum PendingFinish {
        case value(SampledColor?)
    }

    private static let refreshInterval: CFTimeInterval = 0.25
    private static let zoomScrollThreshold: CGFloat = 36

    private var windows: [ColorPickerOverlayWindow] = []
    private var magnifierWindow: ColorMagnifierWindow?
    private var continuation: CheckedContinuation<SampledColor?, Never>?
    private var startupTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private var displayLink: CADisplayLink?
    private var displayLinkDisplayID: CGDirectDisplayID?
    private var escapeMonitor: Any?
    private var mouseMoveMonitor: Any?
    private var modifierMonitor: Any?
    private var isObservingApplication = false
    private var isInteractiveReady = false
    private var generation = 0
    private var refreshRequestID = 0
    private var currentTarget: DisplayCaptureTarget?
    private var currentBuffer: PixelBuffer?
    private var sampledBufferID: ObjectIdentifier?
    private var sampledPixelX: Int?
    private var sampledPixelY: Int?
    private var lastRefreshStarted = -CFTimeInterval.infinity
    private var zoom = ColorPickerZoom.defaultValue
    private var precisionCursor = ColorPickerPrecisionCursor()
    private var displayedSample: ColorPickerPixelSample?
    private var displayedPoint: CGPoint?
    private var zoomScrollAccumulator: CGFloat = 0
    private var zoomScrollResetTask: Task<Void, Never>?
    private var cursorIsHidden = false
    private var cursorBeforeHiding: NSCursor?
    private var recordingCursorSuppressionRequested = false
    private var nextCaptureLeaseID = 0
    private var captureLeaseIDs: Set<Int> = []
    private var pendingFinish: PendingFinish?

    private override init() {
        super.init()
    }

    var isMagnifierVisible: Bool {
        cursorIsHidden
            && magnifierWindow?.isVisible == true
            && (magnifierWindow?.alphaValue ?? 0) > 0
    }

    var suppressesSystemCursorInRecordings: Bool {
        recordingCursorSuppressionRequested
    }

    var captureWindow: ColorPickerCaptureWindow? {
        guard isMagnifierVisible,
              let magnifierWindow else { return nil }
        return ColorPickerCaptureWindow(
            windowNumber: magnifierWindow.windowNumber,
            frame: magnifierWindow.frame,
            isIncludedInCaptures: magnifierWindow.isIncludedInCaptures
        )
    }

    func beginCaptureLease() -> ColorPickerCaptureLease {
        nextCaptureLeaseID &+= 1
        let pickerWindow = continuation == nil ? nil : captureWindow
        let displayID = pickerWindow.flatMap {
            ScreenGeometry.screen(for: $0.frame)?.displayID
        } ?? DisplayCaptureTarget.exactlyContaining(NSEvent.mouseLocation)?.displayID
        let lease = ColorPickerCaptureLease(
            id: nextCaptureLeaseID,
            showsSystemCursor: pickerWindow == nil,
            window: pickerWindow,
            displayID: displayID
        )
        captureLeaseIDs.insert(lease.id)
        if pickerWindow != nil {
            cancelRefresh()
        }
        return lease
    }

    func endCaptureLease(_ lease: ColorPickerCaptureLease) {
        guard captureLeaseIDs.remove(lease.id) != nil,
              captureLeaseIDs.isEmpty else { return }
        if case let .value(color)? = pendingFinish {
            pendingFinish = nil
            finish(with: color)
        }
    }

    func selectColor(requestStartedAt: TimeInterval) async -> SampledColor? {
        cancel()
        generation &+= 1
        let currentGeneration = generation
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            startupTask = Task { @MainActor [weak self] in
                await self?.start(
                    generation: currentGeneration,
                    requestStartedAt: requestStartedAt
                )
            }
        }
    }

    func cancel() {
        guard continuation != nil
                || startupTask != nil
                || !windows.isEmpty
                || magnifierWindow != nil else { return }
        generation &+= 1
        finish(with: nil)
    }

    fileprivate func selectCurrentColor() {
        guard let displayedSample, let displayedPoint else {
            NSSound.beep()
            return
        }
        if precisionCursor.location != nil {
            _ = reconcilePrecisionCursor(to: displayedPoint)
        }
        finish(with: displayedSample.sampledColor)
    }

    fileprivate func cancelFromView() {
        cancel()
    }

    private func start(generation: Int, requestStartedAt: TimeInterval) async {
        guard !Task.isCancelled,
              self.generation == generation,
              continuation != nil else { return }
        zoom = AppSettings.shared.defaultColorPickerZoom
        let sessionEnteredAt = ProcessInfo.processInfo.systemUptime
        logStartupStage(
            "session-enter",
            generation: generation,
            requestStartedAt: requestStartedAt,
            stepStartedAt: sessionEnteredAt
        )
        let initialLeaseWaitStartedAt = ProcessInfo.processInfo.systemUptime
        guard await waitForCaptureLeases(generation: generation) else { return }
        logStartupStage(
            "initial-leases-ready",
            generation: generation,
            requestStartedAt: requestStartedAt,
            stepStartedAt: initialLeaseWaitStartedAt
        )
        let presentationStartedAt = ProcessInfo.processInfo.systemUptime
        present()
        logStartupStage(
            "windows-presented",
            generation: generation,
            requestStartedAt: requestStartedAt,
            stepStartedAt: presentationStartedAt,
            details: "overlays=\(windows.count)"
        )
        guard !windows.isEmpty else {
            finish(with: nil)
            return
        }

        if magnifierWindow?.isIncludedInCaptures == false {
            let exclusionStartedAt = ProcessInfo.processInfo.systemUptime
            let exclusionsReady = await RegionRecorder.shared.synchronizeCaptureExclusions(
                requiredWindowNumber: magnifierWindow?.windowNumber
            )
            guard !Task.isCancelled,
                  self.generation == generation,
                  continuation != nil else { return }
            logStartupStage(
                "recording-exclusion-ready",
                generation: generation,
                requestStartedAt: requestStartedAt,
                stepStartedAt: exclusionStartedAt,
                details: "success=\(exclusionsReady)"
            )
            guard exclusionsReady else {
                SnapLog.error(
                    .capture,
                    "color picker cancelled because its recording exclusion could not be applied"
                )
                finish(with: nil)
                return
            }
        }

        let targetDisplayID = DisplayCaptureTarget.exactlyContaining(
            NSEvent.mouseLocation
        )?.displayID
        let filterIsCached: Bool
        if let targetDisplayID {
            filterIsCached = await ScreenCaptureService.shared.hasColorPickerFilter(
                for: targetDisplayID
            )
        } else {
            filterIsCached = false
        }
        guard !Task.isCancelled,
              self.generation == generation,
              continuation != nil else { return }

        // A new process-exclusion filter needs one compositor turn to observe
        // the picker windows. Cached application filters already cover them.
        let windowServerWaitStartedAt = ProcessInfo.processInfo.systemUptime
        if !filterIsCached {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(16))
        }
        guard !Task.isCancelled,
              self.generation == generation,
              continuation != nil else { return }
        logStartupStage(
            "window-server-ready",
            generation: generation,
            requestStartedAt: requestStartedAt,
            stepStartedAt: windowServerWaitStartedAt,
            details: "filter=\(filterIsCached ? "cached" : "new")"
        )

        let initialCaptureStartedAt = ProcessInfo.processInfo.systemUptime
        guard let initialCapture = await captureCurrentBuffer(
            generation: generation,
            refreshFilter: false,
            diagnosticStage: "initial"
        ) else {
            guard !Task.isCancelled,
                  self.generation == generation,
                  continuation != nil else { return }
            SnapLog.error(.capture, "color picker could not capture an initial display frame")
            finish(with: nil)
            return
        }
        logStartupStage(
            "initial-frame-ready",
            generation: generation,
            requestStartedAt: requestStartedAt,
            stepStartedAt: initialCaptureStartedAt
        )

        let finalLeaseWaitStartedAt = ProcessInfo.processInfo.systemUptime
        guard await waitForCaptureLeases(generation: generation) else { return }
        logStartupStage(
            "final-leases-ready",
            generation: generation,
            requestStartedAt: requestStartedAt,
            stepStartedAt: finalLeaseWaitStartedAt
        )
        RegionRecorder.shared.beginPointerTransition()
        recordingCursorSuppressionRequested = true
        var startedDisplayID: CGDirectDisplayID?
        var reusableInitialCapture: (target: DisplayCaptureTarget, buffer: PixelBuffer)? = initialCapture
        var validationAttempt = 0
        while startedDisplayID == nil {
            validationAttempt += 1
            guard await waitForCaptureLeases(generation: generation) else { return }
            let cursorSuppressionStartedAt = ProcessInfo.processInfo.systemUptime
            let cursorReady = await RegionRecorder.shared
                .synchronizeSystemCursorCaptureEnabled(false)
            guard !Task.isCancelled,
                  self.generation == generation,
                  continuation != nil else { return }
            logStartupStage(
                "cursor-suppression-ready",
                generation: generation,
                requestStartedAt: requestStartedAt,
                stepStartedAt: cursorSuppressionStartedAt,
                details: "attempt=\(validationAttempt) success=\(cursorReady)"
            )
            guard cursorReady else {
                SnapLog.error(
                    .capture,
                    "color picker cancelled because the recording cursor could not be hidden"
                )
                finish(with: nil)
                return
            }
            guard captureLeaseIDs.isEmpty else { continue }
            let validationCaptureStartedAt = ProcessInfo.processInfo.systemUptime
            let frame: (target: DisplayCaptureTarget, buffer: PixelBuffer)
            let frameSource: String
            if !RegionRecorder.shared.hasActiveCaptureStream,
               let initialFrame = reusableInitialCapture {
                frame = initialFrame
                frameSource = "initial"
            } else {
                guard let capturedFrame = await captureCurrentBuffer(
                    generation: generation,
                    refreshFilter: false,
                    diagnosticStage: "validation-\(validationAttempt)"
                ) else {
                    guard !Task.isCancelled,
                          self.generation == generation,
                          continuation != nil else { return }
                    SnapLog.error(.capture, "color picker could not refresh its display frame")
                    finish(with: nil)
                    return
                }
                frame = capturedFrame
                frameSource = "captured"
            }
            reusableInitialCapture = nil
            let (target, buffer) = frame
            logStartupStage(
                "validation-frame-ready",
                generation: generation,
                requestStartedAt: requestStartedAt,
                stepStartedAt: validationCaptureStartedAt,
                details: "attempt=\(validationAttempt) source=\(frameSource)"
            )
            guard captureLeaseIDs.isEmpty else { continue }

            currentTarget = target
            currentBuffer = buffer
            let cursor = NSEvent.mouseLocation
            guard updateMagnifier(at: cursor, target: target) else { continue }
            lastRefreshStarted = ProcessInfo.processInfo.systemUptime
            beginPrecisionCursorIfNeeded(at: cursor)
            isInteractiveReady = true
            startDisplayLink(containing: cursor)
            startedDisplayID = target.displayID
            logStartupStage(
                "first-visible-sample",
                generation: generation,
                requestStartedAt: requestStartedAt,
                stepStartedAt: validationCaptureStartedAt,
                details: "display=\(target.displayID)"
            )
        }
        startupTask = nil
        RegionRecorder.shared.endPointerTransition()
        let displayLabel = startedDisplayID.map(String.init) ?? "?"
        let startedAt = ProcessInfo.processInfo.systemUptime
        SnapLog.info(
            .capture,
            "custom color picker started display=\(displayLabel) "
                + "total=\(SnapLog.ms(startedAt - requestStartedAt))"
        )
    }

    private func captureCurrentBuffer(
        generation: Int,
        refreshFilter: Bool,
        diagnosticStage: String? = nil
    ) async -> (target: DisplayCaptureTarget, buffer: PixelBuffer)? {
        var target = DisplayCaptureTarget.exactlyContaining(NSEvent.mouseLocation)
        var needsFilterRefresh = refreshFilter
        for attempt in 0..<4 {
            guard let requestedTarget = target else { break }
            let cursor = NSEvent.mouseLocation
            makeKeyWindow(containing: cursor)
            let buffer = await ScreenCaptureService.shared.colorPickerBuffer(
                for: requestedTarget,
                centeredAt: cursor,
                refreshFilter: needsFilterRefresh,
                diagnosticStage: diagnosticStage.map { "\($0)-attempt-\(attempt + 1)" }
            )
            guard !Task.isCancelled,
                  self.generation == generation,
                  continuation != nil else { return nil }

            let latestTarget = DisplayCaptureTarget.exactlyContaining(NSEvent.mouseLocation)
            if latestTarget?.displayID == requestedTarget.displayID,
               let buffer {
                return (requestedTarget, buffer)
            }
            target = latestTarget
            needsFilterRefresh = true
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                return nil
            }
        }
        return nil
    }

    private func logStartupStage(
        _ stage: String,
        generation: Int,
        requestStartedAt: TimeInterval,
        stepStartedAt: TimeInterval,
        details: String = ""
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let details = details.isEmpty ? "" : " \(details)"
        SnapLog.info(
            .capture,
            "color picker startup generation=\(generation) stage=\(stage) "
                + "step=\(SnapLog.ms(now - stepStartedAt)) "
                + "total=\(SnapLog.ms(now - requestStartedAt))\(details)"
        )
    }

    private func waitForCaptureLeases(generation: Int) async -> Bool {
        guard !Task.isCancelled,
              self.generation == generation,
              continuation != nil else { return false }
        while !captureLeaseIDs.isEmpty {
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                return false
            }
            guard !Task.isCancelled,
                  self.generation == generation,
                  continuation != nil else { return false }
        }
        return true
    }

    private func present() {
        SnapApplicationActivation.activateForTransientUI()
        for screen in NSScreen.screens {
            let window = ColorPickerOverlayWindow(screen: screen, owner: self)
            windows.append(window)
            window.orderFrontRegardless()
        }
        guard !windows.isEmpty else { return }

        magnifierWindow = ColorMagnifierWindow(
            isIncludedInCaptures: AppSettings.shared.includeColorPickerLoupeInCaptures,
            zoom: zoom
        )
        // Publish the zero-alpha window before a live recording confirms that
        // its protected-window filter contains this exact window ID.
        magnifierWindow?.orderFrontRegardless()
        makeKeyWindow(containing: NSEvent.mouseLocation)
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else { return event }
            self?.cancel()
            return nil
        }
        mouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) {
            [weak self] event in
            self?.handlePrecisionMouseMoved(event)
            return event
        }
        modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
            [weak self] event in
            self?.handlePrecisionModifierChange(event)
            return event
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: NSApp
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenConfigurationDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        isObservingApplication = true
    }

    private func startDisplayLink(containing point: CGPoint) {
        guard let sourceWindow = windows.first(where: {
            $0.captureScreen.frame.contains(point)
        }) ?? windows.first else { return }
        let displayID = sourceWindow.captureScreen.displayID
        guard displayLink == nil || displayLinkDisplayID != displayID else { return }
        displayLink?.invalidate()
        let link = sourceWindow.pickerView.displayLink(
            target: self,
            selector: #selector(displayLinkDidFire(_:))
        )
        DisplayLinkSetup.install(link)
        displayLink = link
        displayLinkDisplayID = displayID
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        let physicalCursor = NSEvent.mouseLocation
        guard captureLeaseIDs.isEmpty, pendingFinish == nil else {
            reassertHiddenCursor(at: physicalCursor)
            return
        }
        let cursor = precisionAdjustedCursor(from: physicalCursor)
        reassertHiddenCursor(at: cursor)
        guard let target = DisplayCaptureTarget.exactlyContaining(cursor) else { return }

        guard target.displayID == currentTarget?.displayID else {
            currentTarget = target
            currentBuffer = nil
            clearDisplayedSample()
            cancelRefresh()
            if cursorIsHidden {
                magnifierWindow?.showEmpty(centeredAt: cursor)
            }
            makeKeyWindow(containing: cursor)
            startDisplayLink(containing: cursor)
            requestRefresh(for: target, centeredAt: cursor, refreshFilter: true)
            return
        }

        guard updateMagnifier(at: cursor, target: target) else {
            requestRefresh(for: target, centeredAt: cursor, refreshFilter: false)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastRefreshStarted >= Self.refreshInterval {
            requestRefresh(for: target, centeredAt: cursor, refreshFilter: false)
        }
    }

    @discardableResult
    private func updateMagnifier(at point: CGPoint, target: DisplayCaptureTarget) -> Bool {
        guard let currentBuffer,
              currentBuffer.displayID == target.displayID,
              let center = currentBuffer.pixelPoint(fromGlobal: point),
              containsSampleNeighborhood(
                  center,
                  buffer: currentBuffer,
                  displayFrame: target.frame
               ) else {
            clearDisplayedSample()
            if cursorIsHidden {
                magnifierWindow?.showEmpty(centeredAt: point)
            } else {
                magnifierWindow?.hideMagnifier()
            }
            return false
        }

        let bufferID = ObjectIdentifier(currentBuffer)
        let needsNewSample = sampledBufferID != bufferID
            || sampledPixelX != center.x
            || sampledPixelY != center.y
        var sample: ColorPickerPixelSample?
        if needsNewSample {
            guard let updatedSample = ColorPickerPixelSample(
                buffer: currentBuffer,
                centerX: center.x,
                centerY: center.y,
                diameter: sampleDiameter
            ) else {
                clearDisplayedSample()
                if cursorIsHidden {
                    magnifierWindow?.showEmpty(centeredAt: point)
                } else {
                    magnifierWindow?.hideMagnifier()
                }
                return false
            }
            sampledBufferID = bufferID
            sampledPixelX = center.x
            sampledPixelY = center.y
            sample = updatedSample
        }

        if let sample {
            displayedSample = sample
        }
        displayedPoint = point
        magnifierWindow?.show(sample: sample, centeredAt: point)
        setCursorHidden(true)
        return true
    }

    private func containsSampleNeighborhood(
        _ center: (x: Int, y: Int),
        buffer: PixelBuffer,
        displayFrame: CGRect
    ) -> Bool {
        let radius = sampleDiameter / 2
        let bounds = buffer.displayBounds
        if bounds.minX > displayFrame.minX, center.x - radius < 0 { return false }
        if bounds.maxX < displayFrame.maxX, center.x + radius >= buffer.width { return false }
        if bounds.maxY < displayFrame.maxY, center.y - radius < 0 { return false }
        if bounds.minY > displayFrame.minY, center.y + radius >= buffer.height { return false }
        return true
    }

    private var sampleDiameter: Int {
        zoom.sampleDiameter(covering: ColorMagnifierWindow.glassDiameter)
    }

    private var optionIsHeld: Bool {
        NSEvent.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .contains(.option)
    }

    private func pickerPoint(fallback: CGPoint) -> CGPoint {
        precisionCursor.location ?? fallback
    }

    private func precisionAdjustedCursor(from physicalCursor: CGPoint) -> CGPoint {
        if !optionIsHeld {
            guard precisionCursor.location != nil else { return physicalCursor }
            return reconcilePrecisionCursor() ?? physicalCursor
        }
        beginPrecisionCursorIfNeeded(at: physicalCursor)
        return precisionCursor.location ?? physicalCursor
    }

    private func beginPrecisionCursorIfNeeded(at physicalCursor: CGPoint) {
        guard optionIsHeld, precisionCursor.location == nil else { return }
        let screenFrame = ScreenGeometry.screen(containing: physicalCursor)?.frame
            ?? CGRect(origin: physicalCursor, size: .zero)
        precisionCursor.begin(at: physicalCursor, screenFrame: screenFrame)
    }

    private func handlePrecisionMouseMoved(_ event: NSEvent) {
        guard isInteractiveReady,
              continuation != nil,
              captureLeaseIDs.isEmpty,
              pendingFinish == nil,
              event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .contains(.option) else { return }

        let delta = CGPoint(x: event.deltaX, y: -event.deltaY)
        guard delta != .zero else { return }
        if precisionCursor.location == nil {
            let physicalCursor = NSEvent.mouseLocation
            let screenFrame = ScreenGeometry.screen(containing: physicalCursor)?.frame
                ?? CGRect(origin: physicalCursor, size: .zero)
            precisionCursor.begin(at: physicalCursor, screenFrame: screenFrame)
            return
        }
        precisionCursor.move(by: delta, movementScale: zoom.precisionMovementScale)
    }

    private func handlePrecisionModifierChange(_ event: NSEvent) {
        guard isInteractiveReady,
              continuation != nil,
              captureLeaseIDs.isEmpty,
              pendingFinish == nil else { return }
        let optionHeld = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .contains(.option)
        if optionHeld {
            beginPrecisionCursorIfNeeded(at: NSEvent.mouseLocation)
        } else if precisionCursor.location != nil {
            _ = reconcilePrecisionCursor()
        }
    }

    private func reconcilePrecisionCursor(to point: CGPoint? = nil) -> CGPoint? {
        guard let location = point ?? precisionCursor.location else { return nil }
        defer { precisionCursor.reset() }
        guard ScreenGeometry.screenExactly(containing: location) != nil else { return nil }

        let primaryScreenTop = NSScreen.screens.first?.frame.maxY
            ?? NSScreen.main?.frame.maxY
            ?? 0
        let quartzLocation = CGPoint(x: location.x, y: primaryScreenTop - location.y)
        guard CGWarpMouseCursorPosition(quartzLocation) == .success else { return nil }
        let associationResult = CGAssociateMouseAndMouseCursorPosition(1)
        if associationResult != .success {
            SnapLog.warning(
                .capture,
                "color picker could not reassociate precision cursor code=\(associationResult.rawValue)"
            )
        }
        return location
    }

    fileprivate func adjustZoom(with event: NSEvent) {
        guard continuation != nil,
              captureLeaseIDs.isEmpty,
              pendingFinish == nil else { return }

        if event.phase.contains(.began) {
            zoomScrollAccumulator = 0
        }

        let rawY = event.scrollingDeltaY
        guard abs(rawY) > abs(event.scrollingDeltaX), abs(rawY) > 0 else { return }

        if !event.hasPreciseScrollingDeltas {
            zoomScrollResetTask?.cancel()
            zoomScrollResetTask = nil
            zoomScrollAccumulator = 0
            adjustZoom(by: rawY < 0 ? 1 : -1)
            return
        }

        scheduleZoomScrollReset()
        zoomScrollAccumulator += rawY
        let stepCount = Int(abs(zoomScrollAccumulator) / Self.zoomScrollThreshold)
        guard stepCount > 0 else { return }

        let zoomDirection = zoomScrollAccumulator < 0 ? 1 : -1
        let consumedDelta = CGFloat(stepCount) * Self.zoomScrollThreshold
        zoomScrollAccumulator += zoomScrollAccumulator < 0 ? consumedDelta : -consumedDelta
        adjustZoom(by: zoomDirection * stepCount)
    }

    private func adjustZoom(by steps: Int) {
        let nextZoom = zoom.adjusted(by: steps)
        guard nextZoom != zoom else { return }
        zoom = nextZoom
        magnifierWindow?.setZoom(nextZoom)
        resetSampleCache()

        let cursor = pickerPoint(fallback: NSEvent.mouseLocation)
        guard let target = DisplayCaptureTarget.exactlyContaining(cursor),
              target.displayID == currentTarget?.displayID else { return }
        if !updateMagnifier(at: cursor, target: target) {
            requestRefresh(for: target, centeredAt: cursor, refreshFilter: false)
        }
        SnapLog.debug(.capture, "color picker zoom changed to \(nextZoom.displayName)")
    }

    private func scheduleZoomScrollReset() {
        zoomScrollResetTask?.cancel()
        zoomScrollResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.zoomScrollResetTask = nil
            self.zoomScrollAccumulator = 0
        }
    }

    private func requestRefresh(
        for target: DisplayCaptureTarget,
        centeredAt point: CGPoint,
        refreshFilter: Bool
    ) {
        guard refreshTask == nil else { return }
        lastRefreshStarted = ProcessInfo.processInfo.systemUptime
        let currentGeneration = generation
        refreshRequestID &+= 1
        let requestID = refreshRequestID
        refreshTask = Task { @MainActor [weak self] in
            let buffer = await ScreenCaptureService.shared.colorPickerBuffer(
                for: target,
                centeredAt: point,
                refreshFilter: refreshFilter
            )
            guard let self else { return }
            guard self.refreshRequestID == requestID else { return }
            self.refreshTask = nil
            guard self.generation == currentGeneration,
                  self.continuation != nil,
                  self.captureLeaseIDs.isEmpty,
                  self.pendingFinish == nil,
                  self.currentTarget?.displayID == target.displayID,
                  let buffer else { return }
            self.currentBuffer = buffer
            let cursor = self.pickerPoint(fallback: NSEvent.mouseLocation)
            if !self.updateMagnifier(at: cursor, target: target) {
                self.requestRefresh(
                    for: target,
                    centeredAt: cursor,
                    refreshFilter: false
                )
            }
        }
    }

    private func cancelRefresh() {
        refreshRequestID &+= 1
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func resetSampleCache() {
        sampledBufferID = nil
        sampledPixelX = nil
        sampledPixelY = nil
    }

    private func clearDisplayedSample() {
        displayedSample = nil
        displayedPoint = nil
        resetSampleCache()
    }

    private func makeKeyWindow(containing point: CGPoint) {
        guard let window = windows.first(where: { $0.captureScreen.frame.contains(point) })
                ?? windows.first else { return }
        window.makeKey()
        window.makeFirstResponder(window.pickerView)
    }

    private func reassertHiddenCursor(at point: CGPoint) {
        guard cursorIsHidden else { return }
        let cursorView = windows.first(where: { $0.captureScreen.frame.contains(point) })?
            .pickerView ?? windows.first?.pickerView
        cursorView?.reassertHiddenCursor()
    }

    private func setCursorHidden(_ hidden: Bool) {
        guard cursorIsHidden != hidden else { return }
        cursorIsHidden = hidden
        if hidden {
            cursorBeforeHiding = NSCursor.current
            windows.forEach { $0.pickerView.setCursorHidden(true) }
            NSCursor.hide()
        } else {
            windows.forEach { $0.pickerView.setCursorHidden(false) }
            cursorBeforeHiding?.set()
            cursorBeforeHiding = nil
            NSCursor.unhide()
        }
    }

    @objc private func applicationDidResignActive() {
        SnapLog.info(.capture, "custom color picker cancelled after app deactivation")
        cancel()
    }

    @objc private func screenConfigurationDidChange() {
        SnapLog.info(.capture, "custom color picker cancelled after display change")
        cancel()
    }

    private func finish(with color: SampledColor?) {
        guard continuation != nil else { return }
        if !captureLeaseIDs.isEmpty {
            if pendingFinish == nil {
                pendingFinish = .value(color)
                stopInteractiveUpdates()
            }
            return
        }
        guard finishTask == nil else { return }
        stopInteractiveUpdates()
        RegionRecorder.shared.beginPointerTransition()

        guard recordingCursorSuppressionRequested,
              RegionRecorder.shared.hasActiveCaptureStream else {
            completeFinish(with: color)
            return
        }
        finishTask = Task { @MainActor [weak self] in
            var restored = false
            if RegionRecorder.shared.isRecording {
                for _ in 0..<2 where !restored {
                    restored = await RegionRecorder.shared
                        .synchronizeSystemCursorCaptureEnabled(true)
                }
            }
            if !restored {
                if RegionRecorder.shared.isRecording {
                    await RegionRecorder.shared.stopCaptureAfterPointerTransitionFailure()
                } else {
                    await RegionRecorder.shared.waitForCaptureStreamToStop()
                }
            }
            guard let self else { return }
            self.completeFinish(with: color)
        }
    }

    private func stopInteractiveUpdates() {
        startupTask?.cancel()
        startupTask = nil
        cancelRefresh()
        displayLink?.invalidate()
        displayLink = nil
        displayLinkDisplayID = nil
        _ = reconcilePrecisionCursor()
        isInteractiveReady = false
        zoomScrollResetTask?.cancel()
        zoomScrollResetTask = nil
        zoomScrollAccumulator = 0
        windows.forEach { $0.ignoresMouseEvents = true }
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
        if let mouseMoveMonitor {
            NSEvent.removeMonitor(mouseMoveMonitor)
            self.mouseMoveMonitor = nil
        }
        if let modifierMonitor {
            NSEvent.removeMonitor(modifierMonitor)
            self.modifierMonitor = nil
        }
        if isObservingApplication {
            NotificationCenter.default.removeObserver(
                self,
                name: NSApplication.didResignActiveNotification,
                object: NSApp
            )
            NotificationCenter.default.removeObserver(
                self,
                name: NSApplication.didChangeScreenParametersNotification,
                object: nil
            )
            isObservingApplication = false
        }
    }

    private func completeFinish(with color: SampledColor?) {
        guard captureLeaseIDs.isEmpty else {
            pendingFinish = .value(color)
            finishTask = nil
            return
        }
        finishTask = nil
        let pendingContinuation = continuation
        continuation = nil
        pendingFinish = nil
        captureLeaseIDs.removeAll()
        recordingCursorSuppressionRequested = false
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        magnifierWindow?.orderOut(nil)
        magnifierWindow = nil
        RegionRecorder.shared.setSystemCursorCaptureEnabled(true)
        currentTarget = nil
        currentBuffer = nil
        clearDisplayedSample()
        setCursorHidden(false)
        RegionRecorder.shared.endPointerTransition()
        pendingContinuation?.resume(returning: color)
    }
}

private final class ColorPickerOverlayWindow: NSWindow {
    let captureScreen: NSScreen
    let pickerView: ColorPickerOverlayView

    init(screen: NSScreen, owner: ColorPickerSession) {
        captureScreen = screen
        pickerView = ColorPickerOverlayView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            owner: owner
        )
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        setFrame(screen.frame, display: true)
        acceptsMouseMovedEvents = true
        pickerView.autoresizingMask = [.width, .height]
        contentView = pickerView
        var policy = OverlayWindowPolicy.interactive
        policy.ignoresCycle = true
        policy.sharingType = .readOnly
        WindowConfiguration.apply(policy, to: self)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class ColorPickerOverlayView: NSView {
    private static let hiddenCursor = NSCursor(
        image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true },
        hotSpot: .zero
    )

    private weak var owner: ColorPickerSession?
    private var hidesCursor = false

    init(frame frameRect: NSRect, owner: ColorPickerSession) {
        self.owner = owner
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        owner?.selectCurrentColor()
    }

    override func rightMouseDown(with event: NSEvent) {
        owner?.cancelFromView()
    }

    override func scrollWheel(with event: NSEvent) {
        owner?.adjustZoom(with: event)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if hidesCursor {
            addCursorRect(bounds, cursor: Self.hiddenCursor)
        }
    }

    func setCursorHidden(_ hidden: Bool) {
        guard hidesCursor != hidden else { return }
        hidesCursor = hidden
        window?.invalidateCursorRects(for: self)
        if hidden {
            reassertHiddenCursor()
        }
    }

    func reassertHiddenCursor() {
        guard hidesCursor else { return }
        Self.hiddenCursor.set()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            owner?.cancelFromView()
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class ColorMagnifierWindow: NSPanel {
    fileprivate static let glassDiameter: CGFloat = 150
    private static let shadowMargin: CGFloat = 12
    private static let windowDiameter = glassDiameter + shadowMargin * 2

    private let pixelsView: MagnifiedPixelsView
    let isIncludedInCaptures: Bool

    init(isIncludedInCaptures: Bool, zoom: ColorPickerZoom) {
        self.isIncludedInCaptures = isIncludedInCaptures
        pixelsView = MagnifiedPixelsView(
            frame: CGRect(
                x: 0,
                y: 0,
                width: Self.glassDiameter,
                height: Self.glassDiameter
            )
        )
        pixelsView.zoom = zoom
        let frame = CGRect(
            x: 0,
            y: 0,
            width: Self.windowDiameter,
            height: Self.windowDiameter
        )
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        let container = NSView(frame: frame)
        container.wantsLayer = true
        let glassFrame = CGRect(
            x: Self.shadowMargin,
            y: Self.shadowMargin,
            width: Self.glassDiameter,
            height: Self.glassDiameter
        )
        let glassView = NSGlassEffectView(frame: glassFrame)
        glassView.style = .clear
        glassView.cornerRadius = Self.glassDiameter / 2
        glassView.tintColor = nil
        pixelsView.frame = glassView.bounds
        pixelsView.autoresizingMask = [.width, .height]
        glassView.contentView = pixelsView
        PillChrome.configureShadow(glassView, opacity: 0.24)
        container.addSubview(glassView)
        contentView = container

        var policy = OverlayWindowPolicy.passive
        // Keep the window enumerable so protected filters can exclude it by ID;
        // NSWindow.SharingType.none is not a ScreenCaptureKit guarantee.
        policy.sharingType = .readOnly
        let captureRole: CaptureExclusionRegistry.WindowRole? = isIncludedInCaptures
            ? nil
            : .protected
        WindowConfiguration.apply(policy, to: self, captureRole: captureRole)
        alphaValue = 0
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// AppKit keeps a window's top below the screen's top edge; the glass
    /// stays centred on the cursor right up to the menu bar instead.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    func show(sample: ColorPickerPixelSample?, centeredAt point: CGPoint) {
        if let sample {
            pixelsView.sample = sample
        }
        let origin = CGPoint(
            x: point.x - Self.windowDiameter / 2,
            y: point.y - Self.windowDiameter / 2
        )
        if frame.origin != origin {
            setFrameOrigin(origin)
        }
        if alphaValue != 1 {
            alphaValue = 1
        }
        if !isVisible {
            orderFrontRegardless()
        }
    }

    func showEmpty(centeredAt point: CGPoint) {
        pixelsView.sample = nil
        show(sample: nil, centeredAt: point)
    }

    func setZoom(_ zoom: ColorPickerZoom) {
        pixelsView.zoom = zoom
    }

    func hideMagnifier() {
        if alphaValue != 0 {
            alphaValue = 0
        }
    }
}

private final class MagnifiedPixelsView: NSView {
    var zoom = ColorPickerZoom.defaultValue {
        didSet { needsDisplay = true }
    }

    var sample: ColorPickerPixelSample? {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let sample else { return }

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: bounds).addClip()
        let cellWidth = zoom.magnification
        let cellHeight = zoom.magnification
        let gridWidth = CGFloat(sample.diameter) * cellWidth
        let gridHeight = CGFloat(sample.diameter) * cellHeight
        let gridOrigin = CGPoint(
            x: bounds.midX - gridWidth / 2,
            y: bounds.midY - gridHeight / 2
        )
        for row in 0..<sample.diameter {
            for column in 0..<sample.diameter {
                guard let pixel = sample.pixel(column: column, row: row) else { continue }
                NSColor(
                    srgbRed: CGFloat(pixel.x) / 255,
                    green: CGFloat(pixel.y) / 255,
                    blue: CGFloat(pixel.z) / 255,
                    alpha: 1
                ).setFill()
                CGRect(
                    x: gridOrigin.x + CGFloat(column) * cellWidth,
                    y: gridOrigin.y + CGFloat(sample.diameter - row - 1) * cellHeight,
                    width: cellWidth,
                    height: cellHeight
                ).fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let center = sample.diameter / 2
        let target = CGRect(
            x: gridOrigin.x + CGFloat(center) * cellWidth,
            y: gridOrigin.y + CGFloat(center) * cellHeight,
            width: cellWidth,
            height: cellHeight
        ).insetBy(dx: -0.5, dy: -0.5)
        let outline = NSBezierPath(rect: target)
        NSColor.black.withAlphaComponent(0.8).setStroke()
        outline.lineWidth = 3
        outline.stroke()
        NSColor.white.withAlphaComponent(0.8).setStroke()
        outline.lineWidth = 1
        outline.stroke()
    }
}
