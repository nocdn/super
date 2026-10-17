//
//  HeldMeasurementTracker.swift
//  snap
//
//  Keeps placed measurements live. Each display with one on it gets a
//  ScreenCaptureKit stream (Snap's own windows left out), which sends a
//  frame only when something on screen changes; every measurement there
//  that isn't frozen is measured again on the newest frame, from its own
//  point, as its tolerance and caps did it the first time.
//
//  Something dragged over that point (rather than just closer to it) would
//  otherwise be measured instead: so each remembers the colour under its
//  point, and holds its last dimensions while that's covered.
//

import AppKit
import CoreMedia
import ScreenCaptureKit

@MainActor
final class HeldMeasurementTracker {
    static let shared = HeldMeasurementTracker()

    private static let framesPerSecond: Int32 = 30

    private struct DisplayStream {
        let stream: SCStream
        let output: FrameOutput
        let target: DisplayCaptureTarget
    }

    private var streams: [CGDirectDisplayID: DisplayStream] = [:]
    private var startingDisplays: Set<CGDirectDisplayID> = []
    /// The newest frame per display. Kept, as the stream sends nothing more
    /// until the screen changes, while an undo or a measurement let go of
    /// (unfrozen) needs measuring on what's there now.
    private var latestFrames: [CGDirectDisplayID: PixelBuffer] = [:]
    private var isProcessScheduled = false
    /// While its own updates land, which aren't changes to catch up with.
    private var isApplying = false
    /// What was under each measurement's point when it last followed the
    /// screen, and where that point was.
    private var references: [UUID: (origin: CGPoint, color: SIMD3<Int32>)] = [:]
    private let frameQueue = DispatchQueue(label: "snap.held-measurement-tracker", qos: .userInteractive)

    private init() {}

    /// Held measurements changed (placed, edited, frozen, removed): start
    /// or stop watching displays to match.
    func measurementsDidChange() {
        let state = AppState.shared
        var wanted: [CGDirectDisplayID: DisplayCaptureTarget] = [:]
        if MeasurementSession.shared.tracksHeldMeasurements {
            for measurement in state.heldMeasurements where measurement.followsScreen {
                guard let target = DisplayCaptureTarget.containing(measurement.detectionOrigin) else { continue }
                wanted[target.displayID] = target
            }
        }
        let live = Set(state.heldMeasurements.filter(\.followsScreen).map(\.id))
        references = references.filter { live.contains($0.key) }

        for (displayID, display) in streams where wanted[displayID] != display.target {
            stop(displayID)
        }
        for (displayID, target) in wanted where streams[displayID] == nil && !startingDisplays.contains(displayID) {
            start(target)
        }
        if !isApplying, !streams.isEmpty {
            scheduleProcess()
        }
    }

