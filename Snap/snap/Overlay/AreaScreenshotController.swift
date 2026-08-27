//
//  AreaScreenshotController.swift
//  snap
//
//  Shared direct-manipulation region selector for screenshots, OCR, and recording.
//

import AppKit
import Carbon.HIToolbox
import CoreImage
import CoreGraphics
import QuartzCore

@MainActor
final class AreaScreenshotController: NSObject {
    static let shared = AreaScreenshotController()

    fileprivate enum SelectionPurpose {
        case screenshot
        case textRecognition
        case recording

        var color: NSColor {
            switch self {
            case .screenshot:
                return .white
            case .textRecognition:
                // Apple blue (#0A84FF), distinct from white screenshots and
                // Snap's pink/red measurement selection.
                return NSColor(
                    srgbRed: 10 / 255,
                    green: 132 / 255,
                    blue: 1,
                    alpha: 1
                )
            case .recording:
                return SelectionVisualStyle.recording.outlineColor
            }
        }

        var fillOpacity: CGFloat {
            switch self {
            case .screenshot:
                return ScreenshotFeedbackStyle.selectionDragOpacity
            case .textRecognition:
                return 0.14
            case .recording:
                return SelectionVisualStyle.recording.fillOpacity
            }
        }

        var borderOpacity: CGFloat {
            switch self {
            case .screenshot:
                return ScreenshotFeedbackStyle.selectionBorderOpacity
            case .textRecognition:
                return 0.33
            case .recording:
                return 1
            }
        }

        var showsDimensions: Bool {
            self == .recording
        }

        var logName: String {
            switch self {
            case .screenshot: return "screenshot"
            case .textRecognition: return "OCR"
            case .recording: return "recording"
            }
        }
    }

    struct Selection {
        let rect: CGRect
        let displayID: CGDirectDisplayID
        let preservesLineBreaks: Bool
        /// When true, recognized text is reduced to the sum of its real numbers.
        let sumsRecognizedNumbers: Bool
        let frozenImage: CGImage?
        /// Stable id for superseding in-flight OCR/QR recognition work.
        let id: Int
        fileprivate let purpose: SelectionPurpose
        fileprivate let focusRestoration: ApplicationFocusRestoration?
        let feedbackTrace: ScreenshotFeedbackTrace?

        @MainActor
        func restoreApplicationFocus() {
            focusRestoration?.restore()
        }
    }

    struct FrozenDisplay {
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let image: CGImage
    }

    private enum Phase {
        case idle
        case selecting(Int)
        case capturing(Int)

        var id: Int? {
            switch self {
            case .idle: return nil
            case let .selecting(id), let .capturing(id): return id
            }
        }
    }

    private var windows: [AreaSelectWindow] = []
    private var escapeMonitor: Any?
    private var isObservingResign = false
    private var continuation: CheckedContinuation<Selection?, Never>?
    private var phase = Phase.idle
    private var nextSelectionID = 0
    private var startPoint: CGPoint?
    private var currentPoint: CGPoint?
    private var activeScreen: NSScreen?
    private var activePurpose = SelectionPurpose.screenshot
    private var statusWindow: CursorStatusWindow?
    private var statusTask: Task<Void, Never>?
    private var frozenDisplays: [CGDirectDisplayID: FrozenDisplay] = [:]
    private var focusRestoration: ApplicationFocusRestoration?
    private var screenshotFeedbackTrace: ScreenshotFeedbackTrace?
    /// Selection id for the in-flight optimistic OCR pill (dismiss / failure).
    private var activeOCRSelectionID: Int?

    var hasActiveSelector: Bool {
        phase.id != nil || continuation != nil || !windows.isEmpty
    }

    private override init() {
        super.init()
    }

    /// Presents the selector and returns on mouse-up. Its flashed selection stays
    /// visible until `finishCapture(_:)` replaces it with the screenshot preview.
    func selectRegion(frozenDisplays: [FrozenDisplay] = []) async -> Selection? {
        await selectRegion(for: .screenshot, frozenDisplays: frozenDisplays)
    }

    /// Presents the blue, unsnapped OCR selector and returns its exact dragged
    /// region on mouse-up.
    func selectTextRegion() async -> Selection? {
        await selectRegion(for: .textRecognition, frozenDisplays: [])
    }

