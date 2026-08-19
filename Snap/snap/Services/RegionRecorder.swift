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
import ScreenCaptureKit

@MainActor
final class RegionRecorder: NSObject, ObservableObject {
    static let shared = RegionRecorder()

    @Published private(set) var isRecording = false
    @Published private(set) var isPaused = false
    var isStarting: Bool { startingOperationID != nil }
    var isActive: Bool { isStarting || isRecording || stopTask != nil }
    var currentRecordingFormat: RecordingFormat? {
        isActive ? activeRecordingFormat : nil
    }

    private var stream: SCStream?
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
    /// Serializes stop so the stop button + click monitor can't race.
    private var stopTask: Task<URL, Error>?
    @Published private(set) var isFinalizing = false

    private override init() {
        super.init()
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
        operationID: UUID
    ) async throws {
        guard !isActive, !sampleHandler.hasActiveWriter else {
            throw RecorderError.alreadyRecording
        }
        guard sourceRect.width >= 2, sourceRect.height >= 2 else {
            throw RecorderError.invalidRegion
        }

        let settings = AppSettings.shared
        let frameRate = settings.recordingFrameRate
        let resolvedRecordingFormat = recordingFormat ?? settings.recordingFormat
        let audioSource = settings.recordingAudioEnabled
            ? settings.recordingAudioSource
            : nil

        startingOperationID = operationID
        cancelledStartingOperationID = nil
        do {
            let microphoneDeviceID: String?
            if audioSource == .microphone {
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

            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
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
            let recordingScale = AppSettings.shared.recordingScale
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

            let config = SCStreamConfiguration()
            config.width = pixelWidth
            config.height = pixelHeight
            config.sourceRect = sourceRect
            config.scalesToFit = false
            config.showsCursor = settings.includeCursorInRecordings
            config.queueDepth = 8
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            config.minimumFrameInterval = CMTime(
                value: 1,
                timescale: CMTimeScale(frameRate.rawValue)
            )
            if let audioSource {
                config.sampleRate = 48_000
                config.channelCount = audioSource.channelCount
                config.capturesAudio = audioSource == .internalAudio
                config.excludesCurrentProcessAudio = audioSource == .internalAudio
            }
            if #available(macOS 14.0, *) {
                config.captureResolution = .best
            }
            if #available(macOS 15.0, *) {
                config.captureMicrophone = audioSource == .microphone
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
                audioChannelCount: audioSource?.channelCount,
                queue: writerQueue
            )
            // Persistent measurements are excluded from the raw stream via the
            // content filter; the sample handler draws them back per frame.
            sampleHandler.setMeasurementCompositing(
                captureFrame: appKitCaptureFrame,
                displayFrame: screen.frame
            )

            let stream = SCStream(filter: filter, configuration: config, delegate: sampleHandler)
            do {
                try stream.addStreamOutput(sampleHandler, type: .screen, sampleHandlerQueue: writerQueue)
                if let audioSource {
                    let outputType: SCStreamOutputType = audioSource == .internalAudio
                        ? .audio
                        : .microphone
                    try stream.addStreamOutput(
                        sampleHandler,
                        type: outputType,
                        sampleHandlerQueue: writerQueue
                    )
                }
                try ensureStartIsCurrent(operationID)
                try await stream.startCapture()
                try ensureStartIsCurrent(operationID)
            } catch {
                try? await stream.stopCapture()
                throw error
            }

            self.stream = stream
            captureDisplayID = display.displayID
            recordingOperationID = operationID
            activeFrameRate = frameRate
            activeRecordingFormat = resolvedRecordingFormat
            isPaused = false
            isRecording = true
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
            throw error
        }
    }

    private func ensureStartIsCurrent(_ operationID: UUID) throws {
        guard startingOperationID == operationID,
              cancelledStartingOperationID != operationID else {
            throw RecorderError.startCancelled
        }
    }

    func cancelStart(operationID: UUID) {
        guard startingOperationID == operationID else { return }
        cancelledStartingOperationID = operationID
    }

    func captureExclusionsDidChange() {
        guard isRecording,
              let operationID = recordingOperationID,
              let displayID = captureDisplayID else { return }

        exclusionRefreshTask?.cancel()
        exclusionRefreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: false
                )
                guard !Task.isCancelled,
                      self.recordingOperationID == operationID,
                      let stream = self.stream,
                      let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    return
                }
                let filter = SCContentFilter(
                    display: display,
                    excludingWindows: CaptureExclusionRegistry.shared.windows(in: content)
                )
                try await stream.updateContentFilter(filter)
            } catch is CancellationError {
                return
            } catch {
                SnapLog.warning(.capture, "refresh capture exclusions failed: \(error.localizedDescription)")
            }
        }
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
        exclusionRefreshTask?.cancel()
        exclusionRefreshTask = nil
        let stream = self.stream
        self.stream = nil

        // Prefer a clean stream shutdown; ignore cancel-style errors after stop.
        if let stream {
            do {
                try await stream.stopCapture()
            } catch {
                SnapLog.warning(.capture, "SCStream stopCapture: \(error.localizedDescription)")
            }
        }

        // Let in-flight sample callbacks settle before finalizing the file.
        try await Task.sleep(nanoseconds: 30_000_000)

        let mp4URL = try await sampleHandler.finishWriting(queue: writerQueue)
        switch recordingFormat {
        case .mp4:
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
            stream = nil
            isRecording = false
            isPaused = false
            recordingOperationID = nil
            stoppingOperationID = nil
            captureDisplayID = nil
            exclusionRefreshTask?.cancel()
            exclusionRefreshTask = nil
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
        case microphoneAccessDenied
        case noBuiltInMicrophone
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
            case .microphoneAccessDenied: return "Microphone access is required to record audio"
            case .noBuiltInMicrophone: return "No built-in microphone is available"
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
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionStarted = false
    private var firstPTS: CMTime?
    private var outputURL: URL?
    private var frameCount = 0
    private var audioSampleCount = 0
    private var isFinishing = false
    private var isPaused = false
    private var isAwaitingResumeAnchor = false
    private var frameDuration = CMTime(value: 1, timescale: 60)
    private var accumulatedPauseDuration = CMTime.zero
    private var resumeSourceTime: CMTime?
    private var lastVideoSourceTime: CMTime?
    /// Recorded region in AppKit-global points and its display, for drawing
    /// held measurements into outgoing frames. Set once per recording.
    private var measurementCompositing: (captureFrame: CGRect, displayFrame: CGRect)?

    var hasActiveWriter: Bool {
        writer != nil
    }

    func setMeasurementCompositing(captureFrame: CGRect, displayFrame: CGRect) {
        measurementCompositing = (captureFrame, displayFrame)
    }

    func prepareWriter(
        url: URL,
        width: Int,
        height: Int,
        framesPerSecond: Int,
        audioChannelCount: Int?,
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
        let audioInput = audioChannelCount.map { channelCount in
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
        if let audioInput {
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
        self.adaptor = adaptor
        self.outputURL = url
        self.sessionStarted = false
        self.firstPTS = nil
        self.frameCount = 0
        self.audioSampleCount = 0
        self.isFinishing = false
        self.isPaused = false
        self.isAwaitingResumeAnchor = false
        self.frameDuration = CMTime(value: 1, timescale: CMTimeScale(framesPerSecond))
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
        adaptor = nil
        sessionStarted = false
        firstPTS = nil
        outputURL = nil
        frameCount = 0
        audioSampleCount = 0
        isFinishing = false
        isPaused = false
        isAwaitingResumeAnchor = false
        frameDuration = CMTime(value: 1, timescale: 60)
        accumulatedPauseDuration = .zero
        resumeSourceTime = nil
        lastVideoSourceTime = nil
        measurementCompositing = nil
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isFinishing else { return }
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard !isPaused else { return }
        if isAwaitingResumeAnchor, type != .screen { return }

        switch type {
        case .screen:
            appendScreenSample(sampleBuffer)
        case .audio, .microphone:
            appendAudioSample(sampleBuffer)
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
        guard let pts = adjustedPresentationTime(for: sourcePTS) else { return }
        lastVideoSourceTime = sourcePTS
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
               displayFrame: measurementCompositing.displayFrame
           ) {
            outputBuffer = composited
        } else {
            outputBuffer = pixelBuffer
        }
        if adaptor.append(outputBuffer, withPresentationTime: pts) {
            frameCount += 1
        }
    }

    private func appendAudioSample(_ sampleBuffer: CMSampleBuffer) {
        guard let input = audioInput,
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
        // User-initiated stop often surfaces as a stream error; don't treat as fatal.
        SnapLog.warning(.capture, "SCStream stopped: \(error.localizedDescription)")
    }
}
