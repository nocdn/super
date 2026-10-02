//
//  ScreenCaptureService.swift
//  snap
//
//  Captures display bitmaps for contrast edge analysis.
//  Always excludes Snap overlay windows so measurement chrome cannot
//  feed back into edge detection (which causes half-second oscillation).
//

import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

actor ScreenCaptureService {
    static let shared = ScreenCaptureService()
    private static let colorPickerCaptureSide: CGFloat = 640

    private var cache: [CGDirectDisplayID: (buffer: PixelBuffer, capturedAt: Date)] = [:]
    private let cacheTTL: TimeInterval = 0.35
    private var captureTasks: [CGDirectDisplayID: (generation: Int, task: Task<PixelBuffer?, Never>)] = [:]
    private var captureGeneration = 0
    /// Display/window metadata is stable until overlays or displays change; do
    /// not enumerate every shareable window again for each 350ms refresh.
    private var shareableContent: SCShareableContent?
    private var colorPickerFilters: [CGDirectDisplayID: SCContentFilter] = [:]
    private var colorPickerFilterGeneration = 0

    /// Window numbers (NSWindow.windowNumber) that must never appear in captures.
    private(set) var excludedWindowNumbers: Set<Int> = []
    /// Snap's editor windows, which the colour picker sees as it sees any
    /// app's windows (the rest of Snap stays out of what it samples).
    private(set) var includedWindowNumbers: Set<Int> = []

    func setIncludedWindowNumbers(_ numbers: Set<Int>) {
        guard numbers != includedWindowNumbers else { return }
        includedWindowNumbers = numbers
        invalidateColorPickerFilters()
    }

    /// Snap as a whole is left out, save its editor windows.
    private func colorPickerFilter(display: SCDisplay, ownApplication: SCRunningApplication, content: SCShareableContent) -> SCContentFilter {
        let included = Set(includedWindowNumbers.compactMap { CGWindowID(exactly: $0) })
        return SCContentFilter(
            display: display,
            excludingApplications: [ownApplication],
            exceptingWindows: content.windows.filter { included.contains($0.windowID) }
        )
    }

    private init() {}

    func setExcludedWindowNumbers(_ numbers: Set<Int>) {
        if numbers != excludedWindowNumbers {
            SnapLog.info(.capture, "exclude windows updated: \(numbers.sorted().map(String.init).joined(separator: ","))")
            excludedWindowNumbers = numbers
            // Stale buffers may still contain overlay pixels.
            invalidate(clearShareableContent: true)
        }
    }

    func checkPermission() async -> Bool {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            SnapLog.info(.capture, "Screen Recording permission OK (SCShareableContent)")
            return true
        } catch {
            SnapLog.error(.capture, "SCShareableContent failed: \(error.localizedDescription)")
            return false
        }
    }

    func hasColorPickerFilter(for displayID: CGDirectDisplayID) -> Bool {
        colorPickerFilters[displayID] != nil
    }

    func prepareColorPickerFilters() async {
        guard colorPickerFilters.isEmpty else { return }
        let generation = colorPickerFilterGeneration
        let startedAt = ProcessInfo.processInfo.systemUptime
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            guard generation == colorPickerFilterGeneration else { return }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            guard let ownApplication = content.applications.first(where: {
                $0.processID == ownPID
            }) else {
                SnapLog.warning(.capture, "color picker filter prewarm could not find Snap")
                return
            }
            for display in content.displays {
                colorPickerFilters[display.displayID] = colorPickerFilter(
                    display: display,
                    ownApplication: ownApplication,
                    content: content
                )
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            SnapLog.info(
                .capture,
                "color picker filters prewarmed displays=\(content.displays.count) "
                    + "total=\(SnapLog.ms(elapsed))"
            )
        } catch {
            guard generation == colorPickerFilterGeneration else { return }
            SnapLog.warning(
                .capture,
                "color picker filter prewarm failed: \(error.localizedDescription)"
            )
        }
    }

    /// Captures one display for the custom color picker. The current process is
    /// excluded as a whole (bar its editor windows) so its transparent input
    /// windows and glass loupe can never feed back into the sampled pixels.
    func colorPickerBuffer(
        for target: DisplayCaptureTarget,
        centeredAt point: CGPoint,
        refreshFilter: Bool,
        diagnosticStage: String? = nil
    ) async -> PixelBuffer? {
        guard !Task.isCancelled else { return nil }
        let requestStartedAt = ProcessInfo.processInfo.systemUptime
        let filterGeneration = colorPickerFilterGeneration
        var requestFilter: SCContentFilter?
        do {
            let filterStartedAt = ProcessInfo.processInfo.systemUptime
            let filter: SCContentFilter
            let filterSource: String
            if !refreshFilter, let existing = colorPickerFilters[target.displayID] {
                filter = existing
                filterSource = "cached"
            } else {
                colorPickerFilters[target.displayID] = nil
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: false
                )
                guard filterGeneration == colorPickerFilterGeneration else { return nil }
                guard let display = content.displays.first(where: {
                    $0.displayID == target.displayID
                }) else {
                    SnapLog.error(.capture, "color picker: no display for id=\(target.displayID)")
                    return nil
                }
                let ownPID = ProcessInfo.processInfo.processIdentifier
                guard let ownApplication = content.applications.first(where: {
                    $0.processID == ownPID
                }) else {
                    SnapLog.warning(.capture, "color picker: Snap is not shareable yet")
                    return nil
                }
                let created = colorPickerFilter(
                    display: display,
                    ownApplication: ownApplication,
                    content: content
                )
                colorPickerFilters[target.displayID] = created
                filter = created
                filterSource = "created"
            }
            requestFilter = filter
            let filterFinishedAt = ProcessInfo.processInfo.systemUptime
            guard !Task.isCancelled else { return nil }

            let captureFrame = colorPickerCaptureFrame(for: target, centeredAt: point)
            let sourceRect = CGRect(
                x: captureFrame.minX - target.frame.minX,
                y: target.frame.maxY - captureFrame.maxY,
                width: captureFrame.width,
                height: captureFrame.height
            ).integral
            let scale = max(1, CGFloat(filter.pointPixelScale))
            let config = SCStreamConfiguration()
            config.width = max(1, Int((sourceRect.width * scale).rounded()))
            config.height = max(1, Int((sourceRect.height * scale).rounded()))
            config.sourceRect = sourceRect
            config.scalesToFit = false
            config.showsCursor = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            config.captureResolution = .best

            let captureStartedAt = ProcessInfo.processInfo.systemUptime
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
            let captureFinishedAt = ProcessInfo.processInfo.systemUptime
            guard !Task.isCancelled,
                  filterGeneration == colorPickerFilterGeneration else { return nil }
            let conversionStartedAt = ProcessInfo.processInfo.systemUptime
            let buffer = PixelBuffer(
                cgImage: image,
                scale: scale,
                globalOrigin: captureFrame.origin,
                displayBounds: captureFrame,
                displayID: target.displayID
            )
            let conversionFinishedAt = ProcessInfo.processInfo.systemUptime
            let stage = diagnosticStage ?? "refresh"
            let filterDuration = SnapLog.ms(filterFinishedAt - filterStartedAt)
            let captureDuration = SnapLog.ms(captureFinishedAt - captureStartedAt)
            let bufferDuration = SnapLog.ms(conversionFinishedAt - conversionStartedAt)
            let totalDuration = SnapLog.ms(conversionFinishedAt - requestStartedAt)
            let bufferSize = buffer.map { "\($0.width)x\($0.height)" } ?? "unavailable"
            let message = "color picker frame stage=\(stage) display=\(target.displayID) "
                + "filter=\(filterSource):\(filterDuration) "
                + "capture=\(captureDuration) buffer=\(bufferDuration) total=\(totalDuration) "
                + "size=\(bufferSize) scale=\(scale)x"
            if diagnosticStage == nil {
                SnapLog.debug(.capture, message)
            } else {
                SnapLog.info(.capture, message)
            }
            return buffer
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return nil }
            if filterGeneration == colorPickerFilterGeneration,
               let requestFilter,
               colorPickerFilters[target.displayID] === requestFilter {
                colorPickerFilters[target.displayID] = nil
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - requestStartedAt
            SnapLog.error(
                .capture,
                "color picker capture failed stage=\(diagnosticStage ?? "refresh") "
                    + "after=\(SnapLog.ms(elapsed)): \(error.localizedDescription)"
            )
            return nil
        }
    }

    private func colorPickerCaptureFrame(
        for target: DisplayCaptureTarget,
        centeredAt point: CGPoint
    ) -> CGRect {
        let width = min(Self.colorPickerCaptureSide, target.frame.width)
        let height = min(Self.colorPickerCaptureSide, target.frame.height)
        let origin = CGPoint(
            x: min(
                max(point.x - width / 2, target.frame.minX),
                target.frame.maxX - width
            ),
            y: min(
                max(point.y - height / 2, target.frame.minY),
                target.frame.maxY - height
            )
        )
        return CGRect(origin: origin, size: CGSize(width: width, height: height)).integral
    }

    /// Returns a fresh-or-cached pixel buffer for `target`. Capture, bitmap
    /// allocation, and CGImage conversion all remain off the main actor.
    /// `includeCursor` performs a dedicated uncached capture so pointer pixels
    /// can never leak into the shared edge-detection buffers.
    func buffer(
        for target: DisplayCaptureTarget,
        forceRefresh: Bool = false,
        allowStaleWhileRefreshing: Bool = false,
        excludingWindowNumbers numbers: Set<Int>? = nil,
        includeCursor: Bool = false
    ) async -> PixelBuffer? {
        if let numbers, numbers != excludedWindowNumbers {
            setExcludedWindowNumbers(numbers)
        }
        if includeCursor {
            return await captureDisplay(target: target, includeCursor: true)
        }
        let displayID = target.displayID
        if !forceRefresh,
           let entry = cache[displayID],
           Date().timeIntervalSince(entry.capturedAt) < cacheTTL {
            return entry.buffer
        }

        // The live 120Hz detector should never wait for a full-display capture
        // when a valid prior frame exists. Refresh in the background and keep
        // serving the immutable cached buffer. User-initiated screenshots and
        // shrink-wrap omit this option and still await a fresh frame.
        if forceRefresh,
           allowStaleWhileRefreshing,
           let stale = cache[displayID] {
            startBackgroundRefreshIfNeeded(target: target)
            return stale.buffer
        }

        if let inFlight = captureTasks[displayID] {
            let captured = await inFlight.task.value
            guard inFlight.generation == captureGeneration else {
                return cache[displayID]?.buffer
            }
            if let captured, cache[displayID] == nil {
                cache[displayID] = (captured, Date())
            }
            return captured ?? cache[displayID]?.buffer
        }

        let started = CFAbsoluteTimeGetCurrent()
        let generation = captureGeneration
        let task: Task<PixelBuffer?, Never> = Task { [weak self] in
            guard let self else { return nil as PixelBuffer? }
            return await self.captureDisplay(target: target)
        }
        captureTasks[displayID] = (generation, task)
        let captured = await task.value

        if captureTasks[displayID]?.generation == generation {
            captureTasks[displayID] = nil
        }
        guard generation == captureGeneration else {
            return cache[displayID]?.buffer
        }
        guard let buffer = captured else {
            SnapLog.warning(.capture, "capture failed display=\(displayID); using cache=\(self.cache[displayID] != nil)")
            return cache[displayID]?.buffer
        }
        let ms = (CFAbsoluteTimeGetCurrent() - started) * 1000
        SnapLog.debug(.capture, 
            "captured display=\(displayID) \(buffer.width)x\(buffer.height) @\(buffer.scale)x in \(String(format: "%.1f", ms))ms force=\(forceRefresh) excluded=\(self.excludedWindowNumbers.count)"
        )
        cache[displayID] = (buffer, Date())
        return buffer
    }

    private func startBackgroundRefreshIfNeeded(target: DisplayCaptureTarget) {
        let displayID = target.displayID
        guard captureTasks[displayID] == nil else { return }

        let generation = captureGeneration
        let started = CFAbsoluteTimeGetCurrent()
        let task: Task<PixelBuffer?, Never> = Task { [weak self] in
            guard let self else { return nil as PixelBuffer? }
            return await self.captureDisplay(target: target)
        }
        captureTasks[displayID] = (generation, task)

        Task { [weak self] in
            let captured = await task.value
            guard let self else { return }
            await self.finishBackgroundRefresh(
                captured,
                displayID: displayID,
                generation: generation,
                started: started
            )
        }
    }

    private func finishBackgroundRefresh(
        _ captured: PixelBuffer?,
        displayID: CGDirectDisplayID,
        generation: Int,
        started: CFAbsoluteTime
    ) {
        guard generation == captureGeneration,
              captureTasks[displayID]?.generation == generation else {
            return
        }
        captureTasks[displayID] = nil
        guard let captured else { return }
        cache[displayID] = (captured, Date())
        let ms = (CFAbsoluteTimeGetCurrent() - started) * 1000
        SnapLog.debug(
            .capture,
            "background captured display=\(displayID) \(captured.width)x\(captured.height) in \(String(format: "%.1f", ms))ms"
        )
    }

    func invalidate() {
        invalidate(clearShareableContent: false)
    }

    func reset() {
        excludedWindowNumbers = []
        invalidate(clearShareableContent: true)
    }

    func invalidateColorPickerFilters() {
        colorPickerFilterGeneration &+= 1
        colorPickerFilters.removeAll()
    }

    private func invalidate(clearShareableContent: Bool) {
        if !cache.isEmpty {
            SnapLog.debug(.capture, "cache invalidated (\(self.cache.count) displays)")
        }
        captureGeneration += 1
        captureTasks.values.forEach { $0.task.cancel() }
        captureTasks.removeAll()
        cache.removeAll()
        if clearShareableContent {
            shareableContent = nil
        }
    }

    private func captureDisplay(
        target: DisplayCaptureTarget,
        includeCursor: Bool = false
    ) async -> PixelBuffer? {
        await captureWithScreenCaptureKit(target: target, includeCursor: includeCursor)
    }

    private func captureWithScreenCaptureKit(
        target: DisplayCaptureTarget,
        includeCursor: Bool
    ) async -> PixelBuffer? {
        do {
            let content: SCShareableContent
            if let shareableContent {
                content = shareableContent
            } else {
                let fetched = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: false
                )
                shareableContent = fetched
                content = fetched
            }
            guard let display = content.displays.first(where: { $0.displayID == target.displayID })
                    ?? content.displays.first else {
                SnapLog.error(.capture, "No SCDisplay for id=\(target.displayID)")
                return nil
            }

            let excludeIDs = Set(excludedWindowNumbers.map { CGWindowID($0) })
            let windowsToExclude = content.windows.filter { excludeIDs.contains($0.windowID) }

            if excludeIDs.count != windowsToExclude.count {
                // Our windows may not be present in the first enumeration just
                // after orderFront. Retry metadata on the next refresh rather
                // than caching an incomplete exclusion list indefinitely.
                shareableContent = nil
                SnapLog.debug(.capture, 
                    "exclude match \(windowsToExclude.count)/\(excludeIDs.count) SC windows (ours may not be shareable yet)"
                )
            }

            let filter = SCContentFilter(display: display, excludingWindows: windowsToExclude)
            let config = SCStreamConfiguration()
            config.width = Int(target.frame.width * target.scale)
            config.height = Int(target.frame.height * target.scale)
            config.scalesToFit = false
            config.showsCursor = includeCursor
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            // Capture only on-screen content; keep our overlays out via excludingWindows.
            if #available(macOS 14.0, *) {
                config.captureResolution = .best
            }

            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
            return PixelBuffer(
                cgImage: image,
                scale: target.scale,
                globalOrigin: target.frame.origin,
                displayBounds: target.frame,
                displayID: target.displayID
            )
        } catch {
            SnapLog.error(.capture, "SCK capture error: \(error.localizedDescription)")
            return nil
        }
    }

}