    /// Presents the purple, unsnapped recording selector. Its committed chrome
    /// remains visible until the shared recording overlay is ready underneath,
    /// producing a seamless purple handoff without exposing it to capture.
    func selectRecordingRegion() async -> Selection? {
        await selectRegion(for: .recording, frozenDisplays: [])
    }

    private func selectRegion(
        for purpose: SelectionPurpose,
        frozenDisplays: [FrozenDisplay]
    ) async -> Selection? {
        guard !ColorSamplerService.shared.isActive else {
            NSSound.beep()
            return nil
        }
        cancelCurrentSelection(logCancellation: false)
        self.frozenDisplays = frozenDisplays.reduce(into: [:]) { result, display in
            result[display.displayID] = display
        }
        nextSelectionID += 1
        let selectionID = nextSelectionID
        activePurpose = purpose
        focusRestoration = ApplicationFocusRestoration.capture()

        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            phase = .selecting(selectionID)
            present()
        }
    }

    func finishCapture(_ selection: Selection) {
        guard phase.id == selection.id,
              selection.purpose == .screenshot else { return }
        tearDown(resumingWith: nil)
    }

    func finishRecordingSelection(_ selection: Selection) {
        guard phase.id == selection.id,
              selection.purpose == .recording else { return }
        tearDown(resumingWith: nil)
    }

    // MARK: - Lifecycle

    private func present() {
        startPoint = nil
        currentPoint = nil
        activeScreen = nil

        SnapApplicationActivation.activateForTransientUI()

        for screen in NSScreen.screens {
            let window = AreaSelectWindow(
                screen: screen,
                owner: self,
                frozenImage: frozenDisplays[screen.displayID]?.image,
                selectionColor: activePurpose.color,
                selectionFillOpacity: activePurpose.fillOpacity,
                selectionBorderOpacity: activePurpose.borderOpacity,
                showsDimensions: activePurpose.showsDimensions
            )
            windows.append(window)
            window.orderFrontRegardless()
        }

        guard !windows.isEmpty else {
            cancelCurrentSelection(logCancellation: true)
            return
        }

        let mouse = NSEvent.mouseLocation
        let keyWindow = windows.first(where: { $0.frame.contains(mouse) }) ?? windows[0]
        keyWindow.makeKey()

        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else { return event }
            self?.cancelCurrentSelection(logCancellation: true)
            return nil
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: NSApp
        )
        isObservingResign = true

        SnapLog.info(.capture, "area selection started")
    }

    @objc private func applicationDidResignActive() {
        guard case .selecting = phase else { return }
        // The user chose another app; cancellation must not pull focus back.
        focusRestoration = nil
        cancelCurrentSelection(logCancellation: true)
    }

    private func cancelCurrentSelection(logCancellation: Bool) {
        guard phase.id != nil || continuation != nil || !windows.isEmpty else { return }
        tearDown(resumingWith: nil)
        if logCancellation {
            SnapLog.info(.capture, "area selection cancelled")
        }
    }

    private func tearDown(resumingWith result: Selection?) {
        phase = .idle
        statusTask?.cancel()
        statusTask = nil
        removeInteractionObservers()
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        statusWindow?.stopTracking()
        statusWindow?.orderOut(nil)
        statusWindow = nil
        activeOCRSelectionID = nil
        startPoint = nil
        currentPoint = nil
        activeScreen = nil
        activePurpose = .screenshot
        frozenDisplays.removeAll()
        screenshotFeedbackTrace = nil

        let pendingContinuation = continuation
        continuation = nil
        restoreApplicationFocus()
        pendingContinuation?.resume(returning: result)
    }

    private func restoreApplicationFocus() {
        let focusRestoration = focusRestoration
        self.focusRestoration = nil
        focusRestoration?.restore()
    }

    private func removeInteractionObservers() {
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
        if isObservingResign {
            NotificationCenter.default.removeObserver(
                self,
                name: NSApplication.didResignActiveNotification,
                object: NSApp
            )
            isObservingResign = false
        }
    }

    // MARK: - Direct mouse delivery

    fileprivate func beginDrag(at point: CGPoint, on screen: NSScreen) {
        guard case .selecting = phase else { return }
        activeScreen = screen
        let point = clamped(point, to: screen.frame)
        startPoint = point
        currentPoint = point
        redraw(flashing: false)
        SnapLog.debug(.capture, "area drag start @ \(SnapLog.p(point))")
    }

    fileprivate func continueDrag(at point: CGPoint) {
        guard case .selecting = phase,
              startPoint != nil,
              let activeScreen else { return }
        currentPoint = clamped(point, to: activeScreen.frame)
        redraw(flashing: false)
    }

    fileprivate func endDrag(
        at point: CGPoint,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        let mouseUpTimestamp = ProcessInfo.processInfo.systemUptime
        guard case let .selecting(selectionID) = phase,
              let startPoint,
              let activeScreen else { return }

        currentPoint = clamped(point, to: activeScreen.frame)
        let rect = selectionRect(from: startPoint, to: currentPoint ?? startPoint)
        guard rect.width >= 2, rect.height >= 2 else {
            cancelCurrentSelection(logCancellation: true)
            return
        }

        if activePurpose == .screenshot {
            let trace = ScreenshotFeedbackTrace(
                id: selectionID,
                mouseUpTimestamp: mouseUpTimestamp
            )
            screenshotFeedbackTrace = trace
            trace.mark(.mouseUp, at: mouseUpTimestamp)
        }

        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        let optionHeld = flags.contains(.option)
        let controlHeld = flags.contains(.control)
        let preservesLineBreaks = activePurpose == .textRecognition
            && (AppSettings.shared.automaticallyStripOCRLineBreaks == optionHeld)
        let sumsRecognizedNumbers = activePurpose == .textRecognition
            && AppSettings.shared.ocrSumNumbersWithControl
            && controlHeld
        let frozenImage = activePurpose == .screenshot
            ? croppedFrozenImage(
                for: rect,
                on: activeScreen,
                cursorAt: currentPoint ?? point
            )
            : nil

        phase = .capturing(selectionID)
        removeInteractionObservers()
        windows.forEach { $0.ignoresMouseEvents = true }
        windows.forEach { $0.releaseFrozenFrame() }
        frozenDisplays.removeAll()
        if activePurpose == .screenshot {
            redraw(flashing: true)
        } else if activePurpose == .textRecognition {
            // Optimistic "Copied" pill immediately; marquee is ordered out so the
            // subsequent ScreenCaptureKit sample never includes Snap chrome.
            // Failures replace the same pill with red "Recognition failed".
            hideSelectionChromeForOCRCapture()
            beginOptimisticOCRFeedback(
                for: selectionID,
                at: currentPoint ?? point,
                on: activeScreen,
                preservesLineBreaks: preservesLineBreaks,
                sumsRecognizedNumbers: sumsRecognizedNumbers
            )
        }

        let selectionFocusRestoration = focusRestoration
        focusRestoration = nil
        let result = Selection(
            rect: rect,
            displayID: activeScreen.displayID,
            preservesLineBreaks: preservesLineBreaks,
            sumsRecognizedNumbers: sumsRecognizedNumbers,
            frozenImage: frozenImage,
            id: selectionID,
            purpose: activePurpose,
            focusRestoration: selectionFocusRestoration,
            feedbackTrace: screenshotFeedbackTrace
        )
        let purpose = activePurpose.logName
        let pendingContinuation = continuation
        continuation = nil
        pendingContinuation?.resume(returning: result)
        SnapLog.info(.capture, "\(purpose) selection finished \(SnapLog.r(rect))")
    }

    fileprivate func cancelFromView() {
        guard case .selecting = phase else { return }
        cancelCurrentSelection(logCancellation: true)
    }

    private func redraw(flashing: Bool) {
        let selection: CGRect?
        if let startPoint, let currentPoint {
            selection = selectionRect(from: startPoint, to: currentPoint)
        } else {
            selection = nil
        }

        for window in windows {
            window.selectView.selectionGlobal = selection
            window.selectView.isFlashing = flashing
            window.selectView.needsDisplay = true
        }
    }

    fileprivate func selectionFlashDidDraw() {
        guard activePurpose == .screenshot,
              case .capturing = phase else { return }
        screenshotFeedbackTrace?.mark(.flashDraw)
    }

    /// Orders out the selection overlay so the subsequent ScreenCaptureKit
    /// sample does not include Snap's chrome. Safe to call more than once.
    func prepareForOCRCapture() {
        hideSelectionChromeForOCRCapture()
    }

    private func hideSelectionChromeForOCRCapture() {
        for window in windows {
            window.alphaValue = 0
            window.orderOut(nil)
        }
        // Force a layout/display pass so the window server drops the overlay
        // before capture starts on the next await boundary.
        for window in windows {
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
        }
    }

    /// Optimistic success pill at mouse-up. Held until OCR finishes so a
    /// failure can morph the same pill to red "Recognition failed".
    private func beginOptimisticOCRFeedback(
        for selectionID: Int,
        at cursor: CGPoint,
        on screen: NSScreen,
        preservesLineBreaks: Bool,
        sumsRecognizedNumbers: Bool
    ) {
        activeOCRSelectionID = selectionID
        // Drop marquee windows; only the status pill remains for this OCR turn.
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()

        let decoration: CursorStatusPillDecoration = sumsRecognizedNumbers
            ? .summedNumbers
            : .lineBreaks(preserves: preservesLineBreaks)
        let statusWindow = CursorStatusWindow(
            text: "Copied",
            cursor: cursor,
            screenFrame: screen.frame,
            decoration: decoration
        )
        self.statusWindow = statusWindow
        statusWindow.fadeIn { }
    }

    /// Control-sum outcome on the already-shown optimistic pill.
    func updateOCRSumOutcome(foundNumbers: Bool) {
        statusWindow?.setSumFoundNumbers(foundNumbers)
    }

    /// Whether this selection is still the live OCR turn (pill + phase).
    /// Used to drop superseded recognition tasks before clipboard writes.
    func isActiveOCRSelection(_ selectionID: Int) -> Bool {
        activeOCRSelectionID == selectionID && phase.id == selectionID
    }

    /// OCR or QR clipboard succeeded — leave the optimistic "Copied" pill as-is
    /// and start the normal hold / fade-out cycle.
    func confirmOCRSuccess() {
        guard let selectionID = activeOCRSelectionID,
              isActiveOCRSelection(selectionID) else { return }
        guard statusWindow != nil else {
            SnapLog.error(.capture, "OCR status finalize with no pill — tearing down")
            tearDown(resumingWith: nil)
            return
        }
        scheduleOCRStatusDismiss(selectionID: selectionID)
    }

    /// Replaces the optimistic "Copied" pill with red "Recognition failed",
    /// reusing the same window, cursor follow, and fade animations.
    func showOCRRecognitionFailed() {
        guard let selectionID = activeOCRSelectionID,
              isActiveOCRSelection(selectionID) else {
            SnapLog.error(.capture, "OCR recognition failed (no active OCR selection)")
            return
        }
        guard let statusWindow else {
            SnapLog.error(.capture, "OCR status finalize with no pill — tearing down")
            tearDown(resumingWith: nil)
            return
        }
        statusWindow.showRecognitionFailed()
        scheduleOCRStatusDismiss(selectionID: selectionID)
        SnapLog.error(.capture, "OCR recognition failed — status pill updated to Recognition failed")
    }

    private func scheduleOCRStatusDismiss(selectionID: Int) {
        statusTask?.cancel()
        statusTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.activeOCRSelectionID == selectionID,
                  let statusWindow = self.statusWindow,
                  self.phase.id == selectionID else { return }
            statusWindow.fadeOut { [weak self] in
                guard let self,
                      self.activeOCRSelectionID == selectionID,
                      self.phase.id == selectionID else { return }
                self.tearDown(resumingWith: nil)
            }
        }
    }

    private func selectionRect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        ).integral
    }

    private func clamped(_ point: CGPoint, to frame: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, frame.minX), frame.maxX),
            y: min(max(point.y, frame.minY), frame.maxY)
        )
    }

    private func croppedFrozenImage(
        for rect: CGRect,
        on screen: NSScreen,
        cursorAt cursorPoint: CGPoint
    ) -> CGImage? {
        guard let frozen = frozenDisplays[screen.displayID],
              frozen.frame.width > 0,
              frozen.frame.height > 0 else { return nil }

        let normalized = rect.standardized.intersection(frozen.frame)
        guard !normalized.isNull,
              normalized.width >= 1,
              normalized.height >= 1 else { return nil }

        let scaleX = CGFloat(frozen.image.width) / frozen.frame.width
        let scaleY = CGFloat(frozen.image.height) / frozen.frame.height
        let cropRect = CGRect(
            x: (normalized.minX - frozen.frame.minX) * scaleX,
            y: (frozen.frame.maxY - normalized.maxY) * scaleY,
            width: normalized.width * scaleX,
            height: normalized.height * scaleY
        ).integral.intersection(
            CGRect(x: 0, y: 0, width: frozen.image.width, height: frozen.image.height)
        )
        guard !cropRect.isNull,
              cropRect.width >= 1,
              cropRect.height >= 1 else { return nil }
        guard let cropped = frozen.image.cropping(to: cropRect) else { return nil }
        return compositingCurrentCursor(
            over: cropped,
            cursorAt: cursorPoint,
            captureFrame: normalized
        ) ?? cropped
    }

    private func compositingCurrentCursor(
        over image: CGImage,
        cursorAt cursorPoint: CGPoint,
        captureFrame: CGRect
    ) -> CGImage? {
        guard captureFrame.width > 0,
              captureFrame.height > 0,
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

        let scaleX = CGFloat(image.width) / captureFrame.width
        let scaleY = CGFloat(image.height) / captureFrame.height
        context.scaleBy(x: scaleX, y: scaleY)

        let graphicsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        defer { NSGraphicsContext.restoreGraphicsState() }

        let bounds = CGRect(origin: .zero, size: captureFrame.size)
        NSImage(cgImage: image, size: captureFrame.size).draw(
            in: bounds,
            from: .zero,
            operation: .copy,
            fraction: 1
        )

        let cursor = NSCursor.current
        let cursorSize = cursor.image.size
        let hotSpot = cursor.hotSpot
        let cursorOrigin = CGPoint(
            x: cursorPoint.x - captureFrame.minX - hotSpot.x,
            y: cursorPoint.y - captureFrame.minY - (cursorSize.height - hotSpot.y)
        )
        let cursorRect = CGRect(
            x: cursorOrigin.x,
            y: cursorOrigin.y,
            width: cursorSize.width,
            height: cursorSize.height
        )
        cursor.image.draw(
            in: cursorRect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1
        )
        graphicsContext.flushGraphics()
        return context.makeImage()
    }
}

