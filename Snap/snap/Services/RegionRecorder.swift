//
//  RegionRecorder.swift
//  snap
//
//  Records a rectangular screen region via ScreenCaptureKit. MP4 uses H.264
//  with optional AAC audio; GIF is converted after native capture finalizes.
//

import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit
import VideoToolbox

@MainActor
final class RegionRecorder: NSObject, ObservableObject {
    static let shared = RegionRecorder()

    @Published private(set) var isRecording = false
    @Published private(set) var isPaused = false
    var isStarting: Bool { startingOperationID != nil }
    var isActive: Bool {
        isStarting || isRecording || stopTask != nil || isTearingDownCapture
    }
    var hasActiveCaptureStream: Bool { stream != nil }
    var currentRecordingFormat: RecordingFormat? {
        isActive ? activeRecordingFormat : nil
    }

    private var stream: SCStream?
    private var activeStreamConfiguration: SCStreamConfiguration?
    private var appliedShowsSystemCursor: Bool?
    private var desiredShowsSystemCursor = true
    private var cursorConfigurationTask: Task<Void, Never>?
    private var cursorConfigurationGeneration = 0
    private var appliedCursorConfigurationGeneration = 0
    private var pointerTransitionInProgress = false
    private var isTearingDownCapture = false
    private var terminalWriterCleanupComplete = true
    private var captureStopRetryTask: Task<Void, Never>?
    private var captureStopRetryGeneration = 0
    private var captureStopFailureCount = 0
    private let sampleHandler = SampleHandler()
    private let writerQueue = DispatchQueue(label: "bartoszbak.org.snap.region-recorder")
    @Published private var startingOperationID: UUID?
    private var cancelledStartingOperationID: UUID?
    private var recordingOperationID: UUID?
    private var stoppingOperationID: UUID?
    private var captureDisplayID: CGDirectDisplayID?
    private var activeFrameRate = RecordingFrameRate.defaultValue
    private var activeRecordingFormat = RecordingFormat.defaultValue
    private var exclusionRefreshTask: Task<Void, Never>?
    private var exclusionRefreshGeneration = 0
    private var appliedExclusionRefreshGeneration = 0
    private var requiredExclusionWindowIDs: Set<CGWindowID> = []
    /// Serializes stop so the stop button + click monitor can't race.
    private var stopTask: Task<URL, Error>?
    @Published private(set) var isFinalizing = false

    private override init() {
        super.init()
        sampleHandler.streamDidStop = { [weak self] stream, error in
            Task { @MainActor [weak self] in
                await self?.handleStreamStop(stream, error: error)
            }
        }
    }

    /// Start capturing `region` (AppKit global points) on its containing display.
    /// Overlay window numbers are excluded so measurement chrome is not baked in.
    func start(
        region: CGRect,
        excludingWindowNumbers: Set<Int>,
        recordingFormat: RecordingFormat? = nil,
        operationID: UUID
    ) async throws {
        guard region.width >= 2, region.height >= 2 else {
            throw RecorderError.invalidRegion
        }

        let screen = ScreenGeometry.screen(for: region)
        guard let screen else { throw RecorderError.noDisplay }
        let capturedContent = CapturedApplicationResolver.info(for: region)

        // sourceRect: display-local, origin top-left (Quartz).
        let sourceRect = ScreenGeometry.quartzSourceRect(for: region, on: screen)

        try await startCapture(
            screen: screen,
            sourceRect: sourceRect,
            appKitCaptureFrame: region,
            excludingWindowNumbers: excludingWindowNumbers,
            logLabel: "region",
            recordingFormat: recordingFormat,
            capturedContent: capturedContent,
            operationID: operationID
        )
    }

    /// Full native-resolution capture of one display (cursor on, configured FPS).
    func startFullDisplay(
        screen: NSScreen,
        excludingWindowNumbers: Set<Int>,
        pickerLease: ColorPickerCaptureLease? = nil,
        operationID: UUID
    ) async throws {
        // Entire display in AppKit space → full Quartz source rect (points).
        let sourceRect = CGRect(origin: .zero, size: screen.frame.size).integral
        let capturedContent = CapturedApplicationResolver.info(for: screen.frame)
        try await startCapture(
            screen: screen,
            sourceRect: sourceRect,
            appKitCaptureFrame: screen.frame,
            excludingWindowNumbers: excludingWindowNumbers,
            logLabel: "full-display",
            capturedContent: capturedContent,
            pickerLease: pickerLease,
            operationID: operationID
        )
    }

