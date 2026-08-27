import AppKit
import CoreGraphics
import MetalKit
import QuartzCore

/// Implements the XDR display boost used by Extra brightness.
/// Uses a 1x1 EDR engagement Metal window + gamma table scaling so SDR content
/// can use the full MacBook Pro display headroom.
final class BrightScreenController {
    private struct DisplayState {
        var overlayController: EDREngagementWindowController?
        var baselineGammaTable: GammaTable?
        var appliedFactor: Float = 1.0
        var targetFactor: Float?
        var fadeTask: Task<Void, Never>?
        var lastLoggedFactor: Float?
        var lastObservedMaxEDR: CGFloat?
    }

    private(set) var isEnabled = false

    private var displayStates: [CGDirectDisplayID: DisplayState] = [:]
    private var monitorTask: Task<Void, Never>?
    private var screenUpdateDebounceTask: Task<Void, Never>?
    private var disableCleanupTask: Task<Void, Never>?
    private var generation = UUID()
    private var observersInstalled = false

    private let maxGammaFactor: Float = 1.5
    private let referenceMaxEDR: Float = 2.6666667
    private let hdrReadyThreshold: CGFloat = 1.05
    private let factorEpsilon: Float = 0.001
    private let maxEDREpsilon: CGFloat = 0.0001
    private let gammaFadeDuration: TimeInterval = 0.35
    private let gammaFadeFrameNanoseconds: UInt64 = 16_000_000
    private let fastPollDuration: TimeInterval = 30.0
    private let fastPollNanoseconds: UInt64 = 16_000_000
    private let slowPollNanoseconds: UInt64 = 500_000_000
    private let gammaTableTolerance: CGGammaValue = 0.003

    init() {
        SuperLog.info("BrightScreenController initialized")
    }

    func setEnabled(_ enabled: Bool) {
        SuperLog.info("BrightScreenController.setEnabled(\(enabled))")
        if enabled {
            enable()
        } else {
            disableSmoothly()
        }
    }