// MARK: - Windows / view

private final class AreaSelectWindow: NSWindow {
    let selectView: AreaSelectView
    let captureScreen: NSScreen

    init(
        screen: NSScreen,
        owner: AreaScreenshotController,
        frozenImage: CGImage?,
        selectionColor: NSColor,
        selectionFillOpacity: CGFloat,
        selectionBorderOpacity: CGFloat,
        showsDimensions: Bool
    ) {
        captureScreen = screen
        selectView = AreaSelectView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            owner: owner,
            selectionColor: selectionColor,
            selectionFillOpacity: selectionFillOpacity,
            selectionBorderOpacity: selectionBorderOpacity,
            showsDimensions: showsDimensions
        )
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        setFrame(screen.frame, display: true)
        let container = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        if let frozenImage {
            let frozenFrameView = FrozenFrameView(
                frame: container.bounds,
                image: frozenImage
            )
            frozenFrameView.autoresizingMask = [.width, .height]
            container.addSubview(frozenFrameView)
        }
        selectView.autoresizingMask = [.width, .height]
        container.addSubview(selectView)
        contentView = container
        var policy = OverlayWindowPolicy.interactive
        policy.ignoresCycle = true
        WindowConfiguration.apply(policy, to: self)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func releaseFrozenFrame() {
        contentView?.subviews
            .compactMap { $0 as? FrozenFrameView }
            .forEach { $0.removeFromSuperview() }
        contentView?.needsDisplay = true
        contentView?.displayIfNeeded()
    }
}