    private func startCapture(
        screen: NSScreen,
        sourceRect: CGRect,
        appKitCaptureFrame: CGRect,
        excludingWindowNumbers: Set<Int>,
        logLabel: String,
        recordingFormat: RecordingFormat? = nil,
        capturedContent: CapturedContentInfo,
        pickerLease: ColorPickerCaptureLease? = nil,
        operationID: UUID
    ) async throws {
        guard !isActive, !sampleHandler.hasActiveWriter else {
            throw RecorderError.alreadyRecording
        }
        guard sourceRect.width >= 2, sourceRect.height >= 2 else {
            throw RecorderError.invalidRegion
        }
        // As they are now, a one-time choice from the capture toolbar included.
        let options = AppSettings.shared.captureOptions
        let frameRate = options.recordingFrameRate
        let resolvedRecordingFormat = recordingFormat ?? options.recordingFormat
        let audioSource = options.recordingAudioEnabled
            ? options.recordingAudioSource
            : nil
        let recordingScale = options.recordingScale

        startingOperationID = operationID
        cancelledStartingOperationID = nil
        do {
            let microphoneDeviceID: String?
            if audioSource?.capturesMicrophone == true {
                guard await PermissionService.requestMicrophoneAccess() else {
                    throw RecorderError.microphoneAccessDenied
                }
                let devices = AVCaptureDevice.DiscoverySession(
                    deviceTypes: [.microphone],
                    mediaType: .audio,
                    position: .unspecified
                ).devices
                guard let device = devices.first(where: {
                    $0.transportType == kAudioDeviceTransportTypeBuiltIn
                }) else {
                    throw RecorderError.noBuiltInMicrophone
                }
                microphoneDeviceID = device.uniqueID
            } else {
                microphoneDeviceID = nil
            }
            try ensureStartIsCurrent(operationID)

            let initialExclusionGeneration = exclusionRefreshGeneration
            let content = try await shareableContentForRecordingStart(
                requiringWindowNumber: pickerLease?.window?.windowNumber
            )
            try ensureStartIsCurrent(operationID)
            guard let display = content.displays.first(where: { $0.displayID == screen.displayID })
                    ?? content.displays.first else {
                throw RecorderError.noDisplay
            }

            let excludeIDs = Set(
                excludingWindowNumbers
                    .union(CaptureExclusionRegistry.shared.windowNumbers)
                    .map(CGWindowID.init)
            )
            let windowsToExclude = content.windows.filter { excludeIDs.contains($0.windowID) }
            let filter = SCContentFilter(display: display, excludingWindows: windowsToExclude)

            // Output size is points × recording scale (default 2× = full res on most Macs).
            // Never exceed the display’s backing scale so we don’t invent pixels.
            let outputSize = recordingScale.outputPixelSize(
                pointWidth: Double(sourceRect.width),
                pointHeight: Double(sourceRect.height),
                backingScale: Double(screen.backingScaleFactor)
            )
            let pixelWidth = outputSize.width
            let pixelHeight = outputSize.height

            let fileNameStem = MediaFilenameTemplate.resolvedStem(
                template: AppSettings.shared.recordingFilenameTemplate,
                fallback: MediaFilenameTemplate.recordingDefault,
                appName: capturedContent.appName,
                windowTitle: capturedContent.windowTitle,
                width: pixelWidth,
                height: pixelHeight,
                lowercaseAppName: AppSettings.shared.recordingLowercaseAppName
            )

            let initialCursorGeneration = cursorConfigurationGeneration
            let config = SCStreamConfiguration()
            config.width = pixelWidth
            config.height = pixelHeight
            config.sourceRect = sourceRect
            config.scalesToFit = false
            config.showsCursor = pickerLease?.showsSystemCursor
                ?? CapturePointerPolicy.showsSystemCursor(
                    colorPickerIsVisible: ColorPickerSession.shared
                        .suppressesSystemCursorInRecordings
                )
            config.queueDepth = 8
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            config.minimumFrameInterval = CMTime(
                value: 1,
                timescale: CMTimeScale(frameRate.rawValue)
            )
            if let audioSource {
                config.sampleRate = 48_000
                config.channelCount = audioSource.capturesSystemAudio
                    ? RecordingAudioSource.systemChannelCount
                    : RecordingAudioSource.microphoneChannelCount
                config.capturesAudio = audioSource.capturesSystemAudio
                config.excludesCurrentProcessAudio = audioSource.capturesSystemAudio
            }
            if #available(macOS 14.0, *) {
                config.captureResolution = .best
            }
            if #available(macOS 15.0, *) {
                config.captureMicrophone = audioSource?.capturesMicrophone == true
                config.microphoneCaptureDeviceID = microphoneDeviceID
            }
            if #available(macOS 14.2, *) {
                // Keep the pointer visible without forced click ripples.
                config.includeChildWindows = true
            }

            let url = try MediaFileStore.recordingTemporaryURL(
                operationID: operationID,
                fileNameStem: fileNameStem
            )
            try sampleHandler.prepareWriter(
                url: url,
                width: pixelWidth,
                height: pixelHeight,
                framesPerSecond: frameRate.rawValue,
                systemAudioChannelCount: audioSource?.capturesSystemAudio == true
                    ? RecordingAudioSource.systemChannelCount
                    : nil,
                microphoneChannelCount: audioSource?.capturesMicrophone == true
                    ? RecordingAudioSource.microphoneChannelCount
                    : nil,
                queue: writerQueue
            )
            sampleHandler.setPointerTransitioning(pointerTransitionInProgress)
            // Persistent guides and measurements are excluded from the raw
            // stream via the content filter; the sample handler draws them back per frame.
            sampleHandler.setMeasurementCompositing(
                captureFrame: appKitCaptureFrame,
                displayFrame: screen.frame,
                displayID: screen.displayID
            )

            let stream = SCStream(filter: filter, configuration: config, delegate: sampleHandler)
            self.stream = stream
            var didAttemptStartCapture = false
            do {
                try stream.addStreamOutput(sampleHandler, type: .screen, sampleHandlerQueue: writerQueue)
                if audioSource?.capturesSystemAudio == true {
                    try stream.addStreamOutput(sampleHandler, type: .audio, sampleHandlerQueue: writerQueue)
                }
                if audioSource?.capturesMicrophone == true {
                    try stream.addStreamOutput(sampleHandler, type: .microphone, sampleHandlerQueue: writerQueue)
                }
                try ensureStartIsCurrent(operationID)
                didAttemptStartCapture = true
                try await stream.startCapture()
                guard self.stream === stream else {
                    throw RecorderError.streamStoppedDuringStart
                }
                try ensureStartIsCurrent(operationID)
            } catch {
                if !didAttemptStartCapture {
                    if self.stream === stream {
                        self.stream = nil
                    }
                } else if self.stream === stream {
                    writerQueue.sync {
                        sampleHandler.stopAcceptingSamples()
                    }
                    continueStoppingCaptureStream(stream, context: "failed-start stopCapture")
                    if !(await waitForCaptureStopConfirmation(stream)) {
                        beginCaptureTeardown()
                        detachOutputs(from: stream)
                    }
                }
                throw error
            }

            activeStreamConfiguration = config
            appliedShowsSystemCursor = config.showsCursor
            appliedCursorConfigurationGeneration = initialCursorGeneration
            appliedExclusionRefreshGeneration = initialExclusionGeneration
            captureDisplayID = display.displayID
            recordingOperationID = operationID
            activeFrameRate = frameRate
            activeRecordingFormat = resolvedRecordingFormat
            isPaused = false
            isRecording = true
            scheduleCaptureExclusionRefreshIfNeeded()
            setSystemCursorCaptureEnabled(
                CapturePointerPolicy.showsSystemCursor(
                    colorPickerIsVisible: ColorPickerSession.shared.suppressesSystemCursorInRecordings
                )
            )
            startingOperationID = nil
            cancelledStartingOperationID = nil
            SnapLog.info(
                .capture,
                "\(logLabel) record START \(pixelWidth)x\(pixelHeight)@\(frameRate.rawValue) "
                    + "scale=\(recordingScale.displayName) "
                    + "format=\(resolvedRecordingFormat.displayName) → \(url.lastPathComponent) "
                    + "audio=\(audioSource?.displayName ?? "off") "
                    + "source=\(SnapLog.r(sourceRect))"
            )
        } catch {
            if startingOperationID == operationID {
                startingOperationID = nil
            }
            if cancelledStartingOperationID == operationID {
                cancelledStartingOperationID = nil
            }
            await sampleHandler.abortWriting(queue: writerQueue)
            if isTearingDownCapture {
                terminalWriterCleanupComplete = true
                finishCaptureTeardownIfPossible()
            }
            throw error
        }
    }

    private func ensureStartIsCurrent(_ operationID: UUID) throws {
        guard startingOperationID == operationID,
              cancelledStartingOperationID != operationID else {
            throw RecorderError.startCancelled
        }
    }

    private func shareableContentForRecordingStart(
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
        throw RecorderError.pickerWindowUnavailable
    }

    func cancelStart(operationID: UUID) {
        guard startingOperationID == operationID else { return }
        cancelledStartingOperationID = operationID
    }

    func captureExclusionsDidChange() {
        requestCaptureExclusionRefresh()
    }

    /// Waits until the current recording filter reflects every registered
    /// protected window. The color picker uses this before revealing a loupe
    /// that the user explicitly chose to keep out of recordings.
    func synchronizeCaptureExclusions(requiredWindowNumber: Int? = nil) async -> Bool {
        guard isRecording else { return true }
        let requiredWindowID = requiredWindowNumber.flatMap(CGWindowID.init(exactly:))
        if let requiredWindowID {
            requiredExclusionWindowIDs.insert(requiredWindowID)
        }
        defer {
            if let requiredWindowID {
                requiredExclusionWindowIDs.remove(requiredWindowID)
            }
        }

        let targetGeneration = requestCaptureExclusionRefresh()
        for _ in 0..<50 {
            guard isRecording else { return true }
            if appliedExclusionRefreshGeneration >= targetGeneration { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return appliedExclusionRefreshGeneration >= targetGeneration
    }

    @discardableResult
    private func requestCaptureExclusionRefresh() -> Int {
        exclusionRefreshGeneration &+= 1
        scheduleCaptureExclusionRefreshIfNeeded()
        return exclusionRefreshGeneration
    }

    private func scheduleCaptureExclusionRefreshIfNeeded() {
        guard isRecording, stream != nil, exclusionRefreshTask == nil else { return }
        exclusionRefreshTask = Task { @MainActor [weak self] in
            await self?.applyDesiredCaptureExclusions()
        }
    }

    private func applyDesiredCaptureExclusions() async {
        defer {
            if !Task.isCancelled {
                exclusionRefreshTask = nil
                if isRecording,
                   appliedExclusionRefreshGeneration < exclusionRefreshGeneration {
                    scheduleCaptureExclusionRefreshIfNeeded()
                }
            }
        }
        var failures = 0
        while !Task.isCancelled,
              isRecording,
              appliedExclusionRefreshGeneration < exclusionRefreshGeneration,
              let operationID = recordingOperationID,
              let displayID = captureDisplayID {
            let targetGeneration = exclusionRefreshGeneration
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: false
                )
                guard !Task.isCancelled,
                      recordingOperationID == operationID,
                      let stream,
                      let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    return
                }
                let availableIDs = Set(content.windows.map(\.windowID))
                guard requiredExclusionWindowIDs.isSubset(of: availableIDs) else {
                    try await Task.sleep(for: .milliseconds(16))
                    continue
                }
                let filter = SCContentFilter(
                    display: display,
                    excludingWindows: CaptureExclusionRegistry.shared.windows(in: content)
                )
                try await stream.updateContentFilter(filter)
                guard !Task.isCancelled,
                      isRecording,
                      recordingOperationID == operationID,
                      self.stream === stream else { return }
                appliedExclusionRefreshGeneration = targetGeneration
                failures = 0
            } catch is CancellationError {
                return
            } catch {
                failures += 1
                if failures == 1 {
                    SnapLog.warning(
                        .capture,
                        "refresh capture exclusions failed; retrying: \(error.localizedDescription)"
                    )
                }
                let retryDelay = min(500, 30 * failures)
                do {
                    try await Task.sleep(for: .milliseconds(retryDelay))
                } catch {
                    return
                }
            }
        }
    }

    func setSystemCursorCaptureEnabled(_ enabled: Bool) {
        _ = requestSystemCursorCaptureEnabled(enabled)
    }

    @discardableResult
    private func requestSystemCursorCaptureEnabled(_ enabled: Bool) -> Int {
        desiredShowsSystemCursor = enabled
        cursorConfigurationGeneration &+= 1
        scheduleCursorConfigurationUpdateIfNeeded()
        return cursorConfigurationGeneration
    }

    func beginPointerTransition() {
        guard !pointerTransitionInProgress else { return }
        pointerTransitionInProgress = true
        writerQueue.sync {
            sampleHandler.setPointerTransitioning(true)
        }
    }

    func endPointerTransition() {
        guard pointerTransitionInProgress else { return }
        pointerTransitionInProgress = false
        writerQueue.sync {
            sampleHandler.setPointerTransitioning(false)
        }
    }

    func synchronizeSystemCursorCaptureEnabled(_ enabled: Bool) async -> Bool {
        let targetGeneration = requestSystemCursorCaptureEnabled(enabled)
        guard stream != nil else { return true }

        for _ in 0..<25 {
            guard stream != nil else { return true }
            if appliedCursorConfigurationGeneration >= targetGeneration,
               appliedShowsSystemCursor == enabled {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return appliedCursorConfigurationGeneration >= targetGeneration
            && appliedShowsSystemCursor == enabled
    }

    private func scheduleCursorConfigurationUpdateIfNeeded() {
        guard isRecording,
              stream != nil,
              cursorConfigurationTask == nil,
              appliedCursorConfigurationGeneration < cursorConfigurationGeneration else { return }
        cursorConfigurationTask = Task { @MainActor [weak self] in
            await self?.applyDesiredCursorConfiguration()
        }
    }

    private func applyDesiredCursorConfiguration() async {
        defer {
            if !Task.isCancelled {
                cursorConfigurationTask = nil
                if isRecording,
                   appliedCursorConfigurationGeneration < cursorConfigurationGeneration {
                    scheduleCursorConfigurationUpdateIfNeeded()
                }
            }
        }
        var failures = 0
        while !Task.isCancelled,
              isRecording,
              let stream,
              let config = activeStreamConfiguration,
              appliedCursorConfigurationGeneration < cursorConfigurationGeneration {
            let targetGeneration = cursorConfigurationGeneration
            let previous = config.showsCursor
            let desired = desiredShowsSystemCursor
            config.showsCursor = desired
            do {
                try await stream.updateConfiguration(config)
                guard !Task.isCancelled,
                      isRecording,
                      self.stream === stream else { return }
                appliedShowsSystemCursor = desired
                appliedCursorConfigurationGeneration = targetGeneration
                failures = 0
            } catch is CancellationError {
                config.showsCursor = previous
                return
            } catch {
                config.showsCursor = previous
                failures += 1
                if failures == 1 {
                    SnapLog.warning(
                        .capture,
                        "cursor capture update failed; retrying: \(error.localizedDescription)"
                    )
                }
                let retryDelay = min(500, 50 * failures)
                do {
                    try await Task.sleep(for: .milliseconds(retryDelay))
                } catch {
                    return
                }
            }
        }
    }

    func stopCaptureAfterPointerTransitionFailure() async {
        guard let activeStream = stream,
              isRecording,
              stopTask == nil else { return }
        SnapLog.error(.capture, "stopping capture after pointer transition failure")
        await terminateRecordingAfterStreamFailure(
            activeStream,
            stopCapture: true,
            stopContext: "pointer transition stopCapture"
        )
    }

    func waitForCaptureStreamToStop() async {
        guard let activeStream = stream else { return }
        guard !(await waitForCaptureStopConfirmation(activeStream)),
              stream === activeStream,
              !isRecording else { return }
        writerQueue.sync {
            sampleHandler.stopAcceptingSamples()
        }
        detachOutputs(from: activeStream)
        SnapLog.warning(.capture, "timed out waiting for capture stream to stop; outputs detached")
    }

    private func handleStreamStop(_ stoppedStream: SCStream, error: Error) async {
        guard stream === stoppedStream else { return }
        SnapLog.warning(.capture, "SCStream stopped: \(error.localizedDescription)")

        guard isRecording, stopTask == nil else {
            stream = nil
            cancelCaptureStopRetry()
            finishCaptureTeardownIfPossible()
            return
        }
        await terminateRecordingAfterStreamFailure(
            stoppedStream,
            stopCapture: false,
            stopContext: "SCStream stopped"
        )
    }

    private func terminateRecordingAfterStreamFailure(
        _ failedStream: SCStream,
        stopCapture: Bool,
        stopContext: String
    ) async {
        guard stream === failedStream, isRecording, stopTask == nil else { return }
        let operationID = recordingOperationID

        beginCaptureTeardown()
        if !stopCapture {
            stream = nil
        }
        isRecording = false
        isPaused = false
        recordingOperationID = nil
        stoppingOperationID = nil
        captureDisplayID = nil
        isFinalizing = false
        writerQueue.sync {
            sampleHandler.stopAcceptingSamples()
        }

        let ownerHandledFailure = operationID.map {
            FullScreenRecordingService.shared.recordingCaptureDidFail(operationID: $0)
                || MeasurementSession.shared.recordingCaptureDidFail(operationID: $0)
        } ?? false
        if !ownerHandledFailure {
            RecordingStopStatusItem.shared.hide()
            AppState.shared.showToast("Recording stopped unexpectedly")
        }

        exclusionRefreshGeneration &+= 1
        exclusionRefreshTask?.cancel()
        exclusionRefreshTask = nil
        cursorConfigurationGeneration &+= 1
        cursorConfigurationTask?.cancel()
        cursorConfigurationTask = nil

        if stopCapture {
            detachOutputs(from: failedStream)
            continueStoppingCaptureStream(failedStream, context: stopContext)
        }
        activeStreamConfiguration = nil
        appliedShowsSystemCursor = nil
        cursorConfigurationGeneration &+= 1
        appliedCursorConfigurationGeneration = cursorConfigurationGeneration
        appliedExclusionRefreshGeneration = exclusionRefreshGeneration
        requiredExclusionWindowIDs.removeAll()
        desiredShowsSystemCursor = true
        activeFrameRate = .defaultValue
        activeRecordingFormat = .defaultValue
        await sampleHandler.abortWriting(queue: writerQueue)
        terminalWriterCleanupComplete = true
        finishCaptureTeardownIfPossible()
    }

    private func waitForCaptureStopConfirmation(_ activeStream: SCStream) async -> Bool {
        for _ in 0..<100 {
            guard stream === activeStream else { return true }
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                return stream !== activeStream
            }
        }
        return stream !== activeStream
    }

    private func beginCaptureTeardown() {
        isTearingDownCapture = true
        terminalWriterCleanupComplete = false
    }

    private func finishCaptureTeardownIfPossible() {
        guard isTearingDownCapture,
              terminalWriterCleanupComplete,
              stream == nil else { return }
        isTearingDownCapture = false
    }

    private func cancelCaptureStopRetry() {
        captureStopRetryGeneration &+= 1
        captureStopRetryTask?.cancel()
        captureStopRetryTask = nil
        captureStopFailureCount = 0
    }

    private func continueStoppingCaptureStream(_ activeStream: SCStream, context: String) {
        guard stream === activeStream, captureStopRetryTask == nil else { return }
        captureStopRetryGeneration &+= 1
        let generation = captureStopRetryGeneration
        captureStopRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard let self,
                  self.captureStopRetryGeneration == generation,
                  self.stream === activeStream else { return }
            self.captureStopRetryTask = nil
            self.captureStopAttemptFailed(
                activeStream,
                context: context,
                generation: generation,
                detail: "timed out"
            )
        }
        activeStream.stopCapture { [weak self] error in
            Task { @MainActor [weak self] in
                self?.captureStopAttemptCompleted(
                    activeStream,
                    context: context,
                    generation: generation,
                    error: error
                )
            }
        }
    }

    private func captureStopAttemptCompleted(
        _ activeStream: SCStream,
        context: String,
        generation: Int,
        error: Error?
    ) {
        guard stream === activeStream else { return }
        guard let error else {
            cancelCaptureStopRetry()
            stream = nil
            finishCaptureTeardownIfPossible()
            return
        }
        guard captureStopRetryGeneration == generation else { return }
        captureStopRetryTask?.cancel()
        captureStopRetryTask = nil
        captureStopAttemptFailed(
            activeStream,
            context: context,
            generation: generation,
            detail: error.localizedDescription
        )
    }

    private func captureStopAttemptFailed(
        _ activeStream: SCStream,
        context: String,
        generation: Int,
        detail: String
    ) {
        guard stream === activeStream,
              captureStopRetryGeneration == generation else { return }
        captureStopFailureCount += 1
        if captureStopFailureCount == 1 || captureStopFailureCount.isMultiple(of: 10) {
            SnapLog.warning(
                .capture,
                "\(context) retry \(captureStopFailureCount): \(detail)"
            )
        }
        if captureStopFailureCount == 1 {
            detachOutputs(from: activeStream)
        }
        scheduleCaptureStopRetry(activeStream, context: context)
    }

    private func scheduleCaptureStopRetry(_ activeStream: SCStream, context: String) {
        guard stream === activeStream, captureStopRetryTask == nil else { return }
        captureStopRetryGeneration &+= 1
        let generation = captureStopRetryGeneration
        captureStopRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            guard let self,
                  self.captureStopRetryGeneration == generation,
                  self.stream === activeStream else { return }
            self.captureStopRetryTask = nil
            self.continueStoppingCaptureStream(activeStream, context: context)
        }
    }

    private func detachOutputs(from activeStream: SCStream) {
        do {
            try activeStream.removeStreamOutput(sampleHandler, type: .screen)
        } catch {
            SnapLog.warning(
                .capture,
                "detach screen output after stop failure: \(error.localizedDescription)"
            )
        }
        try? activeStream.removeStreamOutput(sampleHandler, type: .audio)
        try? activeStream.removeStreamOutput(sampleHandler, type: .microphone)
    }

    /// Pauses media delivery without stopping ScreenCaptureKit. The sample
    /// handler removes the paused interval from both video and audio timestamps.
    func setPaused(_ paused: Bool) {
        guard isRecording else {
            if !paused { isPaused = false }
            return
        }
        guard paused != isPaused else { return }
        writerQueue.sync {
            sampleHandler.setPaused(paused)
        }
        isPaused = paused
        SnapLog.info(.capture, paused ? "recording PAUSE" : "recording RESUME")
    }

    /// Cancels an in-flight start or stops and removes a recording owned by the operation.
    func discardRecording(operationID: UUID) async {
        if startingOperationID == operationID {
            cancelledStartingOperationID = operationID
            return
        }
        guard recordingOperationID == operationID || stoppingOperationID == operationID else {
            return
        }
        do {
            let url = try await stop(operationID: operationID)
            try? FileManager.default.removeItem(at: url)
        } catch {
            SnapLog.warning(.capture, "discard recording failed: \(error.localizedDescription)")
        }
    }

    /// Stops capture, finalizes the MP4, and returns its file URL.
    /// Safe to call concurrently — overlapping stops share one result.
    @discardableResult
    func stop(
        operationID: UUID? = nil,
        outputFormat: RecordingFormat? = nil,
        onGIFConversionStarted: ((URL) async -> Bool)? = nil
    ) async throws -> URL {
        if let operationID,
           recordingOperationID != operationID,
           stoppingOperationID != operationID {
            throw RecorderError.notRecording
        }
        if let stopTask {
            return try await stopTask.value
        }
        guard isRecording || sampleHandler.hasActiveWriter else {
            throw RecorderError.notRecording
        }

        let activeOperationID = recordingOperationID
        stoppingOperationID = activeOperationID
        isFinalizing = true
        let task = Task { @MainActor in
            try await self.performStop(
                outputFormat: outputFormat,
                onGIFConversionStarted: onGIFConversionStarted
            )
        }
        stopTask = task
        defer {
            stopTask = nil
            if stoppingOperationID == activeOperationID {
                stoppingOperationID = nil
            }
            isFinalizing = false
        }
        return try await task.value
    }

    private func performStop(
        outputFormat: RecordingFormat?,
        onGIFConversionStarted: ((URL) async -> Bool)?
    ) async throws -> URL {
        let frameRate = activeFrameRate
        let recordingFormat = outputFormat ?? activeRecordingFormat
        defer {
            activeFrameRate = .defaultValue
            activeRecordingFormat = .defaultValue
        }
        isRecording = false
        isPaused = false
        recordingOperationID = nil
        captureDisplayID = nil
        exclusionRefreshGeneration &+= 1
        exclusionRefreshTask?.cancel()
        self.exclusionRefreshTask = nil
        cursorConfigurationGeneration &+= 1
        cursorConfigurationTask?.cancel()
        self.cursorConfigurationTask = nil
        activeStreamConfiguration = nil
        appliedShowsSystemCursor = nil
        appliedCursorConfigurationGeneration = cursorConfigurationGeneration
        appliedExclusionRefreshGeneration = exclusionRefreshGeneration
        requiredExclusionWindowIDs.removeAll()
        desiredShowsSystemCursor = true
        let stream = self.stream

        writerQueue.sync {
            sampleHandler.stopAcceptingSamples()
        }

        // Keep ownership until stopCapture succeeds or its delegate confirms termination.
        if let stream {
            continueStoppingCaptureStream(stream, context: "SCStream stopCapture")
            let stopped = await waitForCaptureStopConfirmation(stream)
            guard stopped else {
                beginCaptureTeardown()
                detachOutputs(from: stream)
                await sampleHandler.abortWriting(queue: writerQueue)
                terminalWriterCleanupComplete = true
                finishCaptureTeardownIfPossible()
                throw RecorderError.streamStopFailed
            }
        }

        // Let in-flight sample callbacks settle before finalizing the file.
        try await Task.sleep(nanoseconds: 30_000_000)

        let mp4URL = try await sampleHandler.finishWriting(queue: writerQueue)
        switch recordingFormat {
        case .mp4:
            do {
                try await RecordingAudioMixdown.mixAudioTracks(of: mp4URL)
            } catch {
                SnapLog.error(.capture, "Recording audio mixdown failed; keeping separate tracks: \(error)")
            }
            SnapLog.info(.capture, "region record STOP → \(mp4URL.path)")
            return mp4URL
        case .gif:
            let retainsMP4 = await onGIFConversionStarted?(mp4URL) ?? false
            do {
                let gifURL = try await GIFRecordingExporter.convert(
                    mp4URL: mp4URL,
                    framesPerSecond: frameRate.rawValue
                )
                if !retainsMP4 {
                    try? FileManager.default.removeItem(at: mp4URL)
                }
                SnapLog.info(.capture, "region record STOP → \(gifURL.path)")
                return gifURL
            } catch {
                throw RecorderError.gifConversionFailed(mp4URL, error)
            }
        }
    }

    /// Stop was asked for: no more frames from now, and the first frame
    /// written with the recording's length, so its preview can fly to the
    /// corner before the file is finished (`stop` then finishes it).
    /// Doesn't wait on the writer queue, which can be behind.
    func endTakingFrames() -> RecordedVideoPreview? {
        sampleHandler.stopAcceptingSamples()
        return sampleHandler.pendingPreview()
    }

    /// Best-effort stop when tearing down measure mode.
    func stopIfNeeded() async {
        if let startingOperationID {
            cancelledStartingOperationID = startingOperationID
            return
        }
        guard isRecording || sampleHandler.hasActiveWriter else { return }
        do {
            _ = try await stop()
        } catch {
            SnapLog.error(.capture, "region record stopIfNeeded failed: \(error.localizedDescription)")
            await sampleHandler.abortWriting(queue: writerQueue)
            isRecording = false
            isPaused = false
            recordingOperationID = nil
            stoppingOperationID = nil
            captureDisplayID = nil
            exclusionRefreshGeneration &+= 1
            exclusionRefreshTask?.cancel()
            self.exclusionRefreshTask = nil
            cursorConfigurationGeneration &+= 1
            cursorConfigurationTask?.cancel()
            self.cursorConfigurationTask = nil
            activeStreamConfiguration = nil
            appliedShowsSystemCursor = nil
            appliedCursorConfigurationGeneration = cursorConfigurationGeneration
            appliedExclusionRefreshGeneration = exclusionRefreshGeneration
            requiredExclusionWindowIDs.removeAll()
            desiredShowsSystemCursor = true
            stopTask = nil
        }
    }

    static func startFailureMessage(for error: Error) -> String {
        guard let error = error as? RecorderError else {
            return "Couldn't start recording"
        }
        switch error {
        case .microphoneAccessDenied:
            return "Grant Microphone access in System Settings"
        case .noBuiltInMicrophone:
            return "No built-in microphone is available"
        default:
            return "Couldn't start recording"
        }
    }

    enum RecorderError: LocalizedError {
        case alreadyRecording
        case notRecording
        case startCancelled
        case invalidRegion
        case noDisplay
        case pickerWindowUnavailable
        case microphoneAccessDenied
        case noBuiltInMicrophone
        case streamStoppedDuringStart
        case streamStopFailed
        case gifConversionFailed(URL, Error)
        case cannotCreateFile
        case writerFailed(String)

        var errorDescription: String? {
            switch self {
            case .alreadyRecording: return "Already recording"
            case .notRecording: return "Not recording"
            case .startCancelled: return "Recording start cancelled"
            case .invalidRegion: return "Selection is too small to record"
            case .noDisplay: return "No display for selection"
            case .pickerWindowUnavailable: return "Color picker was unavailable for recording"
            case .microphoneAccessDenied: return "Microphone access is required to record audio"
            case .noBuiltInMicrophone: return "No built-in microphone is available"
            case .streamStoppedDuringStart: return "Screen capture stopped while starting"
            case .streamStopFailed: return "Screen capture did not stop"
            case let .gifConversionFailed(_, error):
                return "GIF conversion failed: \(error.localizedDescription)"
            case .cannotCreateFile: return "Couldn't create recording file"
            case .writerFailed(let message): return message
            }
        }

        var recoveredMP4URL: URL? {
            guard case let .gifConversionFailed(url, _) = self else { return nil }
            return url
        }
    }
}

