//
//  CursorFollower.swift
//  snap
//
//  Shared cursor attachment geometry and display-linked smoothing.
//

import AppKit
import QuartzCore

enum CursorAttachmentLayout {
    static let cursorGap: CGFloat = 10
    static let screenInset: CGFloat = 12

    static func frame(
        size: CGSize,
        cursor: CGPoint,
        screenFrame: CGRect
    ) -> CGRect {
        var frame = CGRect(
            x: cursor.x + cursorGap,
            y: cursor.y - cursorGap - size.height,
            width: size.width,
            height: size.height
        )
        let insetFrame = screenFrame.insetBy(dx: screenInset, dy: screenInset)
        if frame.maxX > insetFrame.maxX { frame.origin.x = insetFrame.maxX - frame.width }
        if frame.minX < insetFrame.minX { frame.origin.x = insetFrame.minX }
        if frame.minY < insetFrame.minY { frame.origin.y = insetFrame.minY }
        if frame.maxY > insetFrame.maxY { frame.origin.y = insetFrame.maxY - frame.height }
        return frame
    }
}

@MainActor
final class CursorFollower: NSObject {
    struct Sample {
        let cursor: CGPoint
        let screenFrame: CGRect
        let timestamp: CFTimeInterval
    }

    private weak var displayView: NSView?
    private var smoothedCursor: CGPoint
    private var currentScreenFrame: CGRect
    private let response: CFTimeInterval
    private let onUpdate: (Sample) -> Void
    private var displayLink: CADisplayLink?
    private var trackingDisplayID: CGDirectDisplayID?
    private var lastTimestamp: CFTimeInterval?

    init(
        displayView: NSView,
        cursor: CGPoint,
        screenFrame: CGRect,
        response: CFTimeInterval,
        onUpdate: @escaping (Sample) -> Void
    ) {
        self.displayView = displayView
        smoothedCursor = cursor
        currentScreenFrame = screenFrame
        self.response = response
        self.onUpdate = onUpdate
        super.init()
    }

    func start() {
        stop()
        rebuildDisplayLink()
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        trackingDisplayID = nil
        lastTimestamp = nil
    }

    private func rebuildDisplayLink() {
        displayLink?.invalidate()
        lastTimestamp = nil
        guard let displayView else {
            displayLink = nil
            trackingDisplayID = nil
            return
        }

        let link = displayView.displayLink(
            target: self,
            selector: #selector(displayLinkDidFire(_:))
        )
        DisplayLinkSetup.install(link)
        displayLink = link
        trackingDisplayID = displayView.window?.screen?.displayID
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        guard let displayView else {
            stop()
            return
        }

        let target = NSEvent.mouseLocation
        let elapsed: CFTimeInterval = lastTimestamp.map {
            min(1.0 / 30.0, max(1.0 / 240.0, link.timestamp - $0))
        } ?? (1.0 / 120.0)
        lastTimestamp = link.timestamp
        let followResponse = CGFloat(1.0 - exp(-elapsed / response))
        smoothedCursor = CGPoint(
            x: smoothedCursor.x + (target.x - smoothedCursor.x) * followResponse,
            y: smoothedCursor.y + (target.y - smoothedCursor.y) * followResponse
        )

        if let screen = ScreenGeometry.screenExactly(containing: smoothedCursor)
            ?? ScreenGeometry.screen(containing: target) {
            currentScreenFrame = screen.frame
        }

        onUpdate(
            Sample(
                cursor: smoothedCursor,
                screenFrame: currentScreenFrame,
                timestamp: link.timestamp
            )
        )

        let currentDisplayID = displayView.window?.screen?.displayID
        if currentDisplayID != trackingDisplayID {
            rebuildDisplayLink()
        }
    }
}