    /// Snap's protected windows changed: keep them out of every stream.
    func captureExclusionsDidChange() {
        guard !streams.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                  let self else { return }
            let excluded = CaptureExclusionRegistry.shared.windows(in: content)
            for display in self.streams.values {
                guard let scDisplay = content.displays.first(where: { $0.displayID == display.target.displayID }) else { continue }
                try? await display.stream.updateContentFilter(SCContentFilter(display: scDisplay, excludingWindows: excluded))
            }
        }
    }

    // MARK: Streams

    private func start(_ target: DisplayCaptureTarget) {
        let displayID = target.displayID
        startingDisplays.insert(displayID)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.startingDisplays.remove(displayID) }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
                let filter = SCContentFilter(
                    display: display,
                    excludingWindows: CaptureExclusionRegistry.shared.windows(in: content)
                )
                let config = SCStreamConfiguration()
                config.width = Int(target.frame.width * target.scale)
                config.height = Int(target.frame.height * target.scale)
                config.scalesToFit = false
                config.showsCursor = false
                config.queueDepth = 3
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.colorSpaceName = CGColorSpace.sRGB
                config.minimumFrameInterval = CMTime(value: 1, timescale: Self.framesPerSecond)
                if #available(macOS 14.0, *) {
                    config.captureResolution = .best
                }
                let output = FrameOutput(target: target) { buffer in
                    Task { @MainActor in HeldMeasurementTracker.shared.receive(buffer) }
                }
                output.onStop = { error in
                    Task { @MainActor in HeldMeasurementTracker.shared.streamDidStop(displayID, error: error) }
                }
                let stream = SCStream(filter: filter, configuration: config, delegate: output)
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: self.frameQueue)
                try await stream.startCapture()
                // Nothing to watch there any more by the time it started.
                guard self.isWanted(target) else {
                    try? await stream.stopCapture()
                    return
                }
                self.streams[displayID] = DisplayStream(stream: stream, output: output, target: target)
                SnapLog.notice(.measure, "held measurements live on display=\(displayID)")
            } catch {
                SnapLog.warning(.measure, "held measurement stream failed display=\(displayID): \(error.localizedDescription)")
            }
        }
    }

    private func isWanted(_ target: DisplayCaptureTarget) -> Bool {
        MeasurementSession.shared.tracksHeldMeasurements
            && AppState.shared.heldMeasurements.contains {
                $0.followsScreen && DisplayCaptureTarget.containing($0.detectionOrigin) == target
            }
    }

    private func stop(_ displayID: CGDirectDisplayID) {
        guard let display = streams.removeValue(forKey: displayID) else { return }
        latestFrames[displayID] = nil
        display.output.isStopped = true
        display.stream.stopCapture { _ in }
        SnapLog.notice(.measure, "held measurements no longer live on display=\(displayID)")
    }

    private func streamDidStop(_ displayID: CGDirectDisplayID, error: Error) {
        SnapLog.warning(.measure, "held measurement stream stopped display=\(displayID): \(error.localizedDescription)")
        streams[displayID] = nil
        latestFrames[displayID] = nil
    }

    // MARK: Measuring

    private func receive(_ buffer: PixelBuffer) {
        guard streams[buffer.displayID] != nil else { return }
        // Only the newest frame matters; one pass measures on them all.
        latestFrames[buffer.displayID] = buffer
        scheduleProcess()
    }

    private func scheduleProcess() {
        guard !isProcessScheduled else { return }
        isProcessScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.process() }
        }
    }

    private func process() {
        isProcessScheduled = false
        let frames = latestFrames
        let session = MeasurementSession.shared
        guard session.tracksHeldMeasurements else { return }
        let state = AppState.shared
        let guides = state.guides
        for measurement in state.heldMeasurements where measurement.followsScreen {
            guard !session.hasPendingHeldMeasurementEdit(id: measurement.id),
                  let buffer = frames.values.first(where: { $0.displayBounds.contains(measurement.detectionOrigin) }),
                  let color = Self.color(in: buffer, at: measurement.detectionOrigin) else { continue }
            // Covered by something else: keep what it measured until it's clear.
            if let reference = references[measurement.id],
               reference.origin == measurement.detectionOrigin,
               Self.differs(color, from: reference.color, tolerance: measurement.tolerance) {
                continue
            }
            let frame = EdgeDetector.measure(
                atGlobal: measurement.detectionOrigin,
                in: buffer,
                guides: guides,
                tolerance: measurement.tolerance,
                includeRayCaps: measurement.drawsRayCaps
            )
            guard let updated = measurement.remeasured(with: frame)?.centeredOnSpan() else { continue }
            if let moved = Self.color(in: buffer, at: updated.detectionOrigin) {
                references[measurement.id] = (updated.detectionOrigin, moved)
            }
            isApplying = true
            state.applyLiveHeldMeasurement(updated)
            isApplying = false
        }
    }

    /// The colour around `point` (3×3, smoothing antialiasing).
    private static func color(in buffer: PixelBuffer, at point: CGPoint) -> SIMD3<Int32>? {
        guard let pixel = buffer.pixelPoint(fromGlobal: point) else { return nil }
        var sum = SIMD3<Int32>(repeating: 0)
        for dy in -1...1 {
            for dx in -1...1 {
                let x = min(buffer.width - 1, max(0, pixel.x + dx))
                let y = min(buffer.height - 1, max(0, pixel.y + dy))
                sum &+= buffer.integerColor(x: x, y: y)
            }
        }
        return sum / 9
    }

    /// As different as an edge would be at this tolerance.
    private static func differs(_ a: SIMD3<Int32>, from b: SIMD3<Int32>, tolerance: MeasurementTolerance) -> Bool {
        let d = a &- b
        let threshold = Int32(tolerance.edgeThreshold)
        return d.x * d.x + d.y * d.y + d.z * d.z > threshold * threshold * 4
    }
}

/// Hands each new frame (not the idle repeats) on as a pixel buffer.
private final class FrameOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let target: DisplayCaptureTarget
    private let onFrame: @Sendable (PixelBuffer) -> Void
    var onStop: (@Sendable (Error) -> Void)?
    private let lock = NSLock()
    private var isStoppedStorage = false
    var isStopped: Bool {
        get { lock.withLock { isStoppedStorage } }
        set { lock.withLock { isStoppedStorage = newValue } }
    }

    init(target: DisplayCaptureTarget, onFrame: @escaping @Sendable (PixelBuffer) -> Void) {
        self.target = target
        self.onFrame = onFrame
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !isStopped, CMSampleBufferDataIsReady(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let imageBuffer = sampleBuffer.imageBuffer,
              let buffer = PixelBuffer(
                  pixelBuffer: imageBuffer,
                  scale: target.scale,
                  displayBounds: target.frame,
                  displayID: target.displayID
              ) else { return }
        onFrame(buffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !isStopped else { return }
        onStop?(error)
    }
}