    func prepareForTermination() {
        SuperLog.info("Extra brightness preparing for termination; restoring display state immediately")
        emergencyRestore()
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenConfigurationDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screensDidSleep(_:)),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )

        SuperLog.info("Extra brightness installed display/wake/sleep observers")
    }

    @objc private func screenConfigurationDidChange(_ notification: Notification) {
        SuperLog.info("Extra brightness received screen-parameter notification; scheduling debounced display update")
        scheduleScreenUpdate()
    }

    @objc private func workspaceDidWake(_ notification: Notification) {
        SuperLog.info("Extra brightness received wake notification; refreshing active displays")
        handleWake()
    }

    @objc private func screensDidSleep(_ notification: Notification) {
        SuperLog.info("Extra brightness screens will/did sleep; restoring ColorSync display settings")
        restoreColorSyncForSleep()
    }

    private func scheduleScreenUpdate() {
        guard isEnabled else {
            SuperLog.info("Extra brightness screen update ignored because brightness is disabled")
            return
        }

        screenUpdateDebounceTask?.cancel()
        screenUpdateDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self.refreshActiveDisplays(reason: "debounced screen update")
        }
    }

    private func handleWake() {
        guard isEnabled else {
            SuperLog.info("Extra brightness wake ignored because brightness is disabled")
            return
        }

        CGDisplayRestoreColorSyncSettings()
        refreshActiveDisplays(reason: "wake")
    }

    private func restoreColorSyncForSleep() {
        CGDisplayRestoreColorSyncSettings()
    }

    private func emergencyRestore() {
        generation = UUID()
        isEnabled = false
        monitorTask?.cancel()
        screenUpdateDebounceTask?.cancel()
        disableCleanupTask?.cancel()
        monitorTask = nil
        screenUpdateDebounceTask = nil
        disableCleanupTask = nil

        for (displayID, state) in displayStates {
            state.fadeTask?.cancel()
            state.baselineGammaTable?.setTable(for: displayID, factor: 1.0)
            state.overlayController?.close()
        }

        displayStates.removeAll()
        CGDisplayRestoreColorSyncSettings()
        SuperLog.info("Extra brightness emergency restore completed")
    }

    private func enable() {
        guard !isEnabled else {
            SuperLog.info("Extra brightness enable ignored because brightness is already enabled")
            return
        }

        installObserversIfNeeded()

        generation = UUID()
        let currentGeneration = generation
        isEnabled = true
        disableCleanupTask?.cancel()

        SuperLog.info("Extra brightness enable requested: using tiny EDR engagement window + gamma table scaling")
        ScreenDiagnostics.logScreens(reason: "before enable")

        refreshActiveDisplays(reason: "enable")
        startMonitorIfNeeded(generation: currentGeneration)
    }

    private func disableSmoothly() {
        guard isEnabled || !displayStates.isEmpty else {
            SuperLog.info("Extra brightness disable ignored because brightness is already disabled")
            return
        }

        let cleanupGeneration = UUID()
        generation = cleanupGeneration
        isEnabled = false
        monitorTask?.cancel()
        screenUpdateDebounceTask?.cancel()
        monitorTask = nil
        screenUpdateDebounceTask = nil

        SuperLog.info("Extra brightness disable requested: fading gamma factor back to 1.0 before closing EDR engagement windows")
        ScreenDiagnostics.logScreens(reason: "before disable")

        for displayID in Array(displayStates.keys) {
            guard let baseline = displayStates[displayID]?.baselineGammaTable else { continue }
            fadeGammaFactor(displayID: displayID, gammaTable: baseline, targetFactor: 1.0, removeStateWhenComplete: false)
        }

        disableCleanupTask?.cancel()
        disableCleanupTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 420_000_000)
            guard !Task.isCancelled, self.generation == cleanupGeneration else { return }

            for (displayID, state) in self.displayStates {
                state.fadeTask?.cancel()
                state.baselineGammaTable?.setTable(for: displayID, factor: 1.0)
                state.overlayController?.close()
            }

            self.displayStates.removeAll()
            CGDisplayRestoreColorSyncSettings()
            ScreenDiagnostics.logScreens(reason: "after disable cleanup")
            SuperLog.info("Extra brightness disable cleanup completed")
        }
    }

    private func refreshActiveDisplays(reason: String) {
        guard isEnabled else { return }

        let screens = xdrScreens()
        let activeDisplayIDs = Set(screens.compactMap { $0.brightScreenDisplayID })
        let trackedDisplayIDs = Set(displayStates.keys)

        SuperLog.info("Extra brightness refreshing active displays; reason=\(reason), xdrScreenCount=\(screens.count), trackedDisplayCount=\(trackedDisplayIDs.count)")

        for removedDisplayID in trackedDisplayIDs.subtracting(activeDisplayIDs) {
            tearDownDisplay(removedDisplayID)
        }

        for screen in screens {
            enableDisplay(screen)
        }

        updateGammaForCurrentEDR(reason: "refreshActiveDisplays: \(reason)")
    }

    private func enableDisplay(_ screen: NSScreen) {
        guard let displayID = screen.brightScreenDisplayID else {
            SuperLog.warning("Extra brightness skipping screen without CGDirectDisplayID: \(screen.localizedName)")
            return
        }

        if displayStates[displayID] == nil {
            displayStates[displayID] = DisplayState()
        }

        if displayStates[displayID]?.baselineGammaTable == nil {
            CGDisplayRestoreColorSyncSettings()
            if let baseline = GammaTable.createCleanBaseline(displayID: displayID) {
                displayStates[displayID]?.baselineGammaTable = baseline
                SuperLog.info("Extra brightness captured baseline gamma table for display \(displayID), max=\(BrightScreenFormat.decimal(Double(baseline.maximumValue)))")
            } else {
                SuperLog.error("Extra brightness failed to capture baseline gamma table for display \(displayID)")
            }
        }

        if let existingOverlay = displayStates[displayID]?.overlayController {
            existingOverlay.update(screen: screen)
        } else {
            let overlay = EDREngagementWindowController(screen: screen)
            displayStates[displayID]?.overlayController = overlay
            overlay.open()
        }
    }

    private func tearDownDisplay(_ displayID: CGDirectDisplayID) {
        guard var state = displayStates[displayID] else { return }

        SuperLog.info("Extra brightness tearing down display \(displayID)")
        state.fadeTask?.cancel()
        state.baselineGammaTable?.setTable(for: displayID, factor: 1.0)
        state.overlayController?.close()
        displayStates.removeValue(forKey: displayID)
        CGDisplayRestoreColorSyncSettings()
    }

    private func startMonitorIfNeeded(generation: UUID) {
        guard monitorTask == nil else { return }
        let startDate = Date()
        var lastIntegrityPollDate = Date.distantPast

        monitorTask = Task { @MainActor in
            defer { self.monitorTask = nil }

            while !Task.isCancelled, self.isEnabled, self.generation == generation {
                self.updateGammaForCurrentEDR(reason: "monitor")

                if Date().timeIntervalSince(lastIntegrityPollDate) >= 2.0 {
                    lastIntegrityPollDate = Date()
                    self.reapplyDriftedGammaTablesIfNeeded()
                }

                let elapsed = Date().timeIntervalSince(startDate)
                let interval = elapsed < self.fastPollDuration ? self.fastPollNanoseconds : self.slowPollNanoseconds
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    private func updateGammaForCurrentEDR(reason: String) {
        for displayID in Array(displayStates.keys) {
            guard let screen = NSScreen.screens.first(where: { $0.brightScreenDisplayID == displayID }) else { continue }
            guard let gammaTable = displayStates[displayID]?.baselineGammaTable else { continue }

            let maxEDR = screen.maximumExtendedDynamicRangeColorComponentValue
            let targetFactor: Float

            if maxEDR > hdrReadyThreshold {
                targetFactor = gammaFactor(for: maxEDR)
            } else {
                // HDR headroom is not engaged yet. Applying a gamma boost here would
                // push the top of the transfer curve past 1.0 with no EDR headroom to
                // absorb it, clipping highlights to white until HDR ramps up.
                targetFactor = 1.0
            }

            let lastMaxEDR = displayStates[displayID]?.lastObservedMaxEDR
            let maxEDRChanged = lastMaxEDR.map { abs($0 - maxEDR) > maxEDREpsilon } ?? true
            let previousTarget = displayStates[displayID]?.targetFactor
            let targetChanged = previousTarget.map { abs($0 - targetFactor) > factorEpsilon } ?? true

            guard maxEDRChanged || targetChanged else { continue }

            displayStates[displayID]?.lastObservedMaxEDR = maxEDR
            logGammaFactorIfNeeded(targetFactor, displayID: displayID, maxEDR: maxEDR, reason: reason)
            fadeGammaFactor(displayID: displayID, gammaTable: gammaTable, targetFactor: targetFactor, removeStateWhenComplete: false)
        }
    }

    private func gammaFactor(for maxEDR: CGFloat) -> Float {
        let normalizedHeadroom = min(Float(maxEDR) / referenceMaxEDR, 1.0)
        return 1.0 + ((maxGammaFactor - 1.0) * normalizedHeadroom)
    }

    private func fadeGammaFactor(displayID: CGDirectDisplayID, gammaTable: GammaTable, targetFactor: Float, removeStateWhenComplete: Bool) {
        guard var state = displayStates[displayID] else { return }

        let previousTarget = state.targetFactor
        let targetChanged = previousTarget.map { abs($0 - targetFactor) > factorEpsilon } ?? true

        if !targetChanged, state.fadeTask != nil {
            return
        }

        let startFactor = state.appliedFactor
        state.targetFactor = targetFactor
        state.fadeTask?.cancel()
        displayStates[displayID] = state

        if abs(startFactor - targetFactor) <= factorEpsilon {
            gammaTable.setTable(for: displayID, factor: targetFactor)
            finishGammaFade(displayID: displayID, factor: targetFactor, removeState: removeStateWhenComplete)
            return
        }

        let fadeTask = Task { @MainActor in
            let startDate = Date()

            while !Task.isCancelled {
                let progress = min(1.0, Date().timeIntervalSince(startDate) / self.gammaFadeDuration)
                let easedProgress = progress * progress * (3.0 - 2.0 * progress)
                let nextFactor = startFactor + ((targetFactor - startFactor) * Float(easedProgress))

                gammaTable.setTable(for: displayID, factor: nextFactor)
                self.displayStates[displayID]?.appliedFactor = nextFactor

                if progress >= 1.0 {
                    break
                }

                try? await Task.sleep(nanoseconds: self.gammaFadeFrameNanoseconds)
            }

            guard !Task.isCancelled else { return }
            gammaTable.setTable(for: displayID, factor: targetFactor)
            self.finishGammaFade(displayID: displayID, factor: targetFactor, removeState: removeStateWhenComplete)
        }

        displayStates[displayID]?.fadeTask = fadeTask
    }

    private func finishGammaFade(displayID: CGDirectDisplayID, factor: Float, removeState: Bool) {
        if removeState {
            displayStates.removeValue(forKey: displayID)
            return
        }

        displayStates[displayID]?.fadeTask = nil
        displayStates[displayID]?.appliedFactor = factor
        displayStates[displayID]?.targetFactor = factor
    }

    private func reapplyDriftedGammaTablesIfNeeded() {
        for (displayID, state) in displayStates {
            guard let gammaTable = state.baselineGammaTable else { continue }
            guard state.fadeTask == nil else { continue }
            guard let targetFactor = state.targetFactor else { continue }
            guard abs(state.appliedFactor - targetFactor) <= factorEpsilon else { continue }

            if gammaTable.reapplyIfLastValuesDrifted(displayID: displayID, factor: state.appliedFactor, tolerance: gammaTableTolerance) {
                SuperLog.info("Extra brightness gamma table drift detected and reapplied for display \(displayID), factor=\(BrightScreenFormat.decimal(Double(state.appliedFactor)))")
            }
        }
    }

    private func logGammaFactorIfNeeded(_ factor: Float, displayID: CGDirectDisplayID, maxEDR: CGFloat, reason: String) {
        guard displayStates[displayID]?.lastLoggedFactor.map({ abs($0 - factor) <= factorEpsilon }) != true else {
            return
        }

        displayStates[displayID]?.lastLoggedFactor = factor
        SuperLog.info("Extra brightness gamma factor for display \(displayID): \(BrightScreenFormat.decimal(Double(factor))), Current Max EDR: \(BrightScreenFormat.decimal(maxEDR)), reason=\(reason)")
    }

    private func xdrScreens() -> [NSScreen] {
        NSScreen.screens.filter { screen in
            screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0
        }
    }
}

// MARK: - Gamma table

private final class GammaTable {
    static let tableSize: UInt32 = 256
    private static let boostedBaselineThreshold: CGGammaValue = 1.1

    private var redTable: [CGGammaValue]
    private var greenTable: [CGGammaValue]
    private var blueTable: [CGGammaValue]

    var maximumValue: CGGammaValue {
        max(redTable.max() ?? 0, greenTable.max() ?? 0, blueTable.max() ?? 0)
    }

    private var appearsBoosted: Bool {
        maximumValue > Self.boostedBaselineThreshold
    }

    private init(redTable: [CGGammaValue], greenTable: [CGGammaValue], blueTable: [CGGammaValue]) {
        self.redTable = redTable
        self.greenTable = greenTable
        self.blueTable = blueTable
    }

    static func createCleanBaseline(displayID: CGDirectDisplayID) -> GammaTable? {
        guard let currentTable = createFromCurrentGammaTable(displayID: displayID) else {
            return nil
        }

        SuperLog.info("Extra brightness new baseline created for display \(displayID), max value \(BrightScreenFormat.decimal(Double(currentTable.maximumValue)))")

        guard currentTable.appearsBoosted else {
            return currentTable
        }

        SuperLog.warning("Extra brightness captured gamma table already appears boosted; restoring ColorSync settings and recapturing")
        CGDisplayRestoreColorSyncSettings()

        guard let restoredTable = createFromCurrentGammaTable(displayID: displayID) else {
            return currentTable.normalizedByMaximum()
        }

        guard restoredTable.appearsBoosted else {
            return restoredTable
        }

        SuperLog.warning("Extra brightness restored gamma table still appears boosted; normalizing captured table")
        return restoredTable.normalizedByMaximum()
    }

    static func createFromCurrentGammaTable(displayID: CGDirectDisplayID) -> GammaTable? {
        var red = [CGGammaValue](repeating: 0, count: Int(tableSize))
        var green = [CGGammaValue](repeating: 0, count: Int(tableSize))
        var blue = [CGGammaValue](repeating: 0, count: Int(tableSize))
        var sampleCount: UInt32 = 0

        let result = CGGetDisplayTransferByTable(displayID, tableSize, &red, &green, &blue, &sampleCount)
        guard result == .success else {
            SuperLog.error("Extra brightness CGGetDisplayTransferByTable failed for display \(displayID): \(result.rawValue)")
            return nil
        }

        guard sampleCount > 0 else {
            SuperLog.error("Extra brightness CGGetDisplayTransferByTable returned zero samples for display \(displayID)")
            return nil
        }

        return GammaTable(redTable: red, greenTable: green, blueTable: blue)
    }

    func setTable(for displayID: CGDirectDisplayID, factor: Float = 1.0) {
        let safeFactor = max(0.2, min(factor, 1.5))
        var newRedTable = redTable
        var newGreenTable = greenTable
        var newBlueTable = blueTable

        for index in newRedTable.indices {
            newRedTable[index] = redTable[index] * safeFactor
            newGreenTable[index] = greenTable[index] * safeFactor
            newBlueTable[index] = blueTable[index] * safeFactor
        }

        let result = CGSetDisplayTransferByTable(displayID, Self.tableSize, &newRedTable, &newGreenTable, &newBlueTable)
        if result != .success {
            SuperLog.error("Extra brightness CGSetDisplayTransferByTable failed for display \(displayID): \(result.rawValue)")
        }
    }

    func reapplyIfLastValuesDrifted(displayID: CGDirectDisplayID, factor: Float, tolerance: CGGammaValue) -> Bool {
        guard let current = GammaTable.createFromCurrentGammaTable(displayID: displayID) else {
            return false
        }

        let expectedRed = (redTable.last ?? 0) * factor
        let expectedGreen = (greenTable.last ?? 0) * factor
        let expectedBlue = (blueTable.last ?? 0) * factor

        let currentRed = current.redTable.last ?? 0
        let currentGreen = current.greenTable.last ?? 0
        let currentBlue = current.blueTable.last ?? 0

        let drifted = abs(currentRed - expectedRed) > tolerance
            || abs(currentGreen - expectedGreen) > tolerance
            || abs(currentBlue - expectedBlue) > tolerance

        guard drifted else {
            return false
        }

        setTable(for: displayID, factor: factor)
        return true
    }

    private func normalizedByMaximum() -> GammaTable {
        let maxValue = maximumValue
        guard maxValue > 0 else { return self }

        return GammaTable(
            redTable: redTable.map { $0 / maxValue },
            greenTable: greenTable.map { $0 / maxValue },
            blueTable: blueTable.map { $0 / maxValue }
        )
    }
}

// MARK: - EDR engagement window

private final class EDREngagementWindowController: NSWindowController, NSWindowDelegate {
    private var trackedScreen: NSScreen

    init(screen: NSScreen) {
        self.trackedScreen = screen
        let window = EDREngagementWindow()
        super.init(window: window)
        window.delegate = self
        window.title = "Super Extra brightness EDR Engagement \(screen.brightScreenDisplayID.map(String.init) ?? "unknown")"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func open() {
        guard let window = window as? EDREngagementWindow else { return }

        window.setFrame(targetRect(for: trackedScreen), display: true)
        window.installMetalView()
        window.displayIfNeeded()
        window.orderFrontRegardless()
        window.edrView?.draw()

        SuperLog.info("Extra brightness opened 1x1 EDR engagement window for screen \(trackedScreen.localizedName) at \(BrightScreenFormat.rect(window.frame))")
    }

    func update(screen: NSScreen) {
        trackedScreen = screen
        guard let window else { return }

        window.setFrame(targetRect(for: screen), display: true)
        window.orderFrontRegardless()
        (window as? EDREngagementWindow)?.edrView?.draw()
    }

    override func close() {
        SuperLog.info("Extra brightness closing EDR engagement window for screen \(trackedScreen.localizedName)")
        window?.orderOut(nil)
        window?.contentView = nil
        window?.close()
    }

    func windowDidMove(_ notification: Notification) {
        guard let window else { return }
        let expectedOrigin = targetRect(for: trackedScreen).origin
        if window.frame.origin != expectedOrigin {
            window.setFrameOrigin(expectedOrigin)
        }
    }

    private func targetRect(for screen: NSScreen) -> NSRect {
        NSRect(
            x: screen.frame.origin.x,
            y: screen.frame.origin.y + screen.frame.height - 1.0,
            width: 1.0,
            height: 1.0
        )
    }
}

private final class EDREngagementWindow: NSWindow {
    private(set) var edrView: EDREngagementMetalView?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        collectionBehavior = [.stationary, .ignoresCycle, .canJoinAllSpaces]
        level = .screenSaver
        canHide = false
        isMovableByWindowBackground = false
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func installMetalView() {
        if edrView != nil { return }
        guard let device = MTLCreateSystemDefaultDevice() else {
            SuperLog.error("Extra brightness MTLCreateSystemDefaultDevice returned nil; cannot create EDR engagement view")
            return
        }

        let view = EDREngagementMetalView(frame: contentView?.bounds ?? NSRect(x: 0, y: 0, width: 1, height: 1), device: device)
        view.autoresizingMask = [.width, .height]
        edrView = view
        contentView = view
    }
}

private final class EDREngagementMetalView: MTKView, MTKViewDelegate {
    private let edrColorSpace: CGColorSpace
    private var commandQueue: MTLCommandQueue?
    private var drawCount = 0

    init(frame: CGRect, device: MTLDevice) {
        self.edrColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

        super.init(frame: frame, device: device)

        delegate = self
        framebufferOnly = false
        colorPixelFormat = .rgba16Float
        colorspace = edrColorSpace
        // Render quickly at first so the EDR engagement frame is presented within one
        // frame (~16ms). Once the first frame lands we drop to a low steady rate.
        preferredFramesPerSecond = 60
        enableSetNeedsDisplay = false
        isPaused = false
        clearColor = MTLClearColor(red: 1.6, green: 1.6, blue: 1.6, alpha: 1.0)
        commandQueue = device.makeCommandQueue()

        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.pixelFormat = .rgba16Float
            metalLayer.colorspace = edrColorSpace
            metalLayer.isOpaque = false
        }

        SuperLog.info("Extra brightness configured 1x1 EDR engagement MTKView")
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func draw(in view: MTKView) {
        drawCount += 1

        guard let descriptor = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let commandBuffer = commandQueue?.makeCommandBuffer() else {
            return
        }

        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 1.6, green: 1.6, blue: 1.6, alpha: 1.0)
        descriptor.colorAttachments[0].storeAction = .store

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) {
            encoder.endEncoding()
        }

        if drawCount == 1 {
            commandBuffer.addCompletedHandler { [weak self] _ in
                SuperLog.info("Extra brightness first EDR engagement frame completed")
                DispatchQueue.main.async {
                    self?.preferredFramesPerSecond = 8
                }
            }
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
}

// MARK: - Diagnostics helpers

private enum ScreenDiagnostics {
    static func logScreens(reason: String) {
        SuperLog.info("Extra brightness screen diagnostics started: \(reason), screenCount=\(NSScreen.screens.count)")

        for (index, screen) in NSScreen.screens.enumerated() {
            SuperLog.info("Extra brightness Screen[\(index)] \(describe(screen))")
        }

        SuperLog.info("Extra brightness screen diagnostics finished: \(reason)")
    }

    static func describe(_ screen: NSScreen) -> String {
        let displayID = screen.brightScreenDisplayID
        let displayIDDescription = displayID.map { String($0) } ?? "unknown"
        let pixelSizeDescription = displayID.map { "\(CGDisplayPixelsWide($0))x\(CGDisplayPixelsHigh($0))" } ?? "unknown"
        let isBuiltinDescription = displayID.map { CGDisplayIsBuiltin($0) != 0 ? "true" : "false" } ?? "unknown"

        return "name=\(screen.localizedName), displayID=\(displayIDDescription), builtIn=\(isBuiltinDescription), frame=\(BrightScreenFormat.rect(screen.frame)), visibleFrame=\(BrightScreenFormat.rect(screen.visibleFrame)), backingScaleFactor=\(BrightScreenFormat.decimal(screen.backingScaleFactor)), pixels=\(pixelSizeDescription), currentMaximumEDR=\(BrightScreenFormat.decimal(screen.maximumExtendedDynamicRangeColorComponentValue)), potentialMaximumEDR=\(BrightScreenFormat.decimal(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)), referenceMaximumEDR=\(BrightScreenFormat.decimal(screen.maximumReferenceExtendedDynamicRangeColorComponentValue)), colorSpace=\(screen.colorSpace?.localizedName ?? "unknown")"
    }
}

private enum BrightScreenFormat {
    static func decimal(_ value: CGFloat) -> String {
        String(format: "%.3f", Double(value))
    }

    static func decimal(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    static func rect(_ rect: CGRect) -> String {
        "x=\(decimal(rect.origin.x)), y=\(decimal(rect.origin.y)), w=\(decimal(rect.size.width)), h=\(decimal(rect.size.height))"
    }
}

private extension NSScreen {
    var brightScreenDisplayID: CGDirectDisplayID? {
        guard let screenNumber = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }

        return CGDirectDisplayID(screenNumber.uint32Value)
    }
}