private final class FrozenFrameView: NSView {
    private let image: NSImage

    init(frame frameRect: CGRect, image: CGImage) {
        self.image = NSImage(cgImage: image, size: frameRect.size)
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        image.draw(
            in: bounds,
            from: CGRect(origin: .zero, size: image.size),
            operation: .copy,
            fraction: 1
        )
    }
}

private final class AreaSelectView: NSView {
    private weak var owner: AreaScreenshotController?
    private let selectionColor: NSColor
    private let selectionFillOpacity: CGFloat
    private let selectionBorderOpacity: CGFloat
    private let showsDimensions: Bool

    var selectionGlobal: CGRect?
    var isFlashing = false

    init(
        frame frameRect: NSRect,
        owner: AreaScreenshotController,
        selectionColor: NSColor,
        selectionFillOpacity: CGFloat,
        selectionBorderOpacity: CGFloat,
        showsDimensions: Bool
    ) {
        self.owner = owner
        self.selectionColor = selectionColor
        self.selectionFillOpacity = selectionFillOpacity
        self.selectionBorderOpacity = selectionBorderOpacity
        self.showsDimensions = showsDimensions
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard let captureWindow = window as? AreaSelectWindow else { return }
        captureWindow.makeKey()
        owner?.beginDrag(at: NSEvent.mouseLocation, on: captureWindow.captureScreen)
    }

