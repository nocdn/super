//
//  CaptureViewerMarkupOverlay.swift
//  snap
//
//  Draws a video's markup into its saved frames. Each piece of markup
//  becomes a layer over the video, drawn by the same renderer the viewer
//  uses, and animated frame by frame through the saved video's time: each
//  saved frame's moment is mapped back to the source (through cuts, trims
//  and speed changes), and the markup takes the look it has there, or
//  hides. A crop moves and scales it with the frames.
//

import AVFoundation
import AppKit
import QuartzCore

/// The layers a video composition draws the video and its markup into.
/// Built on the main actor, then only read by the export.
nonisolated final class CaptureViewerMarkupOverlay: @unchecked Sendable {
    let renderSize: CGSize
    let frameRate: Int32
    let tool: AVVideoCompositionCoreAnimationTool

    private init(renderSize: CGSize, frameRate: Int32, tool: AVVideoCompositionCoreAnimationTool) {
        self.renderSize = renderSize
        self.frameRate = frameRate
        self.tool = tool
    }

    /// `markup` is placed as in a viewer showing the video at
    /// `naturalMediaSize` points; `videoSize` is the source's pixels, and
    /// `renderSize` the saved video's (its crop's).
    @MainActor
    static func make(
        markup: [CaptureViewerAnnotation],
        naturalMediaSize: CGSize,
        videoSize: CGSize,
        renderSize: CGSize,
        frameRate: Int32,
        edit: CaptureViewerVideoEdit
    ) -> CaptureViewerMarkupOverlay {
        let bounds = CGRect(origin: .zero, size: renderSize)
        let parent = CALayer()
        parent.frame = bounds
        parent.isGeometryFlipped = false
        let videoLayer = CALayer()
        videoLayer.frame = bounds
        parent.addSublayer(videoLayer)
        // Markup is drawn over the whole source frame, which the crop
        // moves and scales into the saved one.
        let sourceBounds = CGRect(origin: .zero, size: videoSize)
        let markupLayer = CALayer()
        markupLayer.anchorPoint = .zero
        markupLayer.bounds = sourceBounds
        markupLayer.position = .zero
        parent.addSublayer(markupLayer)
        let renderer = CaptureViewerMarkupRenderer(contentFrame: sourceBounds, naturalMediaSize: naturalMediaSize, backingScale: 1)
        let duration = max(edit.length, 0.001)
        // One sample per saved frame, mapped back to the source.
        let frameCount = Int((duration * Double(frameRate)).rounded(.up))
        let outputTimes = (0...frameCount).map { min(Double($0) / Double(frameRate), duration) }
        let sourceTimes = outputTimes.map { edit.sourceTime(atOutput: $0) }
        if edit.isCropped {
            let crops = sourceTimes.map { edit.crop(at: $0 ?? edit.duration) }
            markupLayer.transform = CaptureViewerCropPlan.layerTransform(for: crops[0], videoSize: videoSize, renderSize: renderSize)
            if edit.hasCropKeyframes {
                let animation = CAKeyframeAnimation(keyPath: #keyPath(CALayer.transform))
                animation.values = crops.map {
                    NSValue(caTransform3D: CaptureViewerCropPlan.layerTransform(for: $0, videoSize: videoSize, renderSize: renderSize))
                }
                animation.keyTimes = outputTimes.map { NSNumber(value: $0 / duration) }
                // Keyed on every frame, so frames land on their own crop.
                animation.calculationMode = .linear
                animation.beginTime = AVCoreAnimationBeginTimeAtZero
                animation.duration = duration
                animation.fillMode = .both
                animation.isRemovedOnCompletion = false
                markupLayer.add(animation, forKey: "markup-crop")
            }
        }
        for annotation in markup where annotation.timing != nil {
            let annotationLayer = CaptureViewerMarkupRenderer.makeLayer(for: annotation.kind, scale: 1)
            markupLayer.addSublayer(annotationLayer)
            animate(annotationLayer, annotation, renderer: renderer, bounds: sourceBounds, outputTimes: outputTimes, sourceTimes: sourceTimes, duration: duration)
        }
        let tool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: videoLayer, in: parent)
        return CaptureViewerMarkupOverlay(renderSize: renderSize, frameRate: frameRate, tool: tool)
    }

    /// Keyframe animations running the length of the saved video: the
    /// markup's look at every frame where it shows, and at the frames just
    /// either side of those (hidden there), so it snaps in and out on the
    /// right frames.
    @MainActor
    private static func animate(
        _ annotationLayer: CALayer,
        _ annotation: CaptureViewerAnnotation,
        renderer: CaptureViewerMarkupRenderer,
        bounds: CGRect,
        outputTimes: [Double],
        sourceTimes: [Double?],
        duration: Double
    ) {
        let shown = sourceTimes.map { time in time.flatMap { annotation.shown(at: $0) } }
        guard let firstShown = shown.firstIndex(where: { $0 != nil }) else {
            annotationLayer.isHidden = true
            return
        }
        // Style that never changes, from how it first looks. Text is drawn
        // once at its largest and scaled down where it's smaller.
        if annotation.kind == .text {
            let largest = shown.compactMap { $0 }.max { $0.fontSize < $1.fontSize } ?? shown[firstShown]!
            renderer.render(largest, into: annotationLayer, layerBounds: bounds)
        } else {
            renderer.render(shown[firstShown]!, into: annotationLayer, layerBounds: bounds)
        }
        var keyTimes: [NSNumber] = []
        var opacities: [Float] = []
        var paths: [CGPath] = []
        var frames: [(bounds: CGRect, position: CGPoint, transform: CATransform3D)] = []
        var last = shown[firstShown]!
        let scratch = CAShapeLayer()
        for index in outputTimes.indices {
            let isShown = shown[index] != nil
            let isEdge = !isShown && ((index > 0 && shown[index - 1] != nil) || (index + 1 < shown.count && shown[index + 1] != nil))
            guard isShown || isEdge || index == 0 || index == outputTimes.count - 1 else { continue }
            let look = shown[index] ?? last
            last = look
            keyTimes.append(NSNumber(value: outputTimes[index] / duration))
            opacities.append(isShown ? Float(look.opacity) : 0)
            if annotation.kind == .text {
                let plate = renderer.textPlate(for: look)
                frames.append((
                    CGRect(origin: .zero, size: plate.size),
                    CGPoint(x: plate.midX, y: plate.midY),
                    CATransform3DMakeRotation(look.rotation, 0, 0, 1)
                ))
            } else {
                renderer.render(look, into: scratch, layerBounds: bounds)
                paths.append(scratch.path ?? CGMutablePath())
            }
        }
        annotationLayer.opacity = 0
        func keyframes(_ keyPath: String, _ values: [Any]) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = values
            animation.keyTimes = keyTimes
            animation.calculationMode = .linear
            animation.beginTime = AVCoreAnimationBeginTimeAtZero
            animation.duration = duration
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            return animation
        }
        annotationLayer.add(keyframes(#keyPath(CALayer.opacity), opacities), forKey: "markup-opacity")
        if annotation.kind == .text {
            annotationLayer.add(keyframes(#keyPath(CALayer.bounds), frames.map { NSValue(rect: $0.bounds) }), forKey: "markup-bounds")
            annotationLayer.add(keyframes(#keyPath(CALayer.position), frames.map { NSValue(point: $0.position) }), forKey: "markup-position")
            annotationLayer.add(keyframes(#keyPath(CALayer.transform), frames.map { NSValue(caTransform3D: $0.transform) }), forKey: "markup-transform")
        } else {
            annotationLayer.add(keyframes("path", paths), forKey: "markup-path")
        }
    }
}

extension CaptureViewerVideoEdit {
    /// The moment of the source shown `time` seconds into the saved video,
    /// or `nil` past its end.
    func sourceTime(atOutput time: Double) -> Double? {
        var offset = 0.0
        let chunks = speedChunks
        for chunk in chunks {
            if time <= offset + chunk.outputLength + 0.000_001 {
                let progress = chunk.outputLength > 0 ? min(max((time - offset) / chunk.outputLength, 0), 1) : 0
                return chunk.start + progress * (chunk.end - chunk.start)
            }
            offset += chunk.outputLength
        }
        return nil
    }
}