// MARK: - Sample handler / writer (off main actor)

private final class SampleHandler: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var streamDidStop: (@Sendable (SCStream, Error) -> Void)?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    /// The Mac's sound, or the microphone when only it is recorded.
    private var audioInput: AVAssetWriterInput?
    /// The microphone on its own track, alongside the Mac's sound.
    private var microphoneInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionStarted = false
    private var firstPTS: CMTime?
    private var outputURL: URL?
    private var frameCount = 0
    private var audioSampleCount = 0
    private var isFinishing = false
    private var isPaused = false
    private var isPointerTransitioning = false
    /// What stopping touches from the main thread without waiting for the
    /// writer queue: whether frames are still taken, and the early preview.
    private let stopLock = NSLock()
    private var acceptsSamplesStorage = true
    private var acceptsSamples: Bool {
        get { stopLock.withLock { acceptsSamplesStorage } }
        set { stopLock.withLock { acceptsSamplesStorage = newValue } }
    }
    private var isAwaitingResumeAnchor = false
    private var frameDuration = CMTime(value: 1, timescale: 60)
    private var frameTimeline = RecordingFrameTimeline(framesPerSecond: 60)
    private var accumulatedPauseDuration = CMTime.zero
    private var resumeSourceTime: CMTime?
    private var lastVideoSourceTime: CMTime?
    /// A copy of the first frame written (not the pool's buffer, which the
    /// writer reuses) and the length so far, for `pendingPreview()`; under
    /// `stopLock`.
    private var firstFrameImage: CGImage?
    private var recordedLength: TimeInterval = 0
    /// Recorded region in AppKit-global points and its display, for drawing
    /// held measurements into outgoing frames. Set once per recording.
    private var measurementCompositing: (
        captureFrame: CGRect,
        displayFrame: CGRect,
        displayID: CGDirectDisplayID
    )?

    var hasActiveWriter: Bool {
        writer != nil
    }

    func setMeasurementCompositing(
        captureFrame: CGRect,
        displayFrame: CGRect,
        displayID: CGDirectDisplayID
    ) {
        measurementCompositing = (captureFrame, displayFrame, displayID)
    }

    func prepareWriter(
        url: URL,
        width: Int,
        height: Int,
        framesPerSecond: Int,
        systemAudioChannelCount: Int?,
        microphoneChannelCount: Int?,
        queue: DispatchQueue
    ) throws {
        reset()
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let bitrate = max(
            2_000_000,
            width * height * framesPerSecond / 8
        ) // ~0.125 bpp, floor 2 Mbps

        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: framesPerSecond,
                AVVideoMaxKeyFrameIntervalKey: framesPerSecond,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ] as [String: Any]
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        func makeAudioInput(channelCount: Int) -> AVAssetWriterInput {
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: channelCount,
                    AVEncoderBitRateKey: channelCount == 1 ? 128_000 : 192_000,
                ]
            )
            input.expectsMediaDataInRealTime = true
            return input
        }
        // The Mac's sound is the first track (what single-track players
        // play); the microphone, recorded with it, the second.
        let audioInput = (systemAudioChannelCount ?? microphoneChannelCount).map(makeAudioInput)
        let microphoneInput = systemAudioChannelCount != nil
            ? microphoneChannelCount.map(makeAudioInput)
            : nil

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )

        guard writer.canAdd(input) else {
            try? FileManager.default.removeItem(at: url)
            throw RegionRecorder.RecorderError.writerFailed("Cannot add video input")
        }
        writer.add(input)
        for audioInput in [audioInput, microphoneInput].compactMap({ $0 }) {
            guard writer.canAdd(audioInput) else {
                try? FileManager.default.removeItem(at: url)
                throw RegionRecorder.RecorderError.writerFailed("Cannot add audio input")
            }
            writer.add(audioInput)
        }

        guard writer.startWriting() else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw RegionRecorder.RecorderError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }

        self.writer = writer
        self.videoInput = input
        self.audioInput = audioInput
        self.microphoneInput = microphoneInput
        self.adaptor = adaptor
        self.outputURL = url
        self.sessionStarted = false
        self.firstPTS = nil
        self.frameCount = 0
        self.audioSampleCount = 0
        self.isFinishing = false
        self.isPaused = false
        self.acceptsSamples = true
        self.isAwaitingResumeAnchor = false
        self.frameDuration = CMTime(value: 1, timescale: CMTimeScale(framesPerSecond))
        self.frameTimeline = RecordingFrameTimeline(framesPerSecond: framesPerSecond)
        self.accumulatedPauseDuration = .zero
        self.resumeSourceTime = nil
        self.lastVideoSourceTime = nil
    }

    func setPaused(_ paused: Bool) {
        guard !isFinishing, paused != isPaused else { return }
        isPaused = paused
        if paused {
            resumeSourceTime = nil
            return
        }
        isAwaitingResumeAnchor = true
    }

    func setPointerTransitioning(_ transitioning: Bool) {
        isPointerTransitioning = transitioning
    }

    func stopAcceptingSamples() {
        acceptsSamples = false
    }

    func finishWriting(queue: DispatchQueue) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            queue.async {
                guard let writer = self.writer, let input = self.videoInput, let url = self.outputURL else {
                    continuation.resume(throwing: RegionRecorder.RecorderError.notRecording)
                    return
                }

                // Already finishing / finished — treat an on-disk file as success.
                if self.isFinishing {
                    if Self.fileLooksValid(url) {
                        continuation.resume(returning: url)
                    } else {
                        continuation.resume(throwing: RegionRecorder.RecorderError.notRecording)
                    }
                    return
                }
                self.isFinishing = true

                // No frames ever arrived — still finalize so the file is closed cleanly.
                if !self.sessionStarted {
                    writer.startSession(atSourceTime: .zero)
                    self.sessionStarted = true
                }

                input.markAsFinished()
                self.audioInput?.markAsFinished()
                self.microphoneInput?.markAsFinished()
                writer.finishWriting {
                    let status = writer.status
                    let error = writer.error
                    let frames = self.frameCount
                    let audioSamples = self.audioSampleCount
                    let savedURL = url
                    self.reset()

                    if status == .completed || Self.fileLooksValid(savedURL) {
                        SnapLog.info(
                            .capture,
                            "AVAssetWriter finished frames=\(frames) "
                                + "audioSamples=\(audioSamples) status=\(status.rawValue)"
                        )
                        continuation.resume(returning: savedURL)
                    } else {
                        continuation.resume(
                            throwing: RegionRecorder.RecorderError.writerFailed(
                                error?.localizedDescription ?? "finishWriting status=\(status.rawValue)"
                            )
                        )
                    }
                }
            }
        }
    }

    func abortWriting(queue: DispatchQueue) async {
        await withCheckedContinuation { continuation in
            queue.async {
                let writer = self.writer
                let url = self.outputURL
                writer?.cancelWriting()
                self.reset()
                if let url {
                    try? FileManager.default.removeItem(at: url)
                }
                continuation.resume()
            }
        }
    }

    private static func fileLooksValid(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return false }
        return size.intValue > 1024
    }

    func reset() {
        writer = nil
        videoInput = nil
        audioInput = nil
        microphoneInput = nil
        adaptor = nil
        sessionStarted = false
        firstPTS = nil
        outputURL = nil
        frameCount = 0
        audioSampleCount = 0
        isFinishing = false
        isPaused = false
        isPointerTransitioning = false
        acceptsSamples = true
        isAwaitingResumeAnchor = false
        frameDuration = CMTime(value: 1, timescale: 60)
        frameTimeline = RecordingFrameTimeline(framesPerSecond: 60)
        accumulatedPauseDuration = .zero
        resumeSourceTime = nil
        lastVideoSourceTime = nil
        stopLock.withLock {
            firstFrameImage = nil
            recordedLength = 0
        }
        measurementCompositing = nil
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isFinishing else { return }
        guard acceptsSamples else { return }
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard !isPaused else { return }
        if isAwaitingResumeAnchor, type != .screen { return }

        switch type {
        case .screen:
            guard !isPointerTransitioning else { return }
            appendScreenSample(sampleBuffer)
        case .audio:
            appendAudioSample(sampleBuffer, to: audioInput)
        case .microphone:
            appendAudioSample(sampleBuffer, to: microphoneInput ?? audioInput)
        @unknown default:
            break
        }
    }

    private func appendScreenSample(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = sampleBuffer.imageBuffer else { return }
        guard let input = videoInput, let adaptor = adaptor, let writer = writer else { return }
        guard writer.status == .writing else { return }

        let sourcePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard sourcePTS.isNumeric else { return }
        if isAwaitingResumeAnchor {
            if let lastVideoSourceTime {
                let pausedDuration = CMTimeSubtract(
                    CMTimeSubtract(sourcePTS, lastVideoSourceTime),
                    frameDuration
                )
                if pausedDuration.isNumeric, CMTimeCompare(pausedDuration, .zero) > 0 {
                    accumulatedPauseDuration = CMTimeAdd(
                        accumulatedPauseDuration,
                        pausedDuration
                    )
                }
            }
            isAwaitingResumeAnchor = false
            resumeSourceTime = sourcePTS
        }
        guard let adjustedPTS = adjustedPresentationTime(for: sourcePTS) else { return }
        lastVideoSourceTime = sourcePTS
        guard let pts = frameTimeline.presentationTime(for: adjustedPTS) else { return }
        if !sessionStarted {
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
            firstPTS = pts
        }

        guard input.isReadyForMoreMediaData else { return }
        let outputBuffer: CVPixelBuffer
        if let measurementCompositing,
           let composited = HeldMeasurementFrameCompositor.composite(
               pixelBuffer: pixelBuffer,
               pixelBufferPool: adaptor.pixelBufferPool,
               captureFrame: measurementCompositing.captureFrame,
               displayFrame: measurementCompositing.displayFrame,
               displayID: measurementCompositing.displayID
           ) {
            outputBuffer = composited
        } else {
            outputBuffer = pixelBuffer
        }
        if adaptor.append(outputBuffer, withPresentationTime: pts) {
            frameCount += 1
            let needsFirstFrame = stopLock.withLock { firstFrameImage == nil }
            let firstFrame = needsFirstFrame ? Self.copiedImage(of: outputBuffer) : nil
            let length = firstPTS.map {
                CMTimeGetSeconds(CMTimeAdd(CMTimeSubtract(pts, $0), frameDuration))
            } ?? 0
            stopLock.withLock {
                if let firstFrame { firstFrameImage = firstFrame }
                if length.isFinite { recordedLength = max(0, length) }
            }
        }
    }

    func pendingPreview() -> RecordedVideoPreview? {
        stopLock.withLock {
            firstFrameImage.map { RecordedVideoPreview(image: $0, duration: recordedLength) }
        }
    }

    private static func copiedImage(of pixelBuffer: CVPixelBuffer) -> CGImage? {
        var frame: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &frame)
        guard let frame,
              let context = CGContext(
                  data: nil,
                  width: frame.width,
                  height: frame.height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: frame.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        context.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        return context.makeImage()
    }

    private func appendAudioSample(_ sampleBuffer: CMSampleBuffer, to input: AVAssetWriterInput?) {
        guard let input,
              let writer,
              writer.status == .writing,
              sessionStarted,
              let firstPTS else { return }

        let sourcePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let pts = adjustedPresentationTime(for: sourcePTS) else { return }
        guard CMTimeCompare(pts, firstPTS) >= 0,
              input.isReadyForMoreMediaData else { return }
        if accumulatedPauseDuration == .zero {
            if input.append(sampleBuffer) {
                audioSampleCount += 1
            }
            return
        }
        guard let adjustedSampleBuffer = copy(
            sampleBuffer,
            subtracting: accumulatedPauseDuration
        ) else { return }
        if input.append(adjustedSampleBuffer) {
            audioSampleCount += 1
        }
    }

    private func adjustedPresentationTime(for sourceTime: CMTime) -> CMTime? {
        guard sourceTime.isNumeric else { return nil }
        if let resumeSourceTime,
           CMTimeCompare(sourceTime, resumeSourceTime) < 0 {
            return nil
        }
        return CMTimeSubtract(sourceTime, accumulatedPauseDuration)
    }

    private func copy(
        _ sampleBuffer: CMSampleBuffer,
        subtracting offset: CMTime
    ) -> CMSampleBuffer? {
        var entryCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &entryCount
        ) == noErr,
        entryCount > 0 else { return nil }

        var timing = Array(
            repeating: CMSampleTimingInfo(
                duration: .invalid,
                presentationTimeStamp: .invalid,
                decodeTimeStamp: .invalid
            ),
            count: entryCount
        )
        let readStatus = timing.withUnsafeMutableBufferPointer { buffer in
            CMSampleBufferGetSampleTimingInfoArray(
                sampleBuffer,
                entryCount: entryCount,
                arrayToFill: buffer.baseAddress,
                entriesNeededOut: nil
            )
        }
        guard readStatus == noErr else { return nil }

        for index in timing.indices {
            if timing[index].presentationTimeStamp.isNumeric {
                timing[index].presentationTimeStamp = CMTimeSubtract(
                    timing[index].presentationTimeStamp,
                    offset
                )
            }
            if timing[index].decodeTimeStamp.isNumeric {
                timing[index].decodeTimeStamp = CMTimeSubtract(
                    timing[index].decodeTimeStamp,
                    offset
                )
            }
        }

        var adjustedSampleBuffer: CMSampleBuffer?
        let copyStatus = timing.withUnsafeBufferPointer { buffer in
            CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sampleBuffer,
                sampleTimingEntryCount: entryCount,
                sampleTimingArray: buffer.baseAddress!,
                sampleBufferOut: &adjustedSampleBuffer
            )
        }
        guard copyStatus == noErr else { return nil }
        return adjustedSampleBuffer
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        streamDidStop?(stream, error)
    }
}