    override func mouseDragged(with event: NSEvent) {
        owner?.continueDrag(at: NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        owner?.endDrag(
            at: NSEvent.mouseLocation,
            modifierFlags: event.modifierFlags
        )
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            owner?.cancelFromView()
        } else {
            super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let window,
              let selectionGlobal,
              selectionGlobal.width > 0,
              selectionGlobal.height > 0 else { return }

        let localSelection = selectionGlobal
            .offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
            .intersection(bounds)
        guard !localSelection.isNull,
              localSelection.width > 0,
              localSelection.height > 0 else { return }

        let fillOpacity: CGFloat = isFlashing
            ? CGFloat(ScreenshotFeedbackStyle.flashOpacity)
            : selectionFillOpacity
        selectionColor.withAlphaComponent(fillOpacity).setFill()
        localSelection.fill()

        let borderOpacity = isFlashing
            ? ScreenshotFeedbackStyle.selectionFlashBorderOpacity
            : selectionBorderOpacity
        selectionColor.withAlphaComponent(borderOpacity).setStroke()
        let border = NSBezierPath(rect: localSelection.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1
        border.stroke()

        if showsDimensions, let captureWindow = window as? AreaSelectWindow {
            drawDimensionsPill(
                for: selectionGlobal,
                on: captureWindow.captureScreen
            )
        }
        if isFlashing {
            owner?.selectionFlashDidDraw()
        }
    }

    private func drawDimensionsPill(for selection: CGRect, on screen: NSScreen) {
        let globalFrame = MeasurementPillLayout.selectionPillFrame(
            selection: selection,
            scale: screen.backingScaleFactor,
            clampTo: screen.frame,
            committed: false
        )
        let localFrame = globalFrame.offsetBy(
            dx: -screen.frame.minX,
            dy: -screen.frame.minY
        )
        PillChrome.drawCapsule(in: localFrame)

        let label = MeasurementPillLayout.dimensionLabel(
            for: selection,
            scale: screen.backingScaleFactor
        )
        (label as NSString).draw(
            at: CGPoint(
                x: localFrame.minX + MeasurementPillLayout.padX,
                y: localFrame.minY + MeasurementPillLayout.padY
            ),
            withAttributes: MeasurementPillLayout.textAttributes
        )
    }
}

// MARK: - Cursor status tag

/// A transient, click-through tag anchored just below-right of the mouse-up
/// point. Its pill view deliberately uses the exact drawing tokens of the
/// recording duration pill in ScreenshotPreviewController.
enum CursorStatusPillDecoration {
    case plain
    case lineBreaks(preserves: Bool)
    case summedNumbers
}

final class CursorStatusWindow: NSPanel {
    private static let margin: CGFloat = 8
    private static let blurRadius: CGFloat = 0.15

    private let initialCursor: CGPoint
    private var currentScreenFrame: CGRect
    private var lastCursor: CGPoint
    private let pillView: CursorStatusPillView
    private var cursorFollower: CursorFollower?

    init(
        text: String,
        cursor: CGPoint,
        screenFrame: CGRect,
        decoration: CursorStatusPillDecoration
    ) {
        initialCursor = cursor
        lastCursor = cursor
        currentScreenFrame = screenFrame
        pillView = CursorStatusPillView(
            text: text,
            decoration: decoration
        )

        let pillFrame = Self.pillFrame(
            size: pillView.intrinsicContentSize,
            cursor: cursor,
            screenFrame: screenFrame
        )
        let windowFrame = pillFrame.insetBy(dx: -Self.margin, dy: -Self.margin)
        super.init(
            contentRect: windowFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        let container = NSView(frame: CGRect(origin: .zero, size: windowFrame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        pillView.frame = CGRect(origin: CGPoint(x: Self.margin, y: Self.margin), size: pillFrame.size)
        container.addSubview(pillView)
        contentView = container

        WindowConfiguration.apply(.passive, to: self)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func fadeIn(completion: @escaping () -> Void) {
        pillView.alphaValue = 0
        pillView.setBlurRadius(Self.blurRadius)
        orderFrontRegardless()
        startTracking()
        pillView.animateBlur(from: Self.blurRadius, to: 0, duration: MotionSpec.ocrFadeIn)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionSpec.ocrFadeIn
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pillView.animator().alphaValue = 1
        } completionHandler: {
            completion()
        }
    }

    func fadeOut(completion: @escaping () -> Void) {
        pillView.animateBlur(from: 0, to: Self.blurRadius, duration: MotionSpec.ocrFadeOut)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionSpec.ocrFadeOut
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            pillView.animator().alphaValue = 0
        } completionHandler: {
            self.stopTracking()
            completion()
        }
    }

    func stopTracking() {
        cursorFollower?.stop()
        cursorFollower = nil
    }

    func setSumFoundNumbers(_ foundNumbers: Bool) {
        pillView.setSumFoundNumbers(foundNumbers)
    }

    /// Same pill chrome / cursor attach — swaps label to red failure copy and
    /// re-lays out so the longer title still tracks the pointer.
    func showRecognitionFailed() {
        pillView.showRecognitionFailed()
        relayoutToCurrentCursor()
        // If a fade-out already started, snap back to full opacity for the error.
        pillView.layer?.removeAllAnimations()
        pillView.alphaValue = 1
        pillView.setBlurRadius(0)
        orderFrontRegardless()
    }

    private func startTracking() {
        stopTracking()
        let follower = CursorFollower(
            displayView: pillView,
            cursor: initialCursor,
            screenFrame: currentScreenFrame,
            response: MotionSpec.cursorAttachmentFollowResponse
        ) { [weak self] sample in
            self?.trackCursor(sample)
        }
        cursorFollower = follower
        follower.start()
    }

    private func trackCursor(_ sample: CursorFollower.Sample) {
        lastCursor = sample.cursor
        currentScreenFrame = sample.screenFrame
        relayoutToCurrentCursor()
    }

    private func relayoutToCurrentCursor() {
        let size = pillView.intrinsicContentSize
        let pillFrame = Self.pillFrame(
            size: size,
            cursor: lastCursor,
            screenFrame: currentScreenFrame
        )
        let windowFrame = pillFrame.insetBy(dx: -Self.margin, dy: -Self.margin)
        setFrame(windowFrame, display: true)
        pillView.frame = CGRect(
            origin: CGPoint(x: Self.margin, y: Self.margin),
            size: size
        )
        contentView?.frame = CGRect(origin: .zero, size: windowFrame.size)
        pillView.needsDisplay = true
        pillView.needsLayout = true
    }

    private static func pillFrame(
        size: CGSize,
        cursor: CGPoint,
        screenFrame: CGRect
    ) -> CGRect {
        CursorAttachmentLayout.frame(
            size: size,
            cursor: cursor,
            screenFrame: screenFrame
        )
    }
}

private final class CursorStatusPillView: NSView {
    private static let blurFilterName = "cursorStatusBlur"
    private static let symbolSize: CGFloat = 12
    /// Optical nudge so the heavier sum symbol sits with the "Copied" label.
    private static let sumSymbolYOffset: CGFloat = 1
    private static let contentSpacing: CGFloat = 4
    private static let recognitionFailedText = "Recognition failed"

    private static let defaultTextAttributes: [NSAttributedString.Key: Any] = [
        .font: MeasurementPillLayout.durationFont,
        .foregroundColor: MeasurementPillLayout.labelColor,
    ]

    private static let plainTextAttributes: [NSAttributedString.Key: Any] = [
        .font: MeasurementPillLayout.roundedFont,
        .foregroundColor: MeasurementPillLayout.labelColor,
    ]

    private static let failedTextAttributes: [NSAttributedString.Key: Any] = [
        .font: MeasurementPillLayout.durationFont,
        .foregroundColor: NSColor.systemRed,
    ]

    private var text: String
    private var textSize: CGSize
    private var textAttributes: [NSAttributedString.Key: Any]
    private let symbolView: NSImageView
    private let sumsRecognizedNumbers: Bool
    private var symbolDescription: String
    private var showsSymbol: Bool
    private var isTerminalStatus = false

    init(text: String, decoration: CursorStatusPillDecoration) {
        self.text = text
        if case .plain = decoration {
            textAttributes = Self.plainTextAttributes
        } else {
            textAttributes = Self.defaultTextAttributes
        }
        textSize = (text as NSString).size(withAttributes: textAttributes)
        let symbolConfiguration: (
            name: String,
            description: String,
            color: NSColor,
            weight: NSFont.Weight
        )?
        switch decoration {
        case .plain:
            sumsRecognizedNumbers = false
            symbolConfiguration = nil
        case let .lineBreaks(preserves):
            sumsRecognizedNumbers = false
            symbolConfiguration = (
                "return",
                preserves ? "Line breaks included" : "Line breaks removed",
                preserves ? .systemGreen : .systemRed,
                SnapFonts.symbolWeight
            )
        case .summedNumbers:
            sumsRecognizedNumbers = true
            symbolConfiguration = (
                "plus.forwardslash.minus",
                "Numbers summed",
                .systemBlue,
                .bold
            )
        }
        symbolDescription = symbolConfiguration?.description ?? ""
        showsSymbol = symbolConfiguration != nil
        let symbol = symbolConfiguration.flatMap {
            NSImage(
                systemSymbolName: $0.name,
                accessibilityDescription: $0.description
            )
        } ?? NSImage(size: .zero)
        symbolView = NSImageView(image: symbol)
        super.init(frame: .zero)
        PillChrome.configureShadow(self)

        symbolView.imageAlignment = .alignCenter
        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.isHidden = !showsSymbol
        if let symbolConfiguration {
            symbolView.contentTintColor = symbolConfiguration.color
            symbolView.symbolConfiguration = NSImage.SymbolConfiguration(
                pointSize: Self.symbolSize,
                weight: symbolConfiguration.weight
            )
        }
        addSubview(symbolView)

        let blur = CIFilter(name: "CIGaussianBlur")
        blur?.name = Self.blurFilterName
        blur?.setValue(0, forKey: kCIInputRadiusKey)
        layer?.filters = blur.map { [$0] } ?? []

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(
            symbolDescription.isEmpty
                ? text
                : "\(text), \(symbolDescription.lowercased())"
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSumFoundNumbers(_ foundNumbers: Bool) {
        guard sumsRecognizedNumbers, !isTerminalStatus else { return }
        symbolDescription = foundNumbers ? "Numbers summed" : "No numbers found"
        symbolView.contentTintColor = foundNumbers ? .systemBlue : .systemRed
        setAccessibilityLabel("\(text), \(symbolDescription.lowercased())")
    }

    func showRecognitionFailed() {
        isTerminalStatus = true
        text = Self.recognitionFailedText
        textAttributes = Self.failedTextAttributes
        textSize = (text as NSString).size(withAttributes: textAttributes)
        symbolDescription = "Recognition failed"
        showsSymbol = true
        symbolView.isHidden = false
        symbolView.contentTintColor = .systemRed
        let symbol = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: symbolDescription
        ) ?? NSImage(size: .zero)
        symbolView.image = symbol
        symbolView.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: Self.symbolSize,
            weight: .semibold
        )
        setAccessibilityLabel(text)
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        return CGSize(
            width: ceil(contentWidth + MeasurementPillLayout.padX * 2),
            height: ceil(
                max(textSize.height, showsSymbol ? Self.symbolSize : 0)
                    + MeasurementPillLayout.padY * 2
            )
        )
    }

    override func layout() {
        super.layout()
        guard showsSymbol else {
            symbolView.frame = .zero
            return
        }
        let contentX = floor((bounds.width - contentWidth) / 2)
        let yOffset: CGFloat = (!isTerminalStatus && sumsRecognizedNumbers)
            ? Self.sumSymbolYOffset
            : 0
        symbolView.frame = CGRect(
            x: contentX + textSize.width + Self.contentSpacing,
            y: floor((bounds.height - Self.symbolSize) / 2) + yOffset,
            width: Self.symbolSize,
            height: Self.symbolSize
        )
    }

    func setBlurRadius(_ radius: CGFloat) {
        layer?.setValue(
            radius,
            forKeyPath: "filters.\(Self.blurFilterName).inputRadius"
        )
    }

    func animateBlur(from: CGFloat, to: CGFloat, duration: CFTimeInterval) {
        guard let layer else { return }
        let keyPath = "filters.\(Self.blurFilterName).inputRadius"
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.setValue(to, forKeyPath: keyPath)
        layer.add(animation, forKey: "cursor-status-blur")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        PillChrome.drawCapsule(in: bounds)

        (text as NSString).draw(
            at: CGPoint(
                x: floor((bounds.width - contentWidth) / 2),
                y: MeasurementPillLayout.padY
            ),
            withAttributes: textAttributes
        )
    }

    private var contentWidth: CGFloat {
        textSize.width + (showsSymbol ? Self.contentSpacing + Self.symbolSize : 0)
    }
}
