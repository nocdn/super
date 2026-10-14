//
//  ScreenshotPreviewController.swift
//  snap
//
//  iOS-style feedback for screenshots and selection recordings.
//

import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine
import Foundation
import QuartzCore
import QuickLookUI
import SharedUI
import SwiftUI

struct RecordingPreviewToken: Equatable, Sendable {
    fileprivate let id: UUID
    /// Where its flight ends (global coordinates), for what flies with it.
    let landingFrame: CGRect
}

@MainActor
final class ScreenshotPreviewController {
    static let shared = ScreenshotPreviewController()

    private struct StackItem {
        let id: UUID
        let controller: ScreenshotPreviewItemController
        let screen: NSScreen
        let naturalSize: CGSize
    }

    private struct GroupDragSession {
        let displayID: CGDirectDisplayID
        let primaryID: UUID
        let initialPrimaryFrame: CGRect
        let initialFrames: [UUID: CGRect]
        let alignmentCorner: PreviewStackCorner
        let startedAt: CFTimeInterval
        var dismissesGroup = false
    }

    private final class FileDragSession {
        enum Phase {
            case following(startedAt: CFTimeInterval, sourceFrames: [UUID: CGRect])
            case restoring(startedAt: CFTimeInterval, sourceFrames: [UUID: CGRect])
            case dropping(
                startedAt: CFTimeInterval,
                sourceFrames: [UUID: CGRect],
                target: CGPoint
            )
            case fading
        }

        let displayID: CGDirectDisplayID
        let primaryID: UUID
        let itemIDs: [UUID]
        let originalFrames: [UUID: CGRect]
        let compactSizes: [UUID: CGSize]
        let alignmentCorner: PreviewStackCorner
        let dragWindows: [UUID: PreviewFileDragWindow]
        var currentFrames: [UUID: CGRect]
        var phase: Phase
        var cursorFollower: CursorFollower?
        var nativeDragEnded = false

        init(
            displayID: CGDirectDisplayID,
            primaryID: UUID,
            itemIDs: [UUID],
            originalFrames: [UUID: CGRect],
            compactSizes: [UUID: CGSize],
            alignmentCorner: PreviewStackCorner,
            dragWindows: [UUID: PreviewFileDragWindow],
            startedAt: CFTimeInterval
        ) {
            self.displayID = displayID
            self.primaryID = primaryID
            self.itemIDs = itemIDs
            self.originalFrames = originalFrames
            self.compactSizes = compactSizes
            self.alignmentCorner = alignmentCorner
            self.dragWindows = dragWindows
            currentFrames = originalFrames
            phase = .following(startedAt: startedAt, sourceFrames: originalFrames)
        }
    }

    private var items: [StackItem] = []
    private var hoveredItemIDs: Set<UUID> = []
    private var manipulatingItemIDs: Set<UUID> = []
    private var expandedDisplayIDs: Set<CGDirectDisplayID> = []
    private var collapseTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var primaryItemIDs: [CGDirectDisplayID: UUID] = [:]
    private var stackCorners: [CGDirectDisplayID: PreviewStackCorner] = [:]
    private var expandedTargetFrames: [CGDirectDisplayID: [UUID: CGRect]] = [:]
    private var groupPointerInsideDisplayIDs: Set<CGDirectDisplayID> = []
    private var groupDragSessions: [CGDirectDisplayID: GroupDragSession] = [:]
    private var fileDragSession: FileDragSession?
    private var expandedPointerTimer: Timer?
    /// Preview that currently owns the clipboard. Paste dismisses only this
    /// item, then clears the mark so a second paste keeps older previews.
    private var pasteDismissItemID: UUID?
    private var pasteDismissChangeCount: Int?

    private init() {}

    var isNativeFileDragActive: Bool {
        guard let fileDragSession else { return false }
        return !fileDragSession.nativeDragEnded
    }

    func previewShadowPreferenceDidChange() {
        items.forEach { $0.controller.previewShadowPreferenceDidChange() }
        fileDragSession?.dragWindows.values.forEach {
            $0.previewShadowPreferenceDidChange()
        }
    }

    @discardableResult
    func dismissIfPresented() -> Bool {
        if let fileDragSession {
            fadeDroppedFileDrag(fileDragSession)
            return true
        }
        guard let newest = items.last else { return false }
        let primaryID = primaryItemIDs[newest.screen.displayID]
        let target = items.first { $0.id == primaryID } ?? newest
        return target.controller.dismissIfPresented()
    }

    /// Dismisses the preview that was last copied to the clipboard, once.
    /// Later pastes of the same clipboard do not walk back through the stack.
    @discardableResult
    func dismissPreviewAfterPaste() -> Bool {
        guard let id = pasteDismissItemID else { return false }
        if let expected = pasteDismissChangeCount,
           NSPasteboard.general.changeCount != expected {
            clearPasteDismissMark()
            return false
        }
        clearPasteDismissMark()
        if let fileDragSession, fileDragSession.itemIDs.contains(id) {
            completeFileDrag(fileDragSession)
        }
        guard let item = items.first(where: { $0.id == id }) else { return false }
        return item.controller.dismissIfPresented()
    }

    func markPreviewAsPasteDismissable(_ token: RecordingPreviewToken) {
        guard items.contains(where: { $0.id == token.id }) else { return }
        markPasteDismissable(token.id)
    }

    @discardableResult
    func quickLookInteractedPreview() -> Bool {
        guard !isRenamingPreview else { return false }
        let activeIDs = manipulatingItemIDs.isEmpty
            ? hoveredItemIDs
            : manipulatingItemIDs
        guard let item = items.reversed().first(where: {
            activeIDs.contains($0.id)
        }) else { return false }
        return item.controller.quickLookIfPresented()
    }

    var isRenamingPreview: Bool { items.contains { $0.controller.isRenaming } }

    @discardableResult
    func renameInteractedPreview() -> Bool {
        guard !isRenamingPreview,
              let item = items.reversed().first(where: { hoveredItemIDs.contains($0.id) }) else {
            return false
        }
        return item.controller.beginRename()
    }

    func renameStateDidChange() {
        HotkeyManager.shared.setPreviewRenaming(isRenamingPreview)
        refreshQuickLookHotKey()
    }

    /// Every capture in the corner previews, opened in the editor as tabs
    /// of one window in the order they were taken, the newest showing.
    @discardableResult
    func openAllInViewer() -> Bool {
        guard !isRenamingPreview else { return false }
        let openings = items.compactMap { $0.controller.viewerOpening() }
        guard !openings.isEmpty else { return false }
        CaptureViewerWindowController.open(openings)
        SnapLog.info(.capture, "\(openings.count) preview item(s) opened in viewer")
        return true
    }

    func captureFileMoved(from source: URL, to destination: URL) {
        // Update only a clipboard that still points at this exact capture.
        let pasteboard = NSPasteboard.general
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
              urls.count == 1, urls[0].standardizedFileURL == source.standardizedFileURL else { return }
        let wasMarked = pasteDismissChangeCount == pasteboard.changeCount
        if ClipboardService.copyFileURL(destination), wasMarked {
            pasteDismissChangeCount = pasteboard.changeCount
        }
    }

    func present(
        _ image: CGImage,
        fileNameStem: String,
        from sourceFrame: CGRect,
        on preferredScreen: NSScreen? = nil,
        placement: PreviewPlacement = .defaultValue,
        showsSaveButton: Bool = true,
        savedFileURL: URL? = nil,
        feedbackTrace: ScreenshotFeedbackTrace? = nil,
        dismissOnPaste: Bool = false
    ) {
        guard let corner = placement.stackCorner else { return }
        // A long page shows (and flies in as) its top, as it was on screen.
        let shown = PreviewThumbnail.topOfPage(image, viewedThrough: sourceFrame) ?? image
        let aspectRatio = CGFloat(shown.width) / CGFloat(max(1, shown.height))
        guard let transition = ScreenshotFeedbackStyle.transition(
            from: sourceFrame,
            aspectRatio: aspectRatio,
            on: preferredScreen
        ) else { return }

        addItem(
            naturalFrame: transition.destinationFrame,
            screen: transition.screen,
            corner: corner,
            dismissOnPaste: dismissOnPaste
        ) { item, destinationFrame in
            item.present(
                image,
                showing: shown,
                fileNameStem: fileNameStem,
                from: sourceFrame,
                on: transition.screen,
                destinationFrame: destinationFrame,
                showsSaveButton: showsSaveButton,
                savedFileURL: savedFileURL,
                feedbackTrace: feedbackTrace
            )
        }
    }

    func presentVideo(
        _ thumbnail: CGImage,
        videoURL: URL,
        duration: TimeInterval,
        from sourceFrame: CGRect,
        on preferredScreen: NSScreen? = nil,
        placement: PreviewPlacement = .defaultValue,
        showsSaveButton: Bool = true,
        dismissOnPaste: Bool = false
    ) {
        guard let corner = placement.stackCorner else { return }
        let aspectRatio = CGFloat(thumbnail.width) / CGFloat(max(1, thumbnail.height))
        guard let transition = ScreenshotFeedbackStyle.transition(
            from: sourceFrame,
            aspectRatio: aspectRatio,
            on: preferredScreen
        ) else { return }

        addItem(
            naturalFrame: transition.destinationFrame,
            screen: transition.screen,
            corner: corner,
            dismissOnPaste: dismissOnPaste
        ) { item, destinationFrame in
            item.presentVideo(
                thumbnail,
                videoURL: videoURL,
                duration: duration,
                from: sourceFrame,
                on: transition.screen,
                destinationFrame: destinationFrame,
                showsSaveButton: showsSaveButton
            )
        }
    }

    /// A recording's preview flying to its corner the moment it stops, from
    /// its first frame, while its file is still being finished (and, with
    /// `convertsToGIF`, converted). It does nothing until
    /// `completeRecordingPreview`, or goes with `failRecordingPreview`.
    func presentPendingRecording(
        _ thumbnail: CGImage,
        duration: TimeInterval,
        from sourceFrame: CGRect,
        on preferredScreen: NSScreen? = nil,
        placement: PreviewPlacement = .defaultValue,
        convertsToGIF: Bool,
        flightBeginTime: CFTimeInterval? = nil
    ) -> RecordingPreviewToken? {
        guard let corner = placement.stackCorner else { return nil }
        let aspectRatio = CGFloat(thumbnail.width) / CGFloat(max(1, thumbnail.height))
        guard let transition = ScreenshotFeedbackStyle.transition(
            from: sourceFrame,
            aspectRatio: aspectRatio,
            on: preferredScreen
        ) else { return nil }

        var landingFrame = transition.destinationFrame
        let id = addItem(
            naturalFrame: transition.destinationFrame,
            screen: transition.screen,
            corner: corner,
            dismissOnPaste: false
        ) { item, destinationFrame in
            landingFrame = destinationFrame
            item.presentPendingRecording(
                thumbnail,
                duration: duration,
                from: sourceFrame,
                on: transition.screen,
                destinationFrame: destinationFrame,
                convertsToGIF: convertsToGIF,
                flightBeginTime: flightBeginTime
            )
        }
        return RecordingPreviewToken(id: id, landingFrame: landingFrame)
    }

    /// A pending GIF's finished MP4, to play while the GIF is made. The
    /// lease is let go at once if the preview has already gone.
    func attachRecordingPlayback(
        _ token: RecordingPreviewToken,
        lease: RecordingPreviewFileLease
    ) {
        guard let item = items.first(where: { $0.id == token.id }),
              item.controller.attachRecordingPlayback(lease: lease) else {
            lease.markPreviewDismissed()
            return
        }
    }

    @discardableResult
    func completeRecordingPreview(
        _ token: RecordingPreviewToken,
        finalURL: URL,
        showsSaveButton: Bool
    ) -> Bool {
        guard let item = items.first(where: { $0.id == token.id }) else { return false }
        return item.controller.completeRecordingPreview(
            finalURL: finalURL,
            showsSaveButton: showsSaveButton
        )
    }

    func failRecordingPreview(_ token: RecordingPreviewToken) {
        guard let item = items.first(where: { $0.id == token.id }) else { return }
        _ = item.controller.dismissIfPresented()
    }

    @discardableResult
    private func addItem(
        naturalFrame: CGRect,
        screen: NSScreen,
        corner: PreviewStackCorner,
        dismissOnPaste: Bool,
        present: (ScreenshotPreviewItemController, CGRect) -> Void
    ) -> UUID {
        let id = UUID()
        let displayID = screen.displayID
        let itemController = ScreenshotPreviewItemController(
            onHoverChange: { [weak self] hovering in
                self?.itemHoverChanged(id: id, hovering: hovering)
            },
            onManipulationChange: { [weak self] manipulating in
                self?.itemManipulationChanged(id: id, manipulating: manipulating)
            },
            onFrameChange: { [weak self] frame in
                self?.itemFrameChanged(id: id, frame: frame)
            },
            onDragRelease: { [weak self] outcome in
                self?.itemDragReleased(id: id, outcome: outcome)
            },
            onFileDragRequest: { [weak self] event, sourceView in
                self?.beginFileDrag(
                    id: id,
                    event: event,
                    sourceView: sourceView
                ) ?? false
            },
            onDismissed: { [weak self] in
                self?.itemDismissed(id: id)
            }
        )
        let item = StackItem(
            id: id,
            controller: itemController,
            screen: screen,
            naturalSize: naturalFrame.size
        )
        items.append(item)
        primaryItemIDs[displayID] = id
        stackCorners[displayID] = corner

        let hasHoveredItem = items.contains {
            $0.screen.displayID == displayID && hoveredItemIDs.contains($0.id)
        }
        let expanded = expandedDisplayIDs.contains(displayID) || hasHoveredItem
        if expanded {
            expandedDisplayIDs.insert(displayID)
        }
        let frames = targetFrames(on: displayID, expanded: expanded)
        if expanded {
            expandedTargetFrames[displayID] = frames
        }
        for existingItem in items where existingItem.id != id {
            if let frame = frames[existingItem.id] {
                existingItem.controller.setStackInteractionActive(expanded)
                existingItem.controller.arrangePreview(to: frame)
                existingItem.controller.restartAutoDismissal()
            }
        }
        itemController.setStackInteractionActive(expanded)
        present(itemController, frames[id] ?? naturalFrame)
        refreshExpandedPointerMonitoring()
        HotkeyManager.shared.setPreviewEscapeEnabled(true)
        if dismissOnPaste {
            markPasteDismissable(id)
        }
        return id
    }

    private func markPasteDismissable(_ id: UUID) {
        pasteDismissItemID = id
        pasteDismissChangeCount = NSPasteboard.general.changeCount
    }

    private func clearPasteDismissMark() {
        pasteDismissItemID = nil
        pasteDismissChangeCount = nil
    }

    private func itemHoverChanged(id: UUID, hovering: Bool) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let displayID = item.screen.displayID

        if hovering {
            hoveredItemIDs.insert(id)
            refreshQuickLookHotKey()
            if isCommandPressed {
                selectPrimaryItem(id, on: displayID)
            }
            let itemCount = items.count { $0.screen.displayID == displayID }
            guard itemCount > 1 else { return }
            collapseTasks[displayID]?.cancel()
            collapseTasks[displayID] = nil
            guard expandedDisplayIDs.insert(displayID).inserted else { return }
            layoutStack(on: displayID, expanded: true)
            return
        }

        hoveredItemIDs.remove(id)
        refreshQuickLookHotKey()
        let itemCount = items.count { $0.screen.displayID == displayID }
        guard itemCount > 1 else { return }
        scheduleCollapse(on: displayID)
    }

    private func itemManipulationChanged(id: UUID, manipulating: Bool) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let displayID = item.screen.displayID
        let itemCount = items.count { $0.screen.displayID == displayID }

        if manipulating {
            manipulatingItemIDs.insert(id)
            refreshQuickLookHotKey()
            guard itemCount > 1 else { return }
            collapseTasks[displayID]?.cancel()
            collapseTasks[displayID] = nil

            if isCommandPressed {
                selectPrimaryItem(id, on: displayID)
                expandedDisplayIDs.insert(displayID)
                let frames = targetFrames(on: displayID, expanded: true)
                expandedTargetFrames[displayID] = frames
                for stackItem in items where stackItem.screen.displayID == displayID {
                    stackItem.controller.setStackInteractionActive(true)
                }
                item.controller.setActiveDragReleaseBehavior(.screenCorners)
                startGroupDrag(primaryID: id, on: displayID)
                refreshExpandedPointerMonitoring()
            } else {
                if expandedDisplayIDs.insert(displayID).inserted {
                    layoutStack(on: displayID, expanded: true)
                }
                let restoreFrame = expandedTargetFrames[displayID]?[id]
                    ?? item.controller.currentPreviewFrame
                if let restoreFrame {
                    item.controller.setActiveDragReleaseBehavior(
                        .restore(restoreFrame)
                    )
                }
            }
        } else {
            manipulatingItemIDs.remove(id)
            refreshQuickLookHotKey()
            guard itemCount > 1 else { return }

            if let session = groupDragSessions[displayID],
               session.primaryID == id {
                guard !session.dismissesGroup else { return }
                groupDragSessions[displayID] = nil
                expandedDisplayIDs.remove(displayID)
                expandedTargetFrames[displayID] = nil
                groupPointerInsideDisplayIDs.remove(displayID)
                layoutStack(on: displayID, expanded: false)
                setGroupFollowers(false, primaryID: id, on: displayID)
                return
            }
            scheduleCollapse(on: displayID)
        }
    }

    private func itemDragReleased(id: UUID, outcome: PreviewDragReleaseOutcome) {
        guard let item = items.first(where: { $0.id == id }),
              var session = groupDragSessions[item.screen.displayID],
              session.primaryID == id else { return }

        switch outcome {
        case .dismissing:
            session.dismissesGroup = true
        case .settling(let frame):
            stackCorners[session.displayID] = PreviewStackCorner.nearest(
                to: frame,
                in: item.screen.visibleFrame
            )
        }
        groupDragSessions[session.displayID] = session
    }

    private func itemFrameChanged(id: UUID, frame: CGRect) {
        guard let item = items.first(where: { $0.id == id }),
              let session = groupDragSessions[item.screen.displayID],
              session.primaryID == id else { return }

        let elapsed = max(0, CACurrentMediaTime() - session.startedAt)
        let gatherProgress = CGFloat(1 - exp(-elapsed / 0.055))
        let primaryDelta = CGVector(
            dx: frame.minX - session.initialPrimaryFrame.minX,
            dy: frame.minY - session.initialPrimaryFrame.minY
        )

        for follower in items where
            follower.screen.displayID == session.displayID
                && follower.id != session.primaryID {
            guard let initialFrame = session.initialFrames[follower.id] else { continue }
            let movingInitialFrame = initialFrame.offsetBy(
                dx: primaryDelta.dx,
                dy: primaryDelta.dy
            )
            let stackedFrame = session.alignmentCorner.alignedFrame(
                for: follower.naturalSize,
                behind: frame
            )
            follower.controller.followGroup(
                to: CGRect(
                    x: movingInitialFrame.minX
                        + (stackedFrame.minX - movingInitialFrame.minX) * gatherProgress,
                    y: movingInitialFrame.minY
                        + (stackedFrame.minY - movingInitialFrame.minY) * gatherProgress,
                    width: follower.naturalSize.width,
                    height: follower.naturalSize.height
                )
            )
        }
    }

    private func beginFileDrag(
        id: UUID,
        event: NSEvent,
        sourceView: ScreenshotThumbnailClickView
    ) -> Bool {
        guard fileDragSession == nil,
              let selectedItem = items.first(where: { $0.id == id }),
              groupDragSessions[selectedItem.screen.displayID] == nil else { return false }

        let displayID = selectedItem.screen.displayID
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let dragsGroup = flags.contains(.command)
            && items.count(where: { $0.screen.displayID == displayID }) > 1
        if dragsGroup {
            selectPrimaryItem(id, on: displayID)
        }
        let draggedItems = dragsGroup ? orderedStack(on: displayID) : [selectedItem]
        guard !draggedItems.isEmpty else { return false }

        let descriptors = draggedItems.compactMap { item in
            item.controller.fileDragDescriptor.map { (item.id, $0) }
        }
        guard descriptors.count == draggedItems.count else { return false }

        let urls: [URL]
        do {
            urls = try draggedItems.map { try $0.controller.fileURLForDragging() }
        } catch {
            SnapLog.error(
                .capture,
                "preparing preview drag failed: \(error.localizedDescription)"
            )
            AppState.shared.showToast("Couldn't prepare capture for dragging")
            return false
        }

        let originalFrames = Dictionary(uniqueKeysWithValues: descriptors.map {
            ($0.0, $0.1.frame)
        })
        let compactSizes = Dictionary(uniqueKeysWithValues: descriptors.map {
            ($0.0, Self.compactFileDragSize(for: $0.1.frame.size))
        })
        let dragWindows = Dictionary(uniqueKeysWithValues: descriptors.map { id, descriptor in
            (
                id,
                PreviewFileDragWindow(
                    image: descriptor.image,
                    previewFrame: descriptor.frame,
                    scale: descriptor.scale
                )
            )
        })

        collapseTasks[displayID]?.cancel()
        collapseTasks[displayID] = nil
        for item in draggedItems {
            dragWindows[item.id]?.orderFrontRegardless()
        }
        for item in draggedItems {
            item.controller.setFileDragVisualActive(true)
        }

        let startedAt = CACurrentMediaTime()
        let session = FileDragSession(
            displayID: displayID,
            primaryID: id,
            itemIDs: draggedItems.map(\.id),
            originalFrames: originalFrames,
            compactSizes: compactSizes,
            alignmentCorner: stackCorners[displayID] ?? .bottomRight,
            dragWindows: dragWindows,
            startedAt: startedAt
        )
        fileDragSession = session

        guard let displayView = dragWindows[id]?.contentView else {
            completeFileDrag(session)
            return false
        }
        let follower = CursorFollower(
            displayView: displayView,
            cursor: NSEvent.mouseLocation,
            screenFrame: selectedItem.screen.frame,
            response: MotionSpec.cursorAttachmentFollowResponse
        ) { [weak self, weak session] sample in
            guard let session else { return }
            self?.updateFileDrag(session, sample: sample)
        }
        session.cursorFollower = follower
        follower.start()

        HotkeyManager.shared.setNativeFileDragActive(true)
        sourceView.beginFileDrag(
            urls: urls,
            event: event
        ) { [weak self, weak session] operation, cancelledWithEscape, dropPoint in
            HotkeyManager.shared.setNativeFileDragActive(false)
            guard let session else { return }
            self?.nativeFileDragEnded(
                session,
                operation: operation,
                cancelledWithEscape: cancelledWithEscape,
                dropPoint: dropPoint
            )
        }
        SnapLog.info(
            .capture,
            "preview file drag started with \(draggedItems.count) item(s)"
        )
        return true
    }

    private func updateFileDrag(
        _ session: FileDragSession,
        sample: CursorFollower.Sample
    ) {
        guard fileDragSession === session else { return }

        switch session.phase {
        case .following(let startedAt, let sourceFrames):
            let progress = animationProgress(
                since: startedAt,
                at: sample.timestamp,
                duration: MotionSpec.previewFileDragMorph
            )
            let targetFrames = fileDragTargetFrames(for: session, sample: sample)
            for id in session.itemIDs {
                guard let sourceFrame = sourceFrames[id],
                      let targetFrame = targetFrames[id] else { continue }
                let frame = interpolatedRect(
                    from: sourceFrame,
                    to: targetFrame,
                    progress: progress
                )
                session.currentFrames[id] = frame
                session.dragWindows[id]?.setPreviewFrame(frame)
            }

        case .restoring(let startedAt, let sourceFrames):
            let progress = animationProgress(
                since: startedAt,
                at: sample.timestamp,
                duration: MotionSpec.previewFileDragRestore
            )
            for id in session.itemIDs {
                guard let sourceFrame = sourceFrames[id],
                      let targetFrame = session.originalFrames[id] else { continue }
                let frame = interpolatedRect(
                    from: sourceFrame,
                    to: targetFrame,
                    progress: progress
                )
                session.currentFrames[id] = frame
                session.dragWindows[id]?.setPreviewFrame(frame)
            }
            if progress >= 1 {
                completeFileDrag(session)
            }

        case .dropping(let startedAt, let sourceFrames, let target):
            let progress = animationProgress(
                since: startedAt,
                at: sample.timestamp,
                duration: MotionSpec.previewFileDragDropFade
            )
            let targetFrame = CGRect(origin: target, size: .zero)
            for id in session.itemIDs {
                guard let sourceFrame = sourceFrames[id],
                      let window = session.dragWindows[id] else { continue }
                let frame = interpolatedRect(
                    from: sourceFrame,
                    to: targetFrame,
                    progress: progress
                )
                session.currentFrames[id] = frame
                window.setPreviewFrame(frame)
                window.alphaValue = 1 - progress
            }
            if progress >= 1 {
                dismissDroppedFileDrag(session)
            }

        case .fading:
            break
        }
    }

    private func nativeFileDragEnded(
        _ session: FileDragSession,
        operation: NSDragOperation,
        cancelledWithEscape: Bool,
        dropPoint: CGPoint
    ) {
        session.nativeDragEnded = true
        guard fileDragSession === session,
              case .following = session.phase else { return }
        if cancelledWithEscape {
            fadeDroppedFileDrag(session)
            SnapLog.info(.capture, "preview file drag cancelled with Escape and dismissed")
            return
        }
        if !operation.isEmpty, !AppSettings.shared.restorePreviewAfterDrop {
            shrinkDroppedFileDrag(session, toward: dropPoint)
            SnapLog.info(.capture, "preview file drag completed and dismissed")
            return
        }
        session.phase = .restoring(
            startedAt: CACurrentMediaTime(),
            sourceFrames: session.currentFrames
        )
        let result = operation.isEmpty ? "cancelled" : "completed"
        SnapLog.info(.capture, "preview file drag \(result)")
    }

    private func shrinkDroppedFileDrag(
        _ session: FileDragSession,
        toward target: CGPoint
    ) {
        guard fileDragSession === session else { return }
        session.phase = .dropping(
            startedAt: CACurrentMediaTime(),
            sourceFrames: session.currentFrames,
            target: target
        )
    }

    private func fadeDroppedFileDrag(_ session: FileDragSession) {
        guard fileDragSession === session else { return }
        switch session.phase {
        case .dropping, .fading:
            return
        case .following, .restoring:
            break
        }
        session.phase = .fading
        session.cursorFollower?.stop()
        session.cursorFollower = nil

        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionSpec.previewFileDragDropFade
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for window in session.dragWindows.values {
                window.animator().alphaValue = 0
            }
        } completionHandler: { [weak self, weak session] in
            Task { @MainActor [weak self, weak session] in
                guard let session else { return }
                self?.dismissDroppedFileDrag(session)
            }
        }
    }

    private func dismissDroppedFileDrag(_ session: FileDragSession) {
        guard fileDragSession === session else { return }
        session.cursorFollower?.stop()
        session.cursorFollower = nil
        fileDragSession = nil

        let draggedControllers = session.itemIDs.compactMap { id in
            items.first(where: { $0.id == id })?.controller
        }
        for window in session.dragWindows.values {
            window.orderOut(nil)
        }
        for controller in draggedControllers {
            controller.dismissAfterFileDrag()
        }
    }

    private func completeFileDrag(_ session: FileDragSession) {
        guard fileDragSession === session else { return }
        session.cursorFollower?.stop()
        session.cursorFollower = nil
        fileDragSession = nil

        for id in session.itemIDs {
            items.first(where: { $0.id == id })?
                .controller.setFileDragVisualActive(false)
            session.dragWindows[id]?.orderOut(nil)
        }

        let stackIsActive = items.contains {
            $0.screen.displayID == session.displayID
                && (hoveredItemIDs.contains($0.id)
                    || manipulatingItemIDs.contains($0.id))
        }
        if expandedDisplayIDs.contains(session.displayID), !stackIsActive {
            scheduleCollapse(on: session.displayID)
        }
    }

    private func fileDragTargetFrames(
        for session: FileDragSession,
        sample: CursorFollower.Sample
    ) -> [UUID: CGRect] {
        guard let primarySize = session.compactSizes[session.primaryID] else { return [:] }
        let primaryFrame = CursorAttachmentLayout.frame(
            size: primarySize,
            cursor: sample.cursor,
            screenFrame: sample.screenFrame
        )
        var frames = [session.primaryID: primaryFrame]
        for id in session.itemIDs where id != session.primaryID {
            guard let size = session.compactSizes[id] else { continue }
            frames[id] = session.alignmentCorner.alignedFrame(
                for: size,
                behind: primaryFrame
            )
        }
        return frames
    }

    private static func compactFileDragSize(for size: CGSize) -> CGSize {
        let largestSide = max(size.width, size.height)
        guard largestSide > ScreenshotFeedbackStyle.previewFileDragMaximumSide else {
            return size
        }
        let scale = ScreenshotFeedbackStyle.previewFileDragMaximumSide / largestSide
        return CGSize(
            width: max(1, round(size.width * scale)),
            height: max(1, round(size.height * scale))
        )
    }

    private func animationProgress(
        since start: CFTimeInterval,
        at timestamp: CFTimeInterval,
        duration: CFTimeInterval
    ) -> CGFloat {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || duration <= 0 {
            return 1
        }
        let raw = CGFloat(min(1, max(0, (timestamp - start) / duration)))
        return ScreenshotFeedbackStyle.animationCurve.transform(raw)
    }

    private func interpolatedRect(
        from source: CGRect,
        to destination: CGRect,
        progress: CGFloat
    ) -> CGRect {
        func interpolate(_ start: CGFloat, _ end: CGFloat) -> CGFloat {
            start + (end - start) * progress
        }
        return CGRect(
            x: interpolate(source.minX, destination.minX),
            y: interpolate(source.minY, destination.minY),
            width: interpolate(source.width, destination.width),
            height: interpolate(source.height, destination.height)
        )
    }

    private func startGroupDrag(primaryID: UUID, on displayID: CGDirectDisplayID) {
        let stack = items.filter { $0.screen.displayID == displayID }
        guard let primary = stack.first(where: { $0.id == primaryID }),
              let primaryFrame = primary.controller.currentPreviewFrame else { return }
        let initialFrames = Dictionary(uniqueKeysWithValues: stack.compactMap { item in
            item.controller.currentPreviewFrame.map { (item.id, $0) }
        })
        groupDragSessions[displayID] = GroupDragSession(
            displayID: displayID,
            primaryID: primaryID,
            initialPrimaryFrame: primaryFrame,
            initialFrames: initialFrames,
            alignmentCorner: stackCorners[displayID] ?? .bottomRight,
            startedAt: CACurrentMediaTime()
        )
        setGroupFollowers(true, primaryID: primaryID, on: displayID)
        primary.controller.bringToFront()
    }

    private func setGroupFollowers(
        _ following: Bool,
        primaryID: UUID,
        on displayID: CGDirectDisplayID
    ) {
        for item in items where
            item.screen.displayID == displayID && item.id != primaryID {
            item.controller.setGroupFollower(following)
        }
    }

    private func scheduleCollapse(on displayID: CGDirectDisplayID) {
        collapseTasks[displayID]?.cancel()
        collapseTasks[displayID] = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: ScreenshotFeedbackStyle.previewStackCollapseDelay
            )
            guard !Task.isCancelled, let self else { return }
            guard self.fileDragSession?.displayID != displayID else { return }
            let isStackActive = self.items.contains {
                $0.screen.displayID == displayID
                    && (self.hoveredItemIDs.contains($0.id)
                        || self.manipulatingItemIDs.contains($0.id))
            }
            guard !isStackActive,
                  !self.groupPointerInsideDisplayIDs.contains(displayID) else { return }
            self.collapseTasks[displayID] = nil
            self.expandedDisplayIDs.remove(displayID)
            self.expandedTargetFrames[displayID] = nil
            self.groupPointerInsideDisplayIDs.remove(displayID)
            self.layoutStack(on: displayID, expanded: false)
        }
    }

    private func itemDismissed(id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let displayID = item.screen.displayID
        if let session = groupDragSessions[displayID],
           session.primaryID == id,
           session.dismissesGroup {
            dismissGroup(on: displayID, primaryID: id)
            return
        }
        removeItem(id: id)
    }

    private func dismissGroup(on displayID: CGDirectDisplayID, primaryID: UUID) {
        let group = items.filter { $0.screen.displayID == displayID }
        let ids = Set(group.map(\.id))
        items.removeAll { $0.screen.displayID == displayID }
        hoveredItemIDs.subtract(ids)
        manipulatingItemIDs.subtract(ids)
        refreshQuickLookHotKey()
        collapseTasks[displayID]?.cancel()
        collapseTasks[displayID] = nil
        expandedDisplayIDs.remove(displayID)
        expandedTargetFrames[displayID] = nil
        groupPointerInsideDisplayIDs.remove(displayID)
        groupDragSessions[displayID] = nil
        primaryItemIDs[displayID] = nil
        stackCorners[displayID] = nil

        if let pasteDismissItemID, ids.contains(pasteDismissItemID) {
            clearPasteDismissMark()
        }
        for item in group where item.id != primaryID {
            item.controller.dismissImmediatelyForGroup()
        }
        refreshExpandedPointerMonitoring()
        HotkeyManager.shared.setPreviewEscapeEnabled(!items.isEmpty)
    }

    private func removeItem(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let displayID = items[index].screen.displayID
        items.remove(at: index)
        hoveredItemIDs.remove(id)
        manipulatingItemIDs.remove(id)
        if pasteDismissItemID == id {
            clearPasteDismissMark()
        }
        refreshQuickLookHotKey()

        if primaryItemIDs[displayID] == id {
            primaryItemIDs[displayID] = items.last {
                $0.screen.displayID == displayID
            }?.id
        }

        let remainingCount = items.count { $0.screen.displayID == displayID }
        if remainingCount > 1 {
            layoutStack(
                on: displayID,
                expanded: expandedDisplayIDs.contains(displayID)
            )
        } else if remainingCount == 1 {
            collapseTasks[displayID]?.cancel()
            collapseTasks[displayID] = nil
            expandedDisplayIDs.remove(displayID)
            layoutStack(on: displayID, expanded: false)
        } else {
            collapseTasks[displayID]?.cancel()
            collapseTasks[displayID] = nil
            expandedDisplayIDs.remove(displayID)
            expandedTargetFrames[displayID] = nil
            groupPointerInsideDisplayIDs.remove(displayID)
            primaryItemIDs[displayID] = nil
            stackCorners[displayID] = nil
        }
        refreshExpandedPointerMonitoring()
        HotkeyManager.shared.setPreviewEscapeEnabled(!items.isEmpty)
    }

    private func layoutStack(on displayID: CGDirectDisplayID, expanded: Bool) {
        let frames = targetFrames(on: displayID, expanded: expanded)
        if expanded {
            expandedTargetFrames[displayID] = frames
        } else {
            expandedTargetFrames[displayID] = nil
            groupPointerInsideDisplayIDs.remove(displayID)
        }
        for item in items where item.screen.displayID == displayID {
            item.controller.setStackInteractionActive(expanded)
            if let frame = frames[item.id] {
                item.controller.arrangePreview(to: frame)
            }
        }
        refreshExpandedPointerMonitoring()
    }

    private func targetFrames(
        on displayID: CGDirectDisplayID,
        expanded: Bool
    ) -> [UUID: CGRect] {
        let stack = orderedStack(on: displayID)
        guard let screen = stack.last?.screen else { return [:] }

        return PreviewStackLayout.frames(
            for: stack.map {
                PreviewStackLayoutItem(id: $0.id, size: $0.naturalSize)
            },
            in: screen.visibleFrame,
            expanded: expanded,
            inset: ScreenshotFeedbackStyle.edgeInset,
            gap: ScreenshotFeedbackStyle.previewStackGap,
            preferredMaximumWidthRatio:
                ScreenshotFeedbackStyle.previewStackMaximumWidthRatio,
            targetAspectRatio:
                ScreenshotFeedbackStyle.previewStackTargetAspectRatio,
            corner: stackCorners[displayID] ?? .bottomRight
        )
    }

    private func orderedStack(on displayID: CGDirectDisplayID) -> [StackItem] {
        var stack = items.filter { $0.screen.displayID == displayID }
        guard let primaryID = primaryItemIDs[displayID],
              let index = stack.firstIndex(where: { $0.id == primaryID }) else {
            return stack
        }
        let primary = stack.remove(at: index)
        stack.append(primary)
        return stack
    }

    private func selectPrimaryItem(_ id: UUID, on displayID: CGDirectDisplayID) {
        guard groupDragSessions[displayID] == nil,
              primaryItemIDs[displayID] != id,
              let item = items.first(where: {
                  $0.id == id && $0.screen.displayID == displayID
              }) else { return }
        primaryItemIDs[displayID] = id
        item.controller.bringToFront()
    }

    private var isCommandPressed: Bool {
        CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand)
    }

    private func refreshQuickLookHotKey() {
        HotkeyManager.shared.setPreviewQuickLookEnabled(
            !hoveredItemIDs.isEmpty || !manipulatingItemIDs.isEmpty
        )
    }

    private func refreshExpandedPointerMonitoring() {
        guard !expandedDisplayIDs.isEmpty else {
            expandedPointerTimer?.invalidate()
            expandedPointerTimer = nil
            groupPointerInsideDisplayIDs.removeAll()
            return
        }
        if expandedPointerTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateExpandedPointerState()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            expandedPointerTimer = timer
        }
        updateExpandedPointerState()
    }

    private func updateExpandedPointerState() {
        let pointer = NSEvent.mouseLocation
        let commandPressed = isCommandPressed
        var currentInsideDisplayIDs: Set<CGDirectDisplayID> = []

        for displayID in expandedDisplayIDs {
            guard let frames = expandedTargetFrames[displayID],
                  let firstFrame = frames.values.first else { continue }
            let groupBounds = frames.values.dropFirst().reduce(firstFrame) {
                $0.union($1)
            }.insetBy(
                dx: -ScreenshotFeedbackStyle.previewStackGap / 2,
                dy: -ScreenshotFeedbackStyle.previewStackGap / 2
            )
            guard groupBounds.contains(pointer) else { continue }
            currentInsideDisplayIDs.insert(displayID)
            collapseTasks[displayID]?.cancel()
            collapseTasks[displayID] = nil

            if commandPressed,
               let item = orderedStack(on: displayID).reversed().first(where: {
                   $0.controller.currentPreviewFrame?.contains(pointer) == true
               }) {
                selectPrimaryItem(item.id, on: displayID)
            }
        }

        let exitedDisplayIDs = groupPointerInsideDisplayIDs
            .subtracting(currentInsideDisplayIDs)
        groupPointerInsideDisplayIDs = currentInsideDisplayIDs
        for displayID in exitedDisplayIDs {
            let stillActive = items.contains {
                $0.screen.displayID == displayID
                    && (hoveredItemIDs.contains($0.id)
                        || manipulatingItemIDs.contains($0.id))
            }
            if !stillActive {
                scheduleCollapse(on: displayID)
            }
        }
    }
}

private struct PreviewFileDragDescriptor {
    let image: CGImage
    let frame: CGRect
    let scale: CGFloat
}

private enum PreviewDragReleaseBehavior {
    case screenCorners
    case restore(CGRect)
}

private enum PreviewDragReleaseOutcome {
    case dismissing
    case settling(CGRect)
}

@MainActor
private final class ScreenshotPreviewItemController {
    private let onHoverChange: (Bool) -> Void
    private let onManipulationChange: (Bool) -> Void
    private let onFrameChange: (CGRect) -> Void
    private let onDragRelease: (PreviewDragReleaseOutcome) -> Void
    private let onFileDragRequest: (NSEvent, ScreenshotThumbnailClickView) -> Bool
    private let onDismissed: () -> Void
    private var window: ScreenshotPreviewWindow?
    private var interactionWindow: ScreenshotThumbnailInteractionWindow?
    private var dismissalTask: Task<Void, Never>?
    private var presentationID = 0
    private var isHoveringPreview = false
    private var isVideoPlaying = false
    private var isPreviewPinned = false
    private var isContextMenuOpen = false
    private var isPreviewManipulating = false
    private var previewMotionState: PreviewMotionState = .idle
    private var previewMotionFrame: CGRect?
    private var previewMotionScreen: NSScreen?
    private var previewDragUnconstrainedOrigin: CGPoint?
    private var previewDragTargetOrigin: CGPoint?
    private var previewInputVelocity = CGVector.zero
    private var previewMotionVelocity = CGVector.zero
    private var previewLastInputTimestamp: TimeInterval?
    private var previewLastDisplayTimestamp: CFTimeInterval?
    private var previewMotionDisplayLink: CADisplayLink?
    private var previewLocalScrollMonitor: Any?
    private var previewGlobalScrollMonitor: Any?
    private var isStackInteractionActive = false
    private var pendingArrangementFrame: CGRect?
    private var didNotifyDismissal = false
    private var isUserManipulating = false
    private var activeDragReleaseBehavior: PreviewDragReleaseBehavior = .screenCorners
    private var previewAction: PreviewAction?
    private var isRecordingPending = false
    /// A pending recording that finished before its interaction window was
    /// made: whether that window gets a save button.
    private var completedRecordingShowsSaveButton: Bool?
    private var isPreviewFormatConverting = false
    private var playbackFileLease: RecordingPreviewFileLease?
    private var fileDragImage: CGImage?
    private var cachedFileDragURL: URL?
    private var isFileDragVisualActive = false
    /// On its way into the editor: frozen, and not to be opened again.
    private var isOpeningInViewer = false
    private(set) var isRenaming = false
    private var isSavingRename = false
    private var renameSaveTask: Task<Void, Never>?
    private let renameSaveProgress = PreviewSaveProgress()
    private var savedFileURL: URL?

    init(
        onHoverChange: @escaping (Bool) -> Void,
        onManipulationChange: @escaping (Bool) -> Void,
        onFrameChange: @escaping (CGRect) -> Void,
        onDragRelease: @escaping (PreviewDragReleaseOutcome) -> Void,
        onFileDragRequest: @escaping (NSEvent, ScreenshotThumbnailClickView) -> Bool,
        onDismissed: @escaping () -> Void
    ) {
        self.onHoverChange = onHoverChange
        self.onManipulationChange = onManipulationChange
        self.onFrameChange = onFrameChange
        self.onDragRelease = onDragRelease
        self.onFileDragRequest = onFileDragRequest
        self.onDismissed = onDismissed
    }

    var currentPreviewFrame: CGRect? {
        previewMotionFrame ?? interactionWindow?.frame
    }

    func previewShadowPreferenceDidChange() {
        window?.previewShadowPreferenceDidChange()
    }

    var fileDragDescriptor: PreviewFileDragDescriptor? {
        guard !isUserManipulating,
              !isRenaming,
              !isFileDragVisualActive,
              previewAction != nil,
              let image = fileDragImage,
              let frame = currentPreviewFrame,
              let previewWindow = window,
              previewWindow.isVisible else { return nil }
        let scale = previewMotionScreen?.backingScaleFactor
            ?? previewWindow.screen?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
        return PreviewFileDragDescriptor(image: image, frame: frame, scale: scale)
    }

    func fileURLForDragging() throws -> URL {
        if let cachedFileDragURL,
           FileManager.default.fileExists(atPath: cachedFileDragURL.path) {
            return cachedFileDragURL
        }
        guard let previewAction else {
            throw PreviewFileDragError.contentUnavailable
        }
        let url = try fileURL(for: previewAction)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PreviewFileDragError.contentUnavailable
        }
        cachedFileDragURL = url
        return url
    }

    func setFileDragVisualActive(_ active: Bool) {
        guard isFileDragVisualActive != active else { return }
        isFileDragVisualActive = active

        if active {
            if case .presenting = previewMotionState,
               let previewWindow = window {
                let frame = previewWindow.currentPreviewFrame
                previewWindow.movePreview(to: frame)
                syncPresentingPreviewFrame(frame, previewWindow: previewWindow)
            }
            dismissalTask?.cancel()
            dismissalTask = nil
            if case .arranging(let targetOrigin) = previewMotionState,
               let frame = previewMotionFrame {
                pendingArrangementFrame = CGRect(
                    origin: targetOrigin,
                    size: frame.size
                )
            }
            stopPreviewMotionDisplayLink()
            previewMotionState = .idle
            previewMotionVelocity = .zero
            isPreviewManipulating = true
            window?.hidePreviewControlsImmediately()
            interactionWindow?.setFileDragging(true)
            window?.alphaValue = 0
            return
        }

        window?.alphaValue = 1
        interactionWindow?.setHoverEnabled(true)
        interactionWindow?.setFileDragging(false)
        interactionWindow?.refreshHoverState()
        isPreviewManipulating = false
        if let pendingFrame = pendingArrangementFrame {
            pendingArrangementFrame = nil
            arrangePreview(to: pendingFrame)
        } else if let previewWindow = window,
                  !isHoveringPreview,
                  !isVideoPlaying,
                  !isPreviewPinned,
                  !isContextMenuOpen,
                  !isStackInteractionActive {
            scheduleHoldDismissal(
                of: previewWindow,
                presentationID: presentationID
            )
        }
    }

    func dismissAfterFileDrag() {
        isFileDragVisualActive = false
        guard let previewWindow = window else {
            notifyDismissedIfNeeded()
            return
        }
        dismiss(previewWindow, presentationID: presentationID)
    }

    @discardableResult
    func dismissIfPresented() -> Bool {
        if isRenaming {
            finishRename()
            return true
        }
        guard let window, window.isVisible else { return false }
        fadeOut(window, presentationID: presentationID)
        return true
    }

    @discardableResult
    func quickLookIfPresented() -> Bool {
        guard let action = previewAction,
              let window,
              window.isVisible,
              interactionWindow != nil,
              !isFileDragVisualActive else { return false }
        quickLook(
            action,
            previewWindow: window,
            presentationID: presentationID
        )
        return true
    }

    func restartAutoDismissal() {
        guard let window, window.isVisible else { return }
        scheduleHoldDismissal(
            of: window,
            presentationID: presentationID
        )
    }

    func setStackInteractionActive(_ active: Bool) {
        guard isStackInteractionActive != active else { return }
        isStackInteractionActive = active
        if active {
            dismissalTask?.cancel()
            dismissalTask = nil
        } else if let window,
                  !isHoveringPreview,
                  !isVideoPlaying,
                  !isPreviewPinned,
                  !isContextMenuOpen,
                  !isPreviewManipulating {
            scheduleHoldDismissal(
                of: window,
                presentationID: presentationID
            )
        }
    }

    func setActiveDragReleaseBehavior(_ behavior: PreviewDragReleaseBehavior) {
        activeDragReleaseBehavior = behavior
    }

    func bringToFront() {
        window?.orderFrontRegardless()
        interactionWindow?.orderFrontRegardless()
    }

    func setGroupFollower(_ following: Bool) {
        if following {
            window?.hidePreviewControlsImmediately()
        }
        interactionWindow?.setGroupFollower(following)
    }

    func followGroup(to frame: CGRect) {
        guard let previewWindow = window,
              interactionWindow != nil else {
            pendingArrangementFrame = frame
            return
        }
        pendingArrangementFrame = nil
        stopPreviewMotionDisplayLink()
        previewMotionState = .idle
        previewMotionVelocity = .zero
        isPreviewManipulating = false
        interactionWindow?.setHoverEnabled(true)
        applyPreviewMotionFrame(frame, previewWindow: previewWindow)
    }

    func dismissImmediatelyForGroup() {
        guard let previewWindow = window else { return }
        dismiss(previewWindow, presentationID: presentationID)
    }

    func arrangePreview(to frame: CGRect) {
        if isFileDragVisualActive {
            pendingArrangementFrame = frame
            return
        }
        guard let previewWindow = window,
              interactionWindow != nil else {
            pendingArrangementFrame = frame
            return
        }

        switch previewMotionState {
        case .presenting, .dragging, .settling, .dismissing:
            pendingArrangementFrame = frame
            return
        case .arranging:
            previewMotionState = .arranging(targetOrigin: frame.origin)
            startPreviewMotionDisplayLink(for: previewWindow)
            return
        case .idle:
            break
        }

        guard let currentFrame = previewMotionFrame else {
            applyPreviewMotionFrame(frame, previewWindow: previewWindow)
            return
        }
        guard hypot(
            frame.minX - currentFrame.minX,
            frame.minY - currentFrame.minY
        ) > ScreenshotFeedbackStyle.previewSettlePositionTolerance else {
            applyPreviewMotionFrame(frame, previewWindow: previewWindow)
            return
        }

        dismissalTask?.cancel()
        dismissalTask = nil
        isPreviewManipulating = true
        previewMotionVelocity = .zero
        previewMotionState = .arranging(targetOrigin: frame.origin)
        startPreviewMotionDisplayLink(for: previewWindow)
    }

    /// `shown` is what the thumbnail draws (the top of a long page); the
    /// whole `image` is what it opens, saves and drags.
    func present(
        _ image: CGImage,
        showing shown: CGImage? = nil,
        fileNameStem: String,
        from sourceFrame: CGRect,
        on preferredScreen: NSScreen? = nil,
        destinationFrame: CGRect? = nil,
        showsSaveButton: Bool = true,
        savedFileURL: URL? = nil,
        feedbackTrace: ScreenshotFeedbackTrace? = nil
    ) {
        presentContent(
            shown ?? image,
            action: .image(image, fileNameStem: fileNameStem),
            playbackURL: nil,
            videoDuration: nil,
            from: sourceFrame,
            on: preferredScreen,
            destinationFrame: destinationFrame,
            showsSaveButton: showsSaveButton,
            savedFileURL: savedFileURL,
            feedbackTrace: feedbackTrace
        )
    }

    func presentVideo(
        _ thumbnail: CGImage,
        videoURL: URL,
        duration: TimeInterval,
        from sourceFrame: CGRect,
        on preferredScreen: NSScreen? = nil,
        destinationFrame: CGRect? = nil,
        showsSaveButton: Bool = true
    ) {
        presentContent(
            thumbnail,
            action: .video(videoURL),
            playbackURL: videoURL.pathExtension.lowercased() == RecordingFormat.gif.rawValue
                ? nil
                : videoURL,
            videoDuration: duration,
            from: sourceFrame,
            on: preferredScreen,
            destinationFrame: destinationFrame,
            showsSaveButton: showsSaveButton,
            savedFileURL: showsSaveButton ? nil : videoURL
        )
    }

    func presentPendingRecording(
        _ thumbnail: CGImage,
        duration: TimeInterval,
        from sourceFrame: CGRect,
        on preferredScreen: NSScreen? = nil,
        destinationFrame: CGRect? = nil,
        convertsToGIF: Bool,
        flightBeginTime: CFTimeInterval?
    ) {
        presentContent(
            thumbnail,
            action: nil,
            playbackURL: nil,
            videoDuration: duration,
            from: sourceFrame,
            on: preferredScreen,
            destinationFrame: destinationFrame,
            showsSaveButton: false,
            isRecordingPending: true,
            pendingLabel: convertsToGIF ? "Converting to gif" : nil,
            flightBeginTime: flightBeginTime
        )
    }

    /// False when this preview isn't waiting on a recording any more.
    func attachRecordingPlayback(lease: RecordingPreviewFileLease) -> Bool {
        guard isRecordingPending, let previewWindow = window else { return false }
        playbackFileLease?.markPreviewDismissed()
        playbackFileLease = lease
        previewWindow.attachPlayback(lease.url)
        return true
    }

    @discardableResult
    func completeRecordingPreview(finalURL: URL, showsSaveButton: Bool) -> Bool {
        guard isRecordingPending, let previewWindow = window else { return false }
        isRecordingPending = false
        completedRecordingShowsSaveButton = showsSaveButton
        // A GIF plays from its MP4 (attached while it converted), not itself.
        if finalURL.pathExtension.lowercased() != RecordingFormat.gif.rawValue {
            previewWindow.attachPlayback(finalURL)
        }
        previewAction = .video(finalURL)
        savedFileURL = showsSaveButton ? nil : finalURL
        cachedFileDragURL = nil
        interactionWindow?.setDownloadEnabled(showsSaveButton)
        previewWindow.completeRecordingPreview(showsSaveButton: showsSaveButton)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + ScreenshotFeedbackStyle.previewControlFadeDuration
        ) { [weak self, weak previewWindow] in
            guard let self,
                  let previewWindow,
                  self.window === previewWindow else { return }
            let frame = previewWindow.currentPreviewFrame
            previewWindow.updateChromeLayout(for: frame)
            if let chromeLayout = previewWindow.chromeLayout {
                self.interactionWindow?.updateChromeLayout(chromeLayout)
            }
        }
        if !isHoveringPreview,
           !isVideoPlaying,
           !isPreviewPinned,
           !isContextMenuOpen,
           !isPreviewManipulating {
            scheduleHoldDismissal(
                of: previewWindow,
                presentationID: presentationID
            )
        }
        return true
    }

    private func presentContent(
        _ image: CGImage,
        action: PreviewAction?,
        playbackURL: URL?,
        videoDuration: TimeInterval?,
        from sourceFrame: CGRect,
        on preferredScreen: NSScreen?,
        destinationFrame: CGRect?,
        showsSaveButton: Bool,
        savedFileURL: URL? = nil,
        isRecordingPending: Bool = false,
        pendingLabel: String? = nil,
        flightBeginTime: CFTimeInterval? = nil,
        feedbackTrace: ScreenshotFeedbackTrace? = nil
    ) {
        let normalizedSourceFrame = sourceFrame.standardized
        guard normalizedSourceFrame.width >= 1,
              normalizedSourceFrame.height >= 1,
              let transition = ScreenshotFeedbackStyle.transition(
                from: normalizedSourceFrame,
                aspectRatio: CGFloat(image.width) / CGFloat(max(1, image.height)),
                on: preferredScreen
              ) else { return }
        let settledFrame = destinationFrame ?? transition.destinationFrame

        presentationID += 1
        let currentPresentationID = presentationID
        dismissalTask?.cancel()
        dismissalTask = nil
        isHoveringPreview = false
        isVideoPlaying = false
        isPreviewPinned = false
        isContextMenuOpen = false
        didNotifyDismissal = false
        previewAction = action
        self.savedFileURL = savedFileURL
        self.isRecordingPending = isRecordingPending
        completedRecordingShowsSaveButton = nil
        isPreviewFormatConverting = false
        self.playbackFileLease?.markPreviewDismissed()
        self.playbackFileLease = nil
        fileDragImage = image
        cachedFileDragURL = nil
        isFileDragVisualActive = false
        stopPreviewMotion()
        window?.stopPlayback()
        window?.orderOut(nil)
        interactionWindow?.orderOut(nil)
        interactionWindow = nil

        let previewWindow = ScreenshotPreviewWindow(
            screen: transition.screen,
            image: image,
            sourceFrame: transition.sourceFrame,
            videoURL: playbackURL,
            videoDuration: videoDuration,
            isRecordingPending: isRecordingPending,
            pendingLabel: pendingLabel
        )
        if !showsSaveButton {
            previewWindow.fadeOutDownloadButton()
        }
        previewWindow.onPlaybackStateChange = { [weak self, weak previewWindow] isPlaying in
            guard let self, let previewWindow else { return }
            self.setVideoPlaying(
                isPlaying,
                previewWindow: previewWindow,
                presentationID: currentPresentationID
            )
        }
        window = previewWindow
        previewWindow.orderFrontRegardless()
        // Set off now for a shared start time, held on the flashed source
        // frame until then.
        if let flightBeginTime {
            previewWindow.animate(
                to: settledFrame,
                duration: transition.duration,
                beginTime: flightBeginTime
            )
        }
        // Wait until AppKit has committed the flashed source frame so the
        // transition is visible from its first frame.
        DispatchQueue.main.asyncAfter(
            deadline: .now() + ScreenshotFeedbackStyle.flashLeadInDuration
        ) { [weak self, weak previewWindow] in
            guard let self,
                  let previewWindow,
                  self.presentationID == currentPresentationID else { return }
            feedbackTrace?.mark(.cornerAnimationStart)
            if flightBeginTime == nil {
                previewWindow.animate(
                    to: settledFrame,
                    duration: transition.duration
                )
            }
            self.scheduleInteractionWindow(
                over: settledFrame,
                after: 0,
                videoDuration: videoDuration,
                showsSaveButton: showsSaveButton,
                previewWindow: previewWindow,
                presentationID: currentPresentationID
            )
            self.scheduleDismissal(
                of: previewWindow,
                after: transition.duration,
                presentationID: currentPresentationID
            )
        }
    }

    private func scheduleDismissal(
        of previewWindow: ScreenshotPreviewWindow,
        after delay: CFTimeInterval,
        presentationID: Int
    ) {
        scheduleHoldDismissal(
            of: previewWindow,
            presentationID: presentationID,
            additionalDelay: delay
        )
    }

    /// Auto-dismiss after the thumbnail hold. Cancelled while the cursor is
    /// over the preview so the user can decide without racing the timer.
    private func scheduleHoldDismissal(
        of previewWindow: ScreenshotPreviewWindow,
        presentationID: Int,
        additionalDelay: CFTimeInterval = 0
    ) {
        dismissalTask?.cancel()
        guard !isPreviewPinned,
              !isRenaming,
              !isContextMenuOpen,
              !isStackInteractionActive,
              !isPreviewManipulating,
              !isPreviewFormatConverting,
              !isRecordingPending else {
            dismissalTask = nil
            return
        }
        dismissalTask = Task { @MainActor [weak self, weak previewWindow] in
            let totalNanoseconds =
                UInt64(additionalDelay * 1_000_000_000)
                + ScreenshotFeedbackStyle.previewHoldDuration
            try? await Task.sleep(nanoseconds: totalNanoseconds)
            guard !Task.isCancelled,
                  let self,
                  let previewWindow,
                  self.presentationID == presentationID,
                  self.window === previewWindow else { return }

            // Hover or playback can win a race against cancellation; stay up
            // until the pointer leaves or playback pauses/finishes.
            guard !self.isHoveringPreview,
                  !self.isRenaming,
                  !self.isVideoPlaying,
                  !self.isPreviewPinned,
                  !self.isContextMenuOpen,
                  !self.isPreviewFormatConverting,
                  !self.isRecordingPending else {
                self.dismissalTask = nil
                return
            }

            self.dismissalTask = nil
            self.fadeOut(previewWindow, presentationID: presentationID)
        }
    }

    private func setPreviewHovered(
        _ hovering: Bool,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow else { return }

        isHoveringPreview = hovering
        onHoverChange(hovering)
        previewWindow.setPreviewControlsVisible(hovering || isRenaming)
        if hovering {
            dismissalTask?.cancel()
            dismissalTask = nil
        } else if !isVideoPlaying,
                  !isPreviewPinned,
                  !isContextMenuOpen,
                  !isPreviewManipulating {
            scheduleHoldDismissal(
                of: previewWindow,
                presentationID: presentationID
            )
        }
    }

    private func setVideoPlaying(
        _ isPlaying: Bool,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow else { return }

        isVideoPlaying = isPlaying
        if isPlaying {
            dismissalTask?.cancel()
            dismissalTask = nil
        } else if !isHoveringPreview,
                  !isPreviewPinned,
                  !isContextMenuOpen,
                  !isPreviewManipulating {
            scheduleHoldDismissal(
                of: previewWindow,
                presentationID: presentationID
            )
        }
    }

    @discardableResult
    private func togglePreviewPin(
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) -> Bool {
        guard self.presentationID == presentationID,
              window === previewWindow else { return false }

        isPreviewPinned.toggle()
        if isPreviewPinned {
            dismissalTask?.cancel()
            dismissalTask = nil
        } else if !isHoveringPreview,
                  !isVideoPlaying,
                  !isContextMenuOpen,
                  !isPreviewManipulating {
            scheduleHoldDismissal(
                of: previewWindow,
                presentationID: presentationID
            )
        }
        return isPreviewPinned
    }

    private func setContextMenuOpen(
        _ isOpen: Bool,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow,
              interactionWindow != nil else { return }

        isContextMenuOpen = isOpen
        if isOpen {
            dismissalTask?.cancel()
            dismissalTask = nil
        } else if !isPreviewPinned,
                  !isHoveringPreview,
                  !isVideoPlaying,
                  !isPreviewManipulating {
            scheduleHoldDismissal(
                of: previewWindow,
                presentationID: presentationID
            )
        }
    }

    private func scheduleInteractionWindow(
        over frame: CGRect,
        after delay: CFTimeInterval,
        videoDuration: TimeInterval?,
        showsSaveButton: Bool,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay
        ) { [weak self, weak previewWindow] in
            guard let self,
                  let previewWindow,
                  self.presentationID == presentationID,
                  self.window === previewWindow else { return }

            let currentFrame = previewWindow.currentPreviewFrame
            previewWindow.updateChromeLayout(for: currentFrame)
            guard let chromeLayout = previewWindow.chromeLayout else { return }
            let videoPlaybackMenu: PreviewVideoPlaybackMenu? = {
                guard previewWindow.hasVideoPlayback,
                      let videoDuration else { return nil }
                let totalSeconds = Int(videoDuration.rounded())
                let durationLabel = MeasurementPillLayout.durationLabel(
                    totalSeconds: totalSeconds
                )
                return PreviewVideoPlaybackMenu(
                    playTitle: "Play (\(durationLabel))",
                    isAvailable: { [weak self, weak previewWindow] in
                        guard let self,
                              let previewWindow,
                              self.presentationID == presentationID,
                              self.window === previewWindow else { return false }
                        return !self.isRecordingPending
                            && !self.isPreviewFormatConverting
                    },
                    isPlaying: { [weak self, weak previewWindow] in
                        guard let self,
                              let previewWindow,
                              self.presentationID == presentationID,
                              self.window === previewWindow else { return false }
                        return self.isVideoPlaying
                    }
                )
            }()
            let recordingConversionMenu: PreviewRecordingConversionMenu? =
                videoDuration.map { _ in
                    PreviewRecordingConversionMenu(
                        availableFormats: { [weak self, weak previewWindow] in
                            guard let self,
                                  let previewWindow,
                                  self.presentationID == presentationID,
                                  self.window === previewWindow,
                                  !self.isRecordingPending,
                                  !self.isPreviewFormatConverting,
                                  let currentFormat = self.previewAction?
                                    .recordingFormat else { return [] }
                            return RecordingFormat.allCases.filter {
                                $0 != currentFormat
                            }
                        },
                        onConvert: { [weak self, weak previewWindow] format in
                            guard let self, let previewWindow else { return }
                            self.convertRecording(
                                to: format,
                                previewWindow: previewWindow,
                                presentationID: presentationID
                            )
                        }
                    )
                }
            let interactionWindow = ScreenshotThumbnailInteractionWindow(
                frame: currentFrame,
                chromeLayout: chromeLayout,
                videoPlaybackMenu: videoPlaybackMenu,
                recordingConversionMenu: recordingConversionMenu,
                onTogglePlayback: { [weak previewWindow] in
                    previewWindow?.togglePlayback()
                },
                onClick: { [weak self, weak previewWindow] in
                    guard let self,
                          let previewWindow,
                          let action = self.previewAction else { return }
                    self.open(
                        action,
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                },
                onDownload: { [weak self, weak previewWindow] in
                    guard let self,
                          let previewWindow,
                          let action = self.previewAction else { return }
                    self.saveToDownloads(
                        action,
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                },
                onMiddleClick: { [weak self, weak previewWindow] shouldSave in
                    guard let self, let previewWindow else { return }
                    guard let action = self.previewAction else {
                        self.fadeOut(previewWindow, presentationID: presentationID)
                        return
                    }
                    self.handleMiddleClick(
                        action,
                        shouldSave: shouldSave,
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                },
                onOpenInPreview: { [weak self, weak previewWindow] in
                    guard let self,
                          let previewWindow,
                          let action = self.previewAction else { return }
                    self.openInPreview(
                        action,
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                },
                onShare: { [weak self, weak previewWindow] in
                    guard let self,
                          let previewWindow,
                          let action = self.previewAction else { return }
                    self.share(
                        action,
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                },
                onQuickLook: { [weak self, weak previewWindow] in
                    guard let self,
                          let previewWindow,
                          let action = self.previewAction else { return }
                    self.quickLook(
                        action,
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                },
                onClose: { [weak self, weak previewWindow] in
                    guard let self, let previewWindow else { return }
                    self.fadeOut(
                        previewWindow,
                        presentationID: presentationID
                    )
                },
                isPinned: { [weak self, weak previewWindow] in
                    guard let self,
                          let previewWindow,
                          self.presentationID == presentationID,
                          self.window === previewWindow,
                          self.previewAction != nil else { return false }
                    return self.isPreviewPinned
                },
                onTogglePin: { [weak self, weak previewWindow] in
                    guard let self, let previewWindow else { return false }
                    return self.togglePreviewPin(
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                },
                onContextMenuOpenChange: { [weak self, weak previewWindow] isOpen in
                    guard let self, let previewWindow else { return }
                    self.setContextMenuOpen(
                        isOpen,
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                },
                onTrackpadGesture: { [weak self, weak previewWindow] gesture in
                    guard let self, let previewWindow else { return }
                    self.handlePreviewTrackpadGesture(
                        gesture,
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                },
                onFileDragRequest: { [weak self, weak previewWindow] event, sourceView in
                    guard let self,
                          let previewWindow,
                          self.presentationID == presentationID,
                          self.window === previewWindow else { return false }
                    return self.onFileDragRequest(event, sourceView)
                },
                onHoverChange: { [weak self, weak previewWindow] hovering in
                    guard let self, let previewWindow else { return }
                    self.setPreviewHovered(
                        hovering,
                        previewWindow: previewWindow,
                        presentationID: presentationID
                    )
                }
            )
            if !(self.completedRecordingShowsSaveButton ?? showsSaveButton) {
                interactionWindow.setDownloadEnabled(false)
            }
            self.interactionWindow = interactionWindow
            self.previewMotionFrame = currentFrame
            self.previewMotionScreen = previewWindow.screen
                ?? ScreenGeometry.screen(for: currentFrame)
            self.previewMotionState = .presenting(targetFrame: frame)
            interactionWindow.setHoverEnabled(
                self.isNearPreviewDestination(currentFrame, targetFrame: frame)
            )
            interactionWindow.orderFrontRegardless()
            self.startPreviewMotionDisplayLink(for: previewWindow)
            if let pendingFrame = self.pendingArrangementFrame {
                self.pendingArrangementFrame = nil
                self.arrangePreview(to: pendingFrame)
            }
        }
    }

    private func convertRecording(
        to targetFormat: RecordingFormat,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow,
              !isRecordingPending,
              !isPreviewFormatConverting,
              case .video(let sourceURL) = previewAction,
              previewAction?.recordingFormat != targetFormat else { return }

        isPreviewFormatConverting = true
        dismissalTask?.cancel()
        dismissalTask = nil
        previewWindow.beginFormatConversion(to: targetFormat)
        let convertingFrame = previewWindow.currentPreviewFrame
        previewWindow.updateChromeLayout(for: convertingFrame)
        if let chromeLayout = previewWindow.chromeLayout {
            interactionWindow?.updateChromeLayout(chromeLayout)
        }

        let settings = AppSettings.shared
        let destinationFolder = URL(
            fileURLWithPath: settings.recordingSaveFolderPath,
            isDirectory: true
        )
        let framesPerSecond = settings.recordingFrameRate.rawValue

        Task { @MainActor [weak self, weak previewWindow] in
            do {
                let outcome = try await RecordingFormatConversionService.convertCopy(
                    sourceURL: sourceURL,
                    to: targetFormat,
                    destinationFolder: destinationFolder,
                    framesPerSecond: framesPerSecond
                )
                SnapLog.info(
                    .capture,
                    "recording converted to \(outcome.convertedURL.lastPathComponent)"
                )
                AppState.shared.showToast("Converted to \(targetFormat.displayName)")
            } catch {
                SnapLog.error(
                    .capture,
                    "recording conversion failed: \(error.localizedDescription)"
                )
                AppState.shared.showToast(
                    "Couldn't convert to \(targetFormat.displayName)"
                )
            }

            guard let self,
                  let previewWindow,
                  self.presentationID == presentationID,
                  self.window === previewWindow else { return }
            self.isPreviewFormatConverting = false
            previewWindow.completeFormatConversion()
            DispatchQueue.main.asyncAfter(
                deadline: .now() + ScreenshotFeedbackStyle.previewControlFadeDuration
            ) { [weak self, weak previewWindow] in
                guard let self,
                      let previewWindow,
                      self.presentationID == presentationID,
                      self.window === previewWindow else { return }
                let frame = previewWindow.currentPreviewFrame
                previewWindow.updateChromeLayout(for: frame)
                if let chromeLayout = previewWindow.chromeLayout {
                    self.interactionWindow?.updateChromeLayout(chromeLayout)
                }
            }
            if !self.isHoveringPreview,
               !self.isVideoPlaying,
               !self.isPreviewPinned,
               !self.isContextMenuOpen,
               !self.isPreviewManipulating {
                self.scheduleHoldDismissal(
                    of: previewWindow,
                    presentationID: presentationID
                )
            }
        }
    }

    private func handlePreviewTrackpadGesture(
        _ gesture: PreviewTrackpadGesture,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow,
              interactionWindow != nil else { return }

        switch gesture {
        case .began(let timestamp):
            beginPreviewDrag(
                at: timestamp,
                previewWindow: previewWindow
            )

        case .changed(let translation, let timestamp):
            updatePreviewDrag(
                by: translation,
                at: timestamp,
                previewWindow: previewWindow
            )

        case .ended(let cancelled, let timestamp):
            endPreviewDrag(
                cancelled: cancelled,
                at: timestamp,
                previewWindow: previewWindow,
                presentationID: presentationID
            )
        }
    }

    private func beginPreviewDrag(
        at timestamp: TimeInterval,
        previewWindow: ScreenshotPreviewWindow
    ) {
        guard let interactionWindow else { return }

        if case .presenting = previewMotionState {
            let frame = previewWindow.currentPreviewFrame
            previewWindow.movePreview(to: frame)
            syncPresentingPreviewFrame(frame, previewWindow: previewWindow)
        }
        interactionWindow.setHoverEnabled(true)

        dismissalTask?.cancel()
        dismissalTask = nil
        isPreviewManipulating = true

        let currentFrame = previewMotionFrame ?? interactionWindow.frame
        previewMotionFrame = currentFrame
        previewMotionScreen = previewMotionScreen
            ?? previewWindow.screen
            ?? ScreenGeometry.screen(for: currentFrame)
        previewDragUnconstrainedOrigin = currentFrame.origin
        previewDragTargetOrigin = currentFrame.origin
        previewInputVelocity = .zero
        previewMotionVelocity = .zero
        previewLastInputTimestamp = timestamp
        previewMotionState = .dragging
        activeDragReleaseBehavior = isStackInteractionActive
            ? .restore(currentFrame)
            : .screenCorners
        setUserManipulating(true)

        startPreviewScrollCapture()
        startPreviewMotionDisplayLink(for: previewWindow)
        NSHapticFeedbackManager.defaultPerformer.perform(
            .generic,
            performanceTime: .now
        )
    }

    private func updatePreviewDrag(
        by translation: CGVector,
        at timestamp: TimeInterval,
        previewWindow: ScreenshotPreviewWindow
    ) {
        guard case .dragging = previewMotionState,
              let frame = previewMotionFrame,
              let screen = previewMotionScreen else {
            beginPreviewDrag(at: timestamp, previewWindow: previewWindow)
            updatePreviewDrag(
                by: translation,
                at: timestamp,
                previewWindow: previewWindow
            )
            return
        }

        var unconstrainedOrigin = previewDragUnconstrainedOrigin ?? frame.origin
        unconstrainedOrigin.x += translation.dx
        unconstrainedOrigin.y += translation.dy
        previewDragUnconstrainedOrigin = unconstrainedOrigin

        let originBounds = ScreenGeometry.previewOriginBounds(
            for: frame.size,
            on: screen
        )
        previewDragTargetOrigin = CGPoint(
            x: rubberBanded(
                unconstrainedOrigin.x,
                minimum: originBounds.minX,
                maximum: originBounds.maxX
            ),
            y: rubberBanded(
                unconstrainedOrigin.y,
                minimum: originBounds.minY,
                maximum: originBounds.maxY
            )
        )

        if let previousTimestamp = previewLastInputTimestamp {
            let elapsed = max(1.0 / 240.0, min(0.1, timestamp - previousTimestamp))
            let instantaneousVelocity = CGVector(
                dx: translation.dx / elapsed,
                dy: translation.dy / elapsed
            )
            let response = CGFloat(
                1 - exp(-elapsed / ScreenshotFeedbackStyle.previewVelocityResponseTime)
            )
            previewInputVelocity.dx +=
                (instantaneousVelocity.dx - previewInputVelocity.dx) * response
            previewInputVelocity.dy +=
                (instantaneousVelocity.dy - previewInputVelocity.dy) * response
        }
        previewLastInputTimestamp = timestamp
        startPreviewMotionDisplayLink(for: previewWindow)
    }

    private func endPreviewDrag(
        cancelled: Bool,
        at timestamp: TimeInterval,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard case .dragging = previewMotionState,
              let currentFrame = previewMotionFrame,
              let screen = previewMotionScreen else { return }

        stopPreviewScrollCapture()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let lastInputTimestamp = previewLastInputTimestamp {
            let idleTime = max(0, timestamp - lastInputTimestamp)
            let decay = CGFloat(
                exp(-idleTime / ScreenshotFeedbackStyle.previewVelocityResponseTime)
            )
            previewInputVelocity.dx *= decay
            previewInputVelocity.dy *= decay
        }
        let intendedVelocity = cancelled
            ? CGVector.zero
            : limitedPreviewVelocity(previewInputVelocity)
        var releaseVelocity = reduceMotion ? CGVector.zero : intendedVelocity
        let originBounds = ScreenGeometry.previewOriginBounds(
            for: currentFrame.size,
            on: screen
        )

        let releaseOrigin = previewDragTargetOrigin ?? currentFrame.origin
        let projectionTime = ScreenshotFeedbackStyle.previewFlickProjectionTime
        let projectedCenter = CGPoint(
            x: releaseOrigin.x + currentFrame.width / 2
                + intendedVelocity.dx * projectionTime,
            y: releaseOrigin.y + currentFrame.height / 2
                + intendedVelocity.dy * projectionTime
        )

        if !cancelled,
           let dismissalTarget = previewDismissalTarget(
               for: currentFrame,
               projectedCenter: projectedCenter,
               velocity: intendedVelocity,
               on: screen
           ) {
            onDragRelease(.dismissing)
            previewDragUnconstrainedOrigin = nil
            previewDragTargetOrigin = nil
            previewLastInputTimestamp = nil
            previewInputVelocity = .zero
            previewMotionVelocity = releaseVelocity
            previewMotionState = .dismissing(targetOrigin: dismissalTarget)
            startPreviewMotionDisplayLink(for: previewWindow)
            if previewMotionDisplayLink == nil {
                dismiss(previewWindow, presentationID: presentationID)
            }
            return
        }

        removeOutwardVelocity(
            from: &releaseVelocity,
            at: currentFrame.origin,
            within: originBounds
        )
        let destination: CGRect
        switch activeDragReleaseBehavior {
        case .screenCorners:
            let cornerProjectionTime = reduceMotion ? 0 : projectionTime
            let cornerProjectedCenter = CGPoint(
                x: releaseOrigin.x + currentFrame.width / 2
                    + releaseVelocity.dx * cornerProjectionTime,
                y: releaseOrigin.y + currentFrame.height / 2
                    + releaseVelocity.dy * cornerProjectionTime
            )
            destination = ScreenGeometry.previewCornerFrame(
                for: currentFrame.size,
                projectedCenter: cornerProjectedCenter,
                on: screen
            )
        case .restore(let frame):
            // In the exploded mosaic, a card either clears the screen and is
            // dismissed or returns directly to its slot. Do not preserve a
            // failed flick's velocity into a second corner-like throw.
            releaseVelocity = .zero
            destination = frame
        }
        onDragRelease(.settling(destination))

        previewDragUnconstrainedOrigin = nil
        previewDragTargetOrigin = nil
        previewLastInputTimestamp = nil
        previewInputVelocity = .zero
        previewMotionVelocity = releaseVelocity
        previewMotionState = .settling(targetOrigin: destination.origin)
        startPreviewMotionDisplayLink(for: previewWindow)

        // If display-link creation ever fails, leave the preview in a valid
        // corner instead of holding auto-dismiss indefinitely.
        if previewMotionDisplayLink == nil {
            finishPreviewMotion(
                at: destination,
                previewWindow: previewWindow,
                presentationID: presentationID
            )
        }
    }

    private func startPreviewMotionDisplayLink(for previewWindow: ScreenshotPreviewWindow) {
        guard previewMotionDisplayLink == nil,
              let previewView = previewWindow.contentView else { return }
        previewLastDisplayTimestamp = nil
        let link = previewView.displayLink(
            target: self,
            selector: #selector(previewMotionDisplayLinkDidFire(_:))
        )
        DisplayLinkSetup.install(link)
        previewMotionDisplayLink = link
    }

    @objc private func previewMotionDisplayLinkDidFire(_ link: CADisplayLink) {
        guard let previewWindow = window,
              let frame = previewMotionFrame else {
            stopPreviewMotion()
            return
        }

        let elapsed: CFTimeInterval = previewLastDisplayTimestamp.map {
            min(1.0 / 30.0, max(1.0 / 240.0, link.timestamp - $0))
        } ?? (1.0 / 120.0)
        previewLastDisplayTimestamp = link.timestamp

        switch previewMotionState {
        case .presenting(let targetFrame):
            let currentFrame = previewWindow.currentPreviewFrame
            syncPresentingPreviewFrame(currentFrame, previewWindow: previewWindow)
            if !previewWindow.isEntranceAnimating {
                finishPreviewPresentation(
                    at: targetFrame,
                    previewWindow: previewWindow,
                    presentationID: presentationID
                )
            }

        case .idle:
            stopPreviewMotionDisplayLink()

        case .dragging:
            guard let targetOrigin = previewDragTargetOrigin else { return }
            let response = CGFloat(
                1 - exp(-elapsed / ScreenshotFeedbackStyle.previewDragResponseTime)
            )
            let nextFrame = CGRect(
                origin: CGPoint(
                    x: frame.minX + (targetOrigin.x - frame.minX) * response,
                    y: frame.minY + (targetOrigin.y - frame.minY) * response
                ),
                size: frame.size
            )
            applyPreviewMotionFrame(nextFrame, previewWindow: previewWindow)

        case .arranging(let targetOrigin):
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let speedScale = CGFloat(Motion.speedMultiplier)
            let baseStiffness = reduceMotion
                ? ScreenshotFeedbackStyle.previewReducedMotionSpringStiffness
                : ScreenshotFeedbackStyle.previewStackSpringStiffness
            let stiffness = baseStiffness / (speedScale * speedScale)
            let damping = 2
                * ScreenshotFeedbackStyle.previewSpringDampingRatio
                * sqrt(stiffness)
            let delta = CGVector(
                dx: targetOrigin.x - frame.minX,
                dy: targetOrigin.y - frame.minY
            )
            previewMotionVelocity.dx +=
                (stiffness * delta.dx - damping * previewMotionVelocity.dx) * elapsed
            previewMotionVelocity.dy +=
                (stiffness * delta.dy - damping * previewMotionVelocity.dy) * elapsed

            let nextOrigin = CGPoint(
                x: frame.minX + previewMotionVelocity.dx * elapsed,
                y: frame.minY + previewMotionVelocity.dy * elapsed
            )
            let nextFrame = CGRect(origin: nextOrigin, size: frame.size)
            applyPreviewMotionFrame(nextFrame, previewWindow: previewWindow)

            let remainingDistance = hypot(
                targetOrigin.x - nextOrigin.x,
                targetOrigin.y - nextOrigin.y
            )
            let remainingSpeed = hypot(
                previewMotionVelocity.dx,
                previewMotionVelocity.dy
            )
            if remainingDistance <= ScreenshotFeedbackStyle.previewSettlePositionTolerance,
               remainingSpeed <= ScreenshotFeedbackStyle.previewSettleVelocityTolerance {
                finishPreviewArrangement(
                    at: CGRect(origin: targetOrigin, size: frame.size),
                    previewWindow: previewWindow
                )
            }

        case .settling(let targetOrigin):
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let speedScale = CGFloat(Motion.speedMultiplier)
            let baseStiffness = reduceMotion
                ? ScreenshotFeedbackStyle.previewReducedMotionSpringStiffness
                : ScreenshotFeedbackStyle.previewSpringStiffness
            let stiffness = baseStiffness / (speedScale * speedScale)
            let damping = 2
                * ScreenshotFeedbackStyle.previewSpringDampingRatio
                * sqrt(stiffness)
            let delta = CGVector(
                dx: targetOrigin.x - frame.minX,
                dy: targetOrigin.y - frame.minY
            )
            previewMotionVelocity.dx +=
                (stiffness * delta.dx - damping * previewMotionVelocity.dx) * elapsed
            previewMotionVelocity.dy +=
                (stiffness * delta.dy - damping * previewMotionVelocity.dy) * elapsed

            var nextOrigin = CGPoint(
                x: frame.minX + previewMotionVelocity.dx * elapsed,
                y: frame.minY + previewMotionVelocity.dy * elapsed
            )
            if let screen = previewMotionScreen {
                let originBounds = ScreenGeometry.previewOriginBounds(
                    for: frame.size,
                    on: screen
                )
                constrainSpringOrigin(
                    &nextOrigin,
                    velocity: &previewMotionVelocity,
                    from: frame.origin,
                    within: originBounds
                )
            }

            let nextFrame = CGRect(origin: nextOrigin, size: frame.size)
            applyPreviewMotionFrame(nextFrame, previewWindow: previewWindow)

            let remainingDistance = hypot(
                targetOrigin.x - nextOrigin.x,
                targetOrigin.y - nextOrigin.y
            )
            let remainingSpeed = hypot(
                previewMotionVelocity.dx,
                previewMotionVelocity.dy
            )
            if remainingDistance <= ScreenshotFeedbackStyle.previewSettlePositionTolerance,
               remainingSpeed <= ScreenshotFeedbackStyle.previewSettleVelocityTolerance {
                finishPreviewMotion(
                    at: CGRect(origin: targetOrigin, size: frame.size),
                    previewWindow: previewWindow,
                    presentationID: presentationID
                )
            }

        case .dismissing(let targetOrigin):
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let speedScale = CGFloat(Motion.speedMultiplier)
            let baseStiffness = reduceMotion
                ? ScreenshotFeedbackStyle.previewReducedMotionSpringStiffness
                : ScreenshotFeedbackStyle.previewDismissalSpringStiffness
            let stiffness = baseStiffness / (speedScale * speedScale)
            let damping = 2
                * ScreenshotFeedbackStyle.previewSpringDampingRatio
                * sqrt(stiffness)
            let delta = CGVector(
                dx: targetOrigin.x - frame.minX,
                dy: targetOrigin.y - frame.minY
            )
            previewMotionVelocity.dx +=
                (stiffness * delta.dx - damping * previewMotionVelocity.dx) * elapsed
            previewMotionVelocity.dy +=
                (stiffness * delta.dy - damping * previewMotionVelocity.dy) * elapsed

            let nextFrame = CGRect(
                origin: CGPoint(
                    x: frame.minX + previewMotionVelocity.dx * elapsed,
                    y: frame.minY + previewMotionVelocity.dy * elapsed
                ),
                size: frame.size
            )
            applyPreviewMotionFrame(nextFrame, previewWindow: previewWindow)
            if let screen = previewMotionScreen,
               !nextFrame.intersects(screen.frame) {
                dismiss(previewWindow, presentationID: presentationID)
            }
        }
    }

    private func syncPresentingPreviewFrame(
        _ frame: CGRect,
        previewWindow: ScreenshotPreviewWindow
    ) {
        previewMotionFrame = frame
        previewWindow.updateChromeLayout(for: frame)
        interactionWindow?.setFrame(frame, display: false)
        if let chromeLayout = previewWindow.chromeLayout {
            interactionWindow?.updateChromeLayout(chromeLayout)
        }
        if case .presenting(let targetFrame) = previewMotionState {
            interactionWindow?.setHoverEnabled(
                isNearPreviewDestination(frame, targetFrame: targetFrame)
            )
        }
        interactionWindow?.refreshHoverState()
    }

    private func isNearPreviewDestination(
        _ frame: CGRect,
        targetFrame: CGRect
    ) -> Bool {
        let distance = hypot(
            frame.midX - targetFrame.midX,
            frame.midY - targetFrame.midY
        )
        return distance <= targetFrame.width
    }

    private func finishPreviewPresentation(
        at frame: CGRect,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        syncPresentingPreviewFrame(frame, previewWindow: previewWindow)
        stopPreviewMotionDisplayLink()
        previewMotionState = .idle
        previewWindow.fadeInDurationPill()

        if let pendingFrame = pendingArrangementFrame {
            pendingArrangementFrame = nil
            arrangePreview(to: pendingFrame)
            return
        }
        if !isHoveringPreview,
           !isVideoPlaying,
           !isPreviewPinned,
           !isContextMenuOpen,
           !isStackInteractionActive {
            scheduleHoldDismissal(
                of: previewWindow,
                presentationID: presentationID
            )
        }
    }

    private func applyPreviewMotionFrame(
        _ frame: CGRect,
        previewWindow: ScreenshotPreviewWindow
    ) {
        previewMotionFrame = frame
        previewWindow.movePreview(to: frame)
        interactionWindow?.setFrame(frame, display: false)
        interactionWindow?.refreshHoverState()
        onFrameChange(frame)
    }

    private func finishPreviewMotion(
        at frame: CGRect,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        applyPreviewMotionFrame(frame, previewWindow: previewWindow)
        stopPreviewMotionDisplayLink()
        previewMotionState = .idle
        previewMotionVelocity = .zero
        isPreviewManipulating = false
        setUserManipulating(false)
        interactionWindow?.refreshHoverState()

        if let pendingFrame = pendingArrangementFrame {
            pendingArrangementFrame = nil
            arrangePreview(to: pendingFrame)
            return
        }

        if !isHoveringPreview,
           !isVideoPlaying,
           !isPreviewPinned,
           !isContextMenuOpen {
            scheduleHoldDismissal(
                of: previewWindow,
                presentationID: presentationID
            )
        }
    }

    private func finishPreviewArrangement(
        at frame: CGRect,
        previewWindow: ScreenshotPreviewWindow
    ) {
        applyPreviewMotionFrame(frame, previewWindow: previewWindow)
        stopPreviewMotionDisplayLink()
        previewMotionState = .idle
        previewMotionVelocity = .zero
        isPreviewManipulating = false
        interactionWindow?.refreshHoverState()

        if let pendingFrame = pendingArrangementFrame {
            pendingArrangementFrame = nil
            arrangePreview(to: pendingFrame)
            return
        }
        if !isHoveringPreview,
           !isVideoPlaying,
           !isPreviewPinned,
           !isContextMenuOpen,
           !isStackInteractionActive {
            restartAutoDismissal()
        }
    }

    private func startPreviewScrollCapture() {
        guard previewLocalScrollMonitor == nil,
              previewGlobalScrollMonitor == nil else { return }

        previewLocalScrollMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .scrollWheel
        ) { [weak self] event in
            guard let self,
                  case .dragging = self.previewMotionState,
                  let interactionWindow = self.interactionWindow else {
                return event
            }
            interactionWindow.continueTrackpadGesture(
                with: PreviewScrollEvent(event)
            )
            return nil
        }
        previewGlobalScrollMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: .scrollWheel
        ) { [weak self] event in
            let scrollEvent = PreviewScrollEvent(event)
            Task { @MainActor [weak self] in
                guard let self,
                      case .dragging = self.previewMotionState else { return }
                self.interactionWindow?.continueTrackpadGesture(with: scrollEvent)
            }
        }
    }

    private func stopPreviewScrollCapture() {
        if let previewLocalScrollMonitor {
            NSEvent.removeMonitor(previewLocalScrollMonitor)
            self.previewLocalScrollMonitor = nil
        }
        if let previewGlobalScrollMonitor {
            NSEvent.removeMonitor(previewGlobalScrollMonitor)
            self.previewGlobalScrollMonitor = nil
        }
    }

    private func stopPreviewMotionDisplayLink() {
        previewMotionDisplayLink?.invalidate()
        previewMotionDisplayLink = nil
        previewLastDisplayTimestamp = nil
    }

    private func stopPreviewMotion() {
        stopPreviewScrollCapture()
        stopPreviewMotionDisplayLink()
        previewMotionState = .idle
        previewMotionFrame = nil
        previewMotionScreen = nil
        previewDragUnconstrainedOrigin = nil
        previewDragTargetOrigin = nil
        previewInputVelocity = .zero
        previewMotionVelocity = .zero
        previewLastInputTimestamp = nil
        isPreviewManipulating = false
        setUserManipulating(false)
    }

    private func setUserManipulating(_ manipulating: Bool) {
        guard isUserManipulating != manipulating else { return }
        isUserManipulating = manipulating
        onManipulationChange(manipulating)
    }

    private func rubberBanded(
        _ value: CGFloat,
        minimum: CGFloat,
        maximum: CGFloat
    ) -> CGFloat {
        let overshoot: CGFloat
        let boundary: CGFloat
        if value < minimum {
            overshoot = value - minimum
            boundary = minimum
        } else if value > maximum {
            overshoot = value - maximum
            boundary = maximum
        } else {
            return value
        }
        return boundary + overshoot / (
            1 + abs(overshoot) / ScreenshotFeedbackStyle.previewRubberBandLength
        )
    }

    private func limitedPreviewVelocity(_ velocity: CGVector) -> CGVector {
        let speed = hypot(velocity.dx, velocity.dy)
        let maximum = ScreenshotFeedbackStyle.previewMaximumFlickVelocity
        guard speed > maximum, speed > 0 else { return velocity }
        let scale = maximum / speed
        return CGVector(dx: velocity.dx * scale, dy: velocity.dy * scale)
    }

    private func previewDismissalTarget(
        for frame: CGRect,
        projectedCenter: CGPoint,
        velocity: CGVector,
        on screen: NSScreen
    ) -> CGPoint? {
        guard hypot(velocity.dx, velocity.dy)
            >= ScreenshotFeedbackStyle.previewDismissalMinimumVelocity else {
            return nil
        }

        let screenFrame = screen.frame
        var candidates: [(overflow: CGFloat, edge: PreviewDismissalEdge)] = []
        if velocity.dx < 0, projectedCenter.x < screenFrame.minX {
            candidates.append((screenFrame.minX - projectedCenter.x, .left))
        }
        if velocity.dx > 0, projectedCenter.x > screenFrame.maxX {
            candidates.append((projectedCenter.x - screenFrame.maxX, .right))
        }
        if velocity.dy < 0, projectedCenter.y < screenFrame.minY {
            candidates.append((screenFrame.minY - projectedCenter.y, .bottom))
        }
        if velocity.dy > 0, projectedCenter.y > screenFrame.maxY {
            candidates.append((projectedCenter.y - screenFrame.maxY, .top))
        }
        guard let edge = candidates.max(by: { $0.overflow < $1.overflow })?.edge else {
            return nil
        }

        var target = CGPoint(
            x: projectedCenter.x - frame.width / 2,
            y: projectedCenter.y - frame.height / 2
        )
        let clearance = ScreenshotFeedbackStyle.edgeInset
        switch edge {
        case .left:
            target.x = screenFrame.minX - frame.width - clearance
        case .right:
            target.x = screenFrame.maxX + clearance
        case .bottom:
            target.y = screenFrame.minY - frame.height - clearance
        case .top:
            target.y = screenFrame.maxY + clearance
        }

        // Preserve a useful trajectory even when the projection barely
        // crossed the edge.
        target.x += velocity.dx * 0.04
        target.y += velocity.dy * 0.04
        if edge == .left {
            target.x = min(target.x, screenFrame.minX - frame.width - clearance)
        } else if edge == .right {
            target.x = max(target.x, screenFrame.maxX + clearance)
        } else if edge == .bottom {
            target.y = min(target.y, screenFrame.minY - frame.height - clearance)
        } else {
            target.y = max(target.y, screenFrame.maxY + clearance)
        }
        return target
    }

    private func removeOutwardVelocity(
        from velocity: inout CGVector,
        at origin: CGPoint,
        within bounds: CGRect
    ) {
        if origin.x <= bounds.minX, velocity.dx < 0 {
            velocity.dx = 0
        } else if origin.x >= bounds.maxX, velocity.dx > 0 {
            velocity.dx = 0
        }
        if origin.y <= bounds.minY, velocity.dy < 0 {
            velocity.dy = 0
        } else if origin.y >= bounds.maxY, velocity.dy > 0 {
            velocity.dy = 0
        }
    }

    private func constrainSpringOrigin(
        _ origin: inout CGPoint,
        velocity: inout CGVector,
        from previousOrigin: CGPoint,
        within bounds: CGRect
    ) {
        if previousOrigin.x >= bounds.minX {
            if origin.x < bounds.minX {
                origin.x = bounds.minX
                velocity.dx = 0
            }
        } else if origin.x >= bounds.minX {
            origin.x = bounds.minX
            velocity.dx = 0
        }
        if previousOrigin.x <= bounds.maxX {
            if origin.x > bounds.maxX {
                origin.x = bounds.maxX
                velocity.dx = 0
            }
        } else if origin.x <= bounds.maxX {
            origin.x = bounds.maxX
            velocity.dx = 0
        }

        if previousOrigin.y >= bounds.minY {
            if origin.y < bounds.minY {
                origin.y = bounds.minY
                velocity.dy = 0
            }
        } else if origin.y >= bounds.minY {
            origin.y = bounds.minY
            velocity.dy = 0
        }
        if previousOrigin.y <= bounds.maxY {
            if origin.y > bounds.maxY {
                origin.y = bounds.maxY
                velocity.dy = 0
            }
        } else if origin.y <= bounds.maxY {
            origin.y = bounds.maxY
            velocity.dy = 0
        }
    }

    @discardableResult
    func beginRename() -> Bool {
        guard !isRenaming, !isRecordingPending, !isPreviewFormatConverting,
              !isPreviewManipulating, !isFileDragVisualActive,
              let action = previewAction, let previewWindow = window,
              let interactionWindow, interactionWindow.canShowRename else { return false }
        isRenaming = true
        dismissalTask?.cancel()
        dismissalTask = nil
        previewWindow.setPreviewControlsVisible(true)
        onManipulationChange(true)
        ScreenshotPreviewController.shared.renameStateDidChange()
        interactionWindow.beginRename(
            name: savedFileURL?.lastPathComponent ?? action.defaultFileName,
            supportedExtensions: action.saveSource.supportedExtensions,
            onSubmit: { [weak self] name in self?.submitRename(name) },
            onCancel: { [weak self] in self?.finishRename() }
        )
        return true
    }

    private func finishRename(resumeDismissal: Bool = true) {
        guard isRenaming else { return }
        renameSaveTask?.cancel()
        renameSaveTask = nil
        renameSaveProgress.end()
        isSavingRename = false
        isRenaming = false
        interactionWindow?.endRename()
        window?.setPreviewControlsVisible(isHoveringPreview)
        onManipulationChange(false)
        ScreenshotPreviewController.shared.renameStateDidChange()
        if resumeDismissal, let window {
            scheduleHoldDismissal(of: window, presentationID: presentationID)
        }
    }

    private func submitRename(_ name: String) {
        guard isRenaming, !isSavingRename, let action = previewAction else { return }
        let request: PreviewSaveRequest
        do {
            let defaultName = savedFileURL?.lastPathComponent ?? action.defaultFileName
            request = try PreviewSaveRequest(
                name: name,
                defaultExtension: (defaultName as NSString).pathExtension,
                supportedExtensions: action.saveSource.supportedExtensions
            )
        } catch {
            interactionWindow?.showRenameError(
                error.localizedDescription,
                highlightExtension: (error as? PreviewSaveRequest.ValidationError) == .invalidExtension
            )
            return
        }
        guard let folder = savedFileURL?.deletingLastPathComponent()
                ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            interactionWindow?.showRenameError("Downloads is unavailable", highlightExtension: false)
            return
        }
        isSavingRename = true
        interactionWindow?.setRenameSaving(true)
        renameSaveProgress.begin { [weak self] visible in
            // In the name's popover, at its right end.
            self?.interactionWindow?.setRenameLoading(visible)
        }
        let source = action.saveSource
        let fps = AppSettings.shared.recordingFrameRate.rawValue
        let savedFileURL = self.savedFileURL
        let previousURL = savedFileURL ?? action.fileURL
        let keepOriginalOnRename = AppSettings.shared.keepOriginalOnPreviewRename
        let keepOriginalOnConversion = AppSettings.shared.keepOriginalOnPreviewConversion
        let currentPresentation = presentationID
        renameSaveTask = Task { @MainActor [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                try await PreviewSaveService.save(
                    source, request: request, framesPerSecond: fps, to: folder,
                    savedFileURL: savedFileURL,
                    keepOriginalOnRename: keepOriginalOnRename,
                    keepOriginalOnConversion: keepOriginalOnConversion
                )
            }
            do {
                let destination = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard !Task.isCancelled, let self,
                      self.presentationID == currentPresentation, self.isRenaming else { return }
                self.renameSaveTask = nil
                self.savedFileURL = destination
                self.cachedFileDragURL = destination
                if let previousURL, !FileManager.default.fileExists(atPath: previousURL.path) {
                    ScreenshotPreviewController.shared.captureFileMoved(from: previousURL, to: destination)
                }
                if case .video = self.previewAction { self.previewAction = .video(destination) }
                let dismissAfterSave = AppSettings.shared.dismissPreviewAfterRename
                self.finishRename(resumeDismissal: !dismissAfterSave)
                self.interactionWindow?.setDownloadEnabled(false)
                if dismissAfterSave, let window = self.window {
                    // Match the existing idle-preview dismissal exactly.
                    self.fadeOut(window, presentationID: currentPresentation)
                } else {
                    self.window?.fadeOutDownloadButton()
                }
                SnapLog.info(.capture, "preview saved as \(destination.lastPathComponent)")
            } catch {
                guard !Task.isCancelled, let self,
                      self.presentationID == currentPresentation, self.isRenaming else { return }
                self.renameSaveTask = nil
                self.renameSaveProgress.end()
                self.isSavingRename = false
                self.interactionWindow?.setRenameSaving(false)
                self.interactionWindow?.showRenameError("Couldn't save capture", highlightExtension: false)
                SnapLog.error(.capture, "renaming preview failed: \(error.localizedDescription)")
            }
        }
    }

    private func saveToDownloads(
        _ action: PreviewAction,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow,
              !isRenaming else { return }

        interactionWindow?.setDownloadEnabled(false)
        previewWindow.fadeOutDownloadButton()

        Task { @MainActor [weak self, weak previewWindow] in
            do {
                let destination = try await Task.detached(priority: .userInitiated) {
                    try Self.writeToDownloads(action)
                }.value
                SnapLog.info(
                    .capture,
                    "preview saved to Downloads \(destination.lastPathComponent)"
                )
                guard let self, let previewWindow,
                      self.presentationID == presentationID, self.window === previewWindow else { return }
                self.savedFileURL = destination
                self.cachedFileDragURL = destination
                if case .video = self.previewAction { self.previewAction = .video(destination) }
            } catch {
                SnapLog.error(
                    .capture,
                    "saving preview to Downloads failed: \(error.localizedDescription)"
                )
                AppState.shared.showToast("Couldn't save to Downloads")

                guard let self,
                      let previewWindow,
                      self.presentationID == presentationID,
                      self.window === previewWindow else { return }
                self.interactionWindow?.setDownloadEnabled(true)
                previewWindow.fadeInDownloadButton()
            }
        }
    }

    private func handleMiddleClick(
        _ action: PreviewAction,
        shouldSave: Bool,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow else { return }

        if shouldSave {
            saveToDownloads(
                action,
                previewWindow: previewWindow,
                presentationID: presentationID
            )
        }
        fadeOut(previewWindow, presentationID: presentationID)
    }

    private func open(
        _ action: PreviewAction,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard let opening = viewerOpening(action, previewWindow: previewWindow, presentationID: presentationID) else { return }
        CaptureViewerWindowController.open(
            opening.media,
            from: opening.sourceFrame,
            sourceCornerRadius: opening.sourceCornerRadius,
            sourceTintOpacity: opening.sourceTintOpacity,
            on: opening.screen,
            hideSource: opening.hideSource
        )
        SnapLog.info(.capture, "preview item opened in viewer")
    }

    /// The capture on show, ready to open in the editor (its thumbnail
    /// frozen for the flight), or `nil` if there's nothing to open yet.
    func viewerOpening() -> CaptureViewerWindowController.Opening? {
        guard let window, let previewAction else { return nil }
        return viewerOpening(previewAction, previewWindow: window, presentationID: presentationID)
    }

    private func viewerOpening(
        _ action: PreviewAction,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) -> CaptureViewerWindowController.Opening? {
        guard self.presentationID == presentationID,
              window === previewWindow,
              !isOpeningInViewer,
              !isFileDragVisualActive else { return nil }

        let media: CaptureViewerMedia
        switch action {
        case .image(let image, let fileNameStem):
            media = .image(image, title: fileNameStem, fileURL: savedFileURL)
        case .video(let videoURL):
            guard let firstFrame = fileDragImage else { return nil }
            media = videoURL.pathExtension.lowercased() == RecordingFormat.gif.rawValue
                ? .animatedImage(videoURL, firstFrame: firstFrame)
                : .video(videoURL, firstFrame: firstFrame)
        }

        let sourceFrame = previewWindow.currentPreviewFrame
        guard let screen = previewMotionScreen
            ?? previewWindow.screen
            ?? ScreenGeometry.screen(for: sourceFrame)
            ?? NSScreen.main else { return nil }

        // Freeze the thumbnail where it is; the viewer flies out of this frame.
        isOpeningInViewer = true
        dismissalTask?.cancel()
        dismissalTask = nil
        stopPreviewMotion()
        previewWindow.movePreview(to: sourceFrame)
        previewWindow.stopPlayback()
        interactionWindow?.ignoresMouseEvents = true

        CaptureViewerWindowController.onFileMoved = { source, destination in
            ScreenshotPreviewController.shared.captureFileMoved(from: source, to: destination)
        }
        return CaptureViewerWindowController.Opening(
            media: media,
            sourceFrame: sourceFrame,
            sourceCornerRadius: ScreenshotFeedbackStyle.cornerRadius(for: sourceFrame.size),
            sourceTintOpacity: isHoveringPreview
                ? ScreenshotFeedbackStyle.previewHoverTintOpacity
                : 0,
            screen: screen
        ) { [weak self, weak previewWindow] in
            guard let self, let previewWindow else { return }
            self.dismiss(previewWindow, presentationID: presentationID)
        }
    }

    /// Always opens the capture in Apple Preview (menu: "Open in Preview").
    private func openInPreview(
        _ action: PreviewAction,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow else { return }

        do {
            let itemURL = try fileURL(for: action)
            guard let previewAppURL = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: "com.apple.Preview"
            ) else {
                throw PreviewOpenError.previewUnavailable
            }
            open(
                itemURL,
                withApplicationAt: previewAppURL,
                successLog: "preview item opened in Preview"
            )
            dismiss(previewWindow, presentationID: presentationID)
        } catch {
            SnapLog.error(
                .capture,
                "opening preview item in Preview failed: \(error.localizedDescription)"
            )
        }
    }

    private func quickLook(
        _ action: PreviewAction,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow else { return }

        do {
            let itemURL = try fileURL(for: action)
            PreviewQuickLookPresenter.shared.present(itemURL)
            dismiss(previewWindow, presentationID: presentationID)
            SnapLog.info(.capture, "preview item opened in Quick Look")
        } catch {
            SnapLog.error(
                .capture,
                "opening preview item in Quick Look failed: \(error.localizedDescription)"
            )
        }
    }

    /// The system share picker for the capture. The preview holds still
    /// while it's up, and until the chosen service is done with the file.
    private func share(
        _ action: PreviewAction,
        previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow,
              let interactionWindow else { return }

        do {
            let itemURL = try fileURL(for: action)
            setContextMenuOpen(true, previewWindow: previewWindow, presentationID: presentationID)
            interactionWindow.showSharePicker(for: itemURL) { [weak self, weak previewWindow] in
                guard let self, let previewWindow else { return }
                self.setContextMenuOpen(false, previewWindow: previewWindow, presentationID: presentationID)
            }
        } catch {
            SnapLog.error(
                .capture,
                "sharing preview item failed: \(error.localizedDescription)"
            )
        }
    }

    private func fileURL(for action: PreviewAction) throws -> URL {
        if let savedFileURL { return savedFileURL }
        switch action {
        case .image(let image, let fileNameStem):
            return try MediaFileStore.temporaryPNG(
                image,
                fileNameStem: fileNameStem
            )
        case .video(let videoURL):
            return videoURL
        }
    }

    private func open(
        _ itemURL: URL,
        withApplicationAt applicationURL: URL,
        successLog: String
    ) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(
            [itemURL],
            withApplicationAt: applicationURL,
            configuration: configuration
        ) { _, error in
            if let error {
                SnapLog.error(.capture, "opening preview item failed: \(error.localizedDescription)")
            } else {
                SnapLog.info(.capture, successLog)
            }
        }
    }

    private func fadeOut(
        _ previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID,
              window === previewWindow else { return }

        finishRename(resumeDismissal: false)
        dismissalTask?.cancel()
        dismissalTask = nil
        isHoveringPreview = false
        isVideoPlaying = false
        isPreviewPinned = false
        isContextMenuOpen = false
        stopPreviewMotion()
        interactionWindow?.orderOut(nil)
        interactionWindow = nil
        previewWindow.stopPlayback()
        previewWindow.fadeOut(
            duration: ScreenshotFeedbackStyle.fadeDuration
        ) { [weak self, weak previewWindow] in
            guard let self,
                  self.presentationID == presentationID else { return }
            previewWindow?.orderOut(nil)
            if self.window === previewWindow {
                self.window = nil
            }
            self.notifyDismissedIfNeeded()
        }
    }

    private func dismiss(
        _ previewWindow: ScreenshotPreviewWindow,
        presentationID: Int
    ) {
        guard self.presentationID == presentationID else { return }
        finishRename(resumeDismissal: false)
        dismissalTask?.cancel()
        dismissalTask = nil
        isHoveringPreview = false
        isVideoPlaying = false
        isPreviewPinned = false
        isContextMenuOpen = false
        stopPreviewMotion()
        interactionWindow?.orderOut(nil)
        interactionWindow = nil
        previewWindow.stopPlayback()
        previewWindow.orderOut(nil)
        if window === previewWindow {
            window = nil
        }
        notifyDismissedIfNeeded()
    }

    private func notifyDismissedIfNeeded() {
        guard !didNotifyDismissal else { return }
        didNotifyDismissal = true
        playbackFileLease?.markPreviewDismissed()
        playbackFileLease = nil
        onDismissed()
    }

    private nonisolated static func writeToDownloads(_ action: PreviewAction) throws -> URL {
        switch action {
        case .image(let image, let fileNameStem):
            return try MediaFileStore.writePNGToDownloads(
                image,
                fileNameStem: fileNameStem
            )

        case .video(let sourceURL):
            return try MediaFileStore.copyRecordingToDownloads(sourceURL)
        }
    }

    private enum PreviewOpenError: LocalizedError {
        case previewUnavailable

        var errorDescription: String? {
            "Apple Preview is not available"
        }
    }

    private enum PreviewFileDragError: LocalizedError {
        case contentUnavailable

        var errorDescription: String? {
            "The capture is no longer available"
        }
    }

    private enum PreviewAction {
        case image(CGImage, fileNameStem: String)
        case video(URL)

        var fileURL: URL? {
            guard case .video(let url) = self else { return nil }
            return url
        }

        var defaultFileName: String {
            switch self {
            case .image(_, let stem): return stem + ".png"
            case .video(let url): return url.lastPathComponent
            }
        }

        var saveSource: PreviewSaveService.Source {
            switch self {
            case .image(let image, _): return .image(image)
            case .video(let url): return .recording(url)
            }
        }

        var recordingFormat: RecordingFormat? {
            guard case .video(let url) = self else { return nil }
            return RecordingFormat(rawValue: url.pathExtension.lowercased())
        }

        var videoURL: URL? {
            guard case .video(let url) = self else { return nil }
            guard url.pathExtension.lowercased() != RecordingFormat.gif.rawValue else {
                return nil
            }
            return url
        }
    }
}

private struct PreviewVideoPlaybackMenu {
    let playTitle: String
    let isAvailable: () -> Bool
    let isPlaying: () -> Bool
}

private struct PreviewRecordingConversionMenu {
    let availableFormats: () -> [RecordingFormat]
    let onConvert: (RecordingFormat) -> Void
}

private enum PreviewTrackpadGesture {
    case began(timestamp: TimeInterval)
    case changed(translation: CGVector, timestamp: TimeInterval)
    case ended(cancelled: Bool, timestamp: TimeInterval)
}

private struct PreviewScrollEvent: Sendable {
    let hasPreciseScrollingDeltas: Bool
    let phase: NSEvent.Phase
    let momentumPhase: NSEvent.Phase
    let translation: CGVector
    let timestamp: TimeInterval

    init(_ event: NSEvent) {
        hasPreciseScrollingDeltas = event.hasPreciseScrollingDeltas
        phase = event.phase
        momentumPhase = event.momentumPhase
        timestamp = event.timestamp

        // A floating object is direct manipulation, so its motion should
        // follow the fingers regardless of the user's scroll-direction
        // preference. AppKit reports when it inverted the device deltas.
        let direction: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
        translation = CGVector(
            dx: -event.scrollingDeltaX * direction,
            dy: event.scrollingDeltaY * direction
        )
    }
}

private enum PreviewMotionState {
    case idle
    case presenting(targetFrame: CGRect)
    case dragging
    case arranging(targetOrigin: CGPoint)
    case settling(targetOrigin: CGPoint)
    case dismissing(targetOrigin: CGPoint)
}

private enum PreviewDismissalEdge {
    case left
    case right
    case bottom
    case top
}

@MainActor
private final class ScreenshotThumbnailInteractionWindow: NSPanel, NSPopoverDelegate,
    NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private var sharePicker: NSSharingServicePicker?
    private var shareFocusRestoration: ApplicationFocusRestoration?
    private var onShareFinish: (() -> Void)?
    private var renameView: PreviewRenameView?
    private var renamePopover: NSPopover?
    /// Where the rename popover comes out of: the save button, or the
    /// thumbnail's top edge when it's too small for its buttons.
    private var renameAnchor = CGRect.zero
    private var renameObservers: [NSObjectProtocol] = []
    /// Snap is active for typing the name, and gives focus back after.
    private var renameFocusRestoration: ApplicationFocusRestoration?
    private var onRenameCancel: (() -> Void)?

    var canShowRename: Bool { contentView != nil }

    init(
        frame: CGRect,
        chromeLayout: PreviewChromeLayout,
        videoPlaybackMenu: PreviewVideoPlaybackMenu?,
        recordingConversionMenu: PreviewRecordingConversionMenu?,
        onTogglePlayback: @escaping () -> Void,
        onClick: @escaping () -> Void,
        onDownload: @escaping () -> Void,
        onMiddleClick: @escaping (Bool) -> Void,
        onOpenInPreview: @escaping () -> Void,
        onShare: @escaping () -> Void,
        onQuickLook: @escaping () -> Void,
        onClose: @escaping () -> Void,
        isPinned: @escaping () -> Bool,
        onTogglePin: @escaping () -> Bool,
        onContextMenuOpenChange: @escaping (Bool) -> Void,
        onTrackpadGesture: @escaping (PreviewTrackpadGesture) -> Void,
        onFileDragRequest: @escaping (NSEvent, ScreenshotThumbnailClickView) -> Bool,
        onHoverChange: @escaping (Bool) -> Void
    ) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        contentView = ScreenshotThumbnailClickView(
            frame: CGRect(origin: .zero, size: frame.size),
            chromeLayout: chromeLayout,
            videoPlaybackMenu: videoPlaybackMenu,
            recordingConversionMenu: recordingConversionMenu,
            onTogglePlayback: onTogglePlayback,
            onClick: onClick,
            onDownload: onDownload,
            onMiddleClick: onMiddleClick,
            onOpenInPreview: onOpenInPreview,
            onShare: onShare,
            onQuickLook: onQuickLook,
            onClose: onClose,
            isPinned: isPinned,
            onTogglePin: onTogglePin,
            onContextMenuOpenChange: onContextMenuOpenChange,
            onTrackpadGesture: onTrackpadGesture,
            onFileDragRequest: onFileDragRequest,
            onHoverChange: onHoverChange
        )
        var policy = OverlayWindowPolicy.interactive
        policy.ignoresCycle = true
        policy.floatingPanel = true
        policy.acceptsMouseMovedEvents = true
        WindowConfiguration.apply(policy, to: self)
        lastChromeLayout = chromeLayout
        updateRenameAnchor()
    }

    /// The layout last given, and whether its save button is there to
    /// come out of.
    private var lastChromeLayout: PreviewChromeLayout?
    private var hasSaveButton = true

    private func updateRenameAnchor() {
        guard let lastChromeLayout else { return }
        renameAnchor = Self.renameAnchor(in: lastChromeLayout, size: frame.size, hasSaveButton: hasSaveButton)
        renamePopover?.positioningRect = renameAnchor
    }

    // The rename popover's own window takes the keys, not this panel.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// The save button, or with none showing (saved already, or no room
    /// for buttons) the middle of the thumbnail's top edge.
    private static func renameAnchor(in layout: PreviewChromeLayout, size: CGSize, hasSaveButton: Bool) -> CGRect {
        if hasSaveButton, let downloadButton = layout.downloadButton { return downloadButton }
        return CGRect(x: size.width / 2 - 1, y: size.height - 2, width: 2, height: 2)
    }

    /// A native popover with the name field comes out of the save button,
    /// like the viewer's tool options. Snap becomes active while it's up so
    /// the field gets the keys; clicking away to another app dismisses it.
    func beginRename(
        name: String,
        supportedExtensions: Set<String>,
        onSubmit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        guard renameView == nil, let contentView else { return }
        let view = PreviewRenameView(
            name: name, supportedExtensions: supportedExtensions,
            onSubmit: onSubmit, onCancel: onCancel
        )
        let controller = NSViewController()
        controller.view = view
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.contentSize = view.frame.size
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self
        view.onSizeChange = { [weak popover] size in popover?.contentSize = size }
        renameView = view
        renamePopover = popover
        onRenameCancel = onCancel
        (contentView as? ScreenshotThumbnailClickView)?.isRenaming = true

        renameFocusRestoration = ApplicationFocusRestoration.capture()
        popover.show(relativeTo: renameAnchor, of: contentView, preferredEdge: .maxY)
        if let popoverWindow = view.window {
            // Above the previews, and kept out of captures as they are.
            popoverWindow.level = level
            CaptureExclusionRegistry.shared.applySharingType(.none, to: popoverWindow)
        }
        NSApp.activate(ignoringOtherApps: true)
        focusRename()
        let center = NotificationCenter.default
        renameObservers = [
            // Activation can hand the keys to another window; take them back.
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.focusRename() }
            },
            // Off to another app: the name isn't wanted after all.
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onRenameCancel?() }
            },
        ]
    }

    /// The field takes the keys with the name (not its extension) chosen,
    /// ready to type over. Its showing and Snap's activation can each reset
    /// the choice, so it's made again after both, until typing starts.
    private func focusRename() {
        guard let view = renameView, let popoverWindow = view.window else { return }
        popoverWindow.makeKey()
        if !view.hasEdited || (popoverWindow.firstResponder as? NSTextView)?.delegate !== view.textField {
            view.focus()
        }
    }

    func popoverDidShow(_ notification: Notification) {
        guard (notification.object as? NSPopover) === renamePopover else { return }
        focusRename()
    }

    func endRename() {
        guard let view = renameView else { return }
        renameObservers.forEach(NotificationCenter.default.removeObserver)
        renameObservers = []
        view.clearError()
        view.onSizeChange = nil
        renameView = nil
        onRenameCancel = nil
        (contentView as? ScreenshotThumbnailClickView)?.isRenaming = false
        view.window?.makeFirstResponder(nil)
        renamePopover?.close()
        renamePopover = nil
        // Back to the app that was in front before R.
        renameFocusRestoration?.restore()
        renameFocusRestoration = nil
    }

    /// The system share picker (AirDrop, Messages, Mail and the rest) out of
    /// the thumbnail. `onFinish` runs once it closes with nothing chosen, or
    /// the chosen service has shared or given up.
    func showSharePicker(for url: URL, onFinish: @escaping () -> Void) {
        guard sharePicker == nil, let contentView else { return }
        let picker = NSSharingServicePicker(items: [url])
        picker.delegate = self
        sharePicker = picker
        onShareFinish = onFinish
        shareFocusRestoration = ApplicationFocusRestoration.capture()
        SnapApplicationActivation.activateForTransientUI(ignoringOtherApps: true)
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        picker.show(relativeTo: contentView.bounds, of: contentView, preferredEdge: .maxY)
        // Above the previews, as the rename popover is.
        for window in NSApp.windows
        where !existingWindows.contains(ObjectIdentifier(window)) && window.level < level {
            window.level = level
        }
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        self
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        didChoose service: NSSharingService?
    ) {
        if service == nil { finishShare() }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        finishShare()
    }

    func sharingService(
        _ sharingService: NSSharingService,
        didFailToShareItems items: [Any],
        error: any Error
    ) {
        finishShare()
    }

    private func finishShare() {
        guard sharePicker != nil else { return }
        sharePicker = nil
        shareFocusRestoration?.restore()
        shareFocusRestoration = nil
        let onFinish = onShareFinish
        onShareFinish = nil
        onFinish?()
    }

    func showRenameError(_ message: String, highlightExtension: Bool) {
        renameView?.showError(message, highlightExtension: highlightExtension)
    }

    func setRenameSaving(_ saving: Bool) { renameView?.setSaving(saving) }

    /// The spinner at the field's right end, while a save takes a moment.
    func setRenameLoading(_ loading: Bool) { renameView?.setLoading(loading) }

    override func cancelOperation(_ sender: Any?) { onRenameCancel?() }

    func setDownloadEnabled(_ enabled: Bool) {
        (contentView as? ScreenshotThumbnailClickView)?.setDownloadEnabled(enabled)
        hasSaveButton = enabled
        updateRenameAnchor()
    }

    func refreshHoverState() {
        (contentView as? ScreenshotThumbnailClickView)?.refreshHoverState()
    }

    func setHoverEnabled(_ enabled: Bool) {
        (contentView as? ScreenshotThumbnailClickView)?.setHoverEnabled(enabled)
    }

    func updateChromeLayout(_ layout: PreviewChromeLayout) {
        lastChromeLayout = layout
        updateRenameAnchor()
        (contentView as? ScreenshotThumbnailClickView)?.updateChromeLayout(layout)
    }

    func continueTrackpadGesture(with event: PreviewScrollEvent) {
        (contentView as? ScreenshotThumbnailClickView)?
            .handleTrackpadScrollEvent(event)
    }

    func setGroupFollower(_ following: Bool) {
        guard let clickView = contentView as? ScreenshotThumbnailClickView else { return }
        if following {
            clickView.setInteractionSuppressed(true)
            ignoresMouseEvents = true
        } else {
            ignoresMouseEvents = false
            clickView.setInteractionSuppressed(false)
        }
    }

    func setFileDragging(_ dragging: Bool) {
        guard let clickView = contentView as? ScreenshotThumbnailClickView else { return }
        ignoresMouseEvents = dragging
        clickView.setInteractionSuppressed(dragging)
    }
}

@MainActor
private final class ScreenshotThumbnailClickView: NSView, NSMenuDelegate, NSDraggingSource {
    var isRenaming = false
    private var downloadButtonFrame: CGRect?
    private var closeButtonFrame: CGRect?
    private var playbackButtonFrame: CGRect?
    private let videoPlaybackMenu: PreviewVideoPlaybackMenu?
    private let recordingConversionMenu: PreviewRecordingConversionMenu?
    private let onTogglePlayback: () -> Void
    private let onClick: () -> Void
    private let onDownload: () -> Void
    private let onMiddleClick: (Bool) -> Void
    private let onOpenInPreview: () -> Void
    private let onShare: () -> Void
    private let onQuickLook: () -> Void
    private let onClose: () -> Void
    private let isPinned: () -> Bool
    private let onTogglePin: () -> Bool
    private let onContextMenuOpenChange: (Bool) -> Void
    private let onTrackpadGesture: (PreviewTrackpadGesture) -> Void
    private let onFileDragRequest: (NSEvent, ScreenshotThumbnailClickView) -> Bool
    private let onHoverChange: (Bool) -> Void
    private var isHovering = false
    private var isDownloadEnabled = true
    private var isTrackpadGestureActive = false
    private var isInteractionSuppressed = false
    private var isHoverEnabled = false
    private var hoverActivationPointer: CGPoint? = NSEvent.mouseLocation
    private var pendingBodyClick = false
    private var mouseDownLocation: CGPoint?
    private var fileDragEndHandler: ((NSDragOperation, Bool, CGPoint) -> Void)?

    init(
        frame frameRect: NSRect,
        chromeLayout: PreviewChromeLayout,
        videoPlaybackMenu: PreviewVideoPlaybackMenu?,
        recordingConversionMenu: PreviewRecordingConversionMenu?,
        onTogglePlayback: @escaping () -> Void,
        onClick: @escaping () -> Void,
        onDownload: @escaping () -> Void,
        onMiddleClick: @escaping (Bool) -> Void,
        onOpenInPreview: @escaping () -> Void,
        onShare: @escaping () -> Void,
        onQuickLook: @escaping () -> Void,
        onClose: @escaping () -> Void,
        isPinned: @escaping () -> Bool,
        onTogglePin: @escaping () -> Bool,
        onContextMenuOpenChange: @escaping (Bool) -> Void,
        onTrackpadGesture: @escaping (PreviewTrackpadGesture) -> Void,
        onFileDragRequest: @escaping (NSEvent, ScreenshotThumbnailClickView) -> Bool,
        onHoverChange: @escaping (Bool) -> Void
    ) {
        downloadButtonFrame = chromeLayout.downloadButton
        closeButtonFrame = chromeLayout.closeButton
        playbackButtonFrame = chromeLayout.playbackButton
        self.videoPlaybackMenu = videoPlaybackMenu
        self.recordingConversionMenu = recordingConversionMenu
        self.onTogglePlayback = onTogglePlayback
        self.onClick = onClick
        self.onDownload = onDownload
        self.onMiddleClick = onMiddleClick
        self.onOpenInPreview = onOpenInPreview
        self.onShare = onShare
        self.onQuickLook = onQuickLook
        self.onClose = onClose
        self.isPinned = isPinned
        self.onTogglePin = onTogglePin
        self.onContextMenuOpenChange = onContextMenuOpenChange
        self.onTrackpadGesture = onTrackpadGesture
        self.onFileDragRequest = onFileDragRequest
        self.onHoverChange = onHoverChange
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }

        let mouseInside = isMouseInside()
        var options: NSTrackingArea.Options = [
            .activeAlways, // hover while another app is focused
            .mouseEnteredAndExited,
            .mouseMoved,
            .inVisibleRect,
        ]
        // If the cursor is already over the new tracking area, assume inside
        // so we still get mouseExited when it leaves.
        if mouseInside {
            options.insert(.assumeInside)
        }

        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: options,
                owner: self,
                userInfo: nil
            )
        )
        refreshHoverState()
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isInteractionSuppressed else { return }
        refreshHoverState()
    }

    override func mouseExited(with event: NSEvent) {
        setHovering(false)
    }

    override func mouseMoved(with event: NSEvent) {
        activateHover()
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isInteractionSuppressed else { return }
        activateHover()
        guard event.hasPreciseScrollingDeltas else {
            super.scrollWheel(with: event)
            return
        }
        handleTrackpadScrollEvent(PreviewScrollEvent(event))
    }

    func handleTrackpadScrollEvent(_ event: PreviewScrollEvent) {
        guard !isInteractionSuppressed,
              !isRenaming,
              event.hasPreciseScrollingDeltas else { return }

        let phase = event.phase
        if phase.contains(.began) || (phase.contains(.changed) && !isTrackpadGestureActive) {
            isTrackpadGestureActive = true
            onTrackpadGesture(.began(timestamp: event.timestamp))
        }

        // Momentum can begin on the same event that ends the finger phase.
        // Consume it, but let the finger's final phase finish our custom flick.
        if isTrackpadGestureActive,
           event.momentumPhase.isEmpty,
           (phase.contains(.began) || phase.contains(.changed)) {
            let translation = event.translation
            if translation.dx != 0 || translation.dy != 0 {
                onTrackpadGesture(
                    .changed(translation: translation, timestamp: event.timestamp)
                )
            }
        }

        if isTrackpadGestureActive,
           (phase.contains(.ended) || phase.contains(.cancelled)) {
            isTrackpadGestureActive = false
            onTrackpadGesture(
                .ended(
                    cancelled: phase.contains(.cancelled),
                    timestamp: event.timestamp
                )
            )
        }
    }

    func refreshHoverState() {
        if let activationPointer = hoverActivationPointer {
            let pointer = NSEvent.mouseLocation
            if hypot(
                pointer.x - activationPointer.x,
                pointer.y - activationPointer.y
            ) >= 2 {
                hoverActivationPointer = nil
            }
        }
        setHovering(
            isHoverEnabled
                && !isInteractionSuppressed
                && hoverActivationPointer == nil
                && isMouseInside()
        )
    }

    func setHoverEnabled(_ enabled: Bool) {
        guard isHoverEnabled != enabled else { return }
        isHoverEnabled = enabled
        refreshHoverState()
    }

    func updateChromeLayout(_ layout: PreviewChromeLayout) {
        downloadButtonFrame = layout.downloadButton
        closeButtonFrame = layout.closeButton
        playbackButtonFrame = layout.playbackButton
    }

    func setInteractionSuppressed(_ suppressed: Bool) {
        guard isInteractionSuppressed != suppressed else { return }
        isInteractionSuppressed = suppressed
        refreshHoverState()
    }

    private func isMouseInside() -> Bool {
        guard let window else { return false }
        let locationInView = convert(
            window.mouseLocationOutsideOfEventStream,
            from: nil
        )
        return bounds.contains(locationInView)
    }

    override func mouseDown(with event: NSEvent) {
        guard !isInteractionSuppressed else { return }
        activateHover()
        pendingBodyClick = false
        mouseDownLocation = nil
        let location = convert(event.locationInWindow, from: nil)
        if let closeButtonFrame,
           closeButtonFrame.insetBy(dx: -4, dy: -4).contains(location) {
            onClose()
        } else if playbackButtonFrame?.insetBy(dx: -4, dy: -4).contains(location) == true {
            onTogglePlayback()
        } else if isRenaming {
            // The native field owns editing; clicking the image must not open
            // it in another app or begin dragging a file underneath the editor.
            return
        } else if isDownloadEnabled,
                  let downloadButtonFrame,
                  downloadButtonFrame.insetBy(dx: -4, dy: -4).contains(location) {
            isDownloadEnabled = false
            onDownload()
        } else {
            pendingBodyClick = true
            mouseDownLocation = location
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isInteractionSuppressed,
              pendingBodyClick,
              let mouseDownLocation else { return }
        let location = convert(event.locationInWindow, from: nil)
        guard hypot(
            location.x - mouseDownLocation.x,
            location.y - mouseDownLocation.y
        ) >= ScreenshotFeedbackStyle.previewFileDragThreshold else { return }

        pendingBodyClick = false
        self.mouseDownLocation = nil
        _ = onFileDragRequest(event, self)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            pendingBodyClick = false
            mouseDownLocation = nil
        }
        guard !isInteractionSuppressed, pendingBodyClick else { return }
        let location = convert(event.locationInWindow, from: nil)
        if bounds.contains(location) {
            onClick()
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        guard !isInteractionSuppressed,
              !isRenaming,
              event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        activateHover()
        let shouldSave = isDownloadEnabled
        isDownloadEnabled = false
        onMiddleClick(shouldSave)
    }

    func beginFileDrag(
        urls: [URL],
        event: NSEvent,
        onEnded: @escaping (NSDragOperation, Bool, CGPoint) -> Void
    ) {
        guard !urls.isEmpty else {
            onEnded([], false, NSEvent.mouseLocation)
            return
        }

        fileDragEndHandler = onEnded
        let dragPoint = convert(event.locationInWindow, from: nil)
        let dragFrame = CGRect(
            origin: dragPoint,
            size: CGSize(width: 1, height: 1)
        )
        let draggingItems = urls.map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(
                dragFrame,
                contents: Self.invisibleDragImage
            )
            return item
        }
        let session = beginDraggingSession(
            with: draggingItems,
            event: event,
            source: self
        )
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .none
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        let handler = fileDragEndHandler
        fileDragEndHandler = nil
        let currentEvent = NSApp.currentEvent
        let cancelledWithEscape = operation.isEmpty && (
            (currentEvent?.type == .keyDown
                && currentEvent?.keyCode == UInt16(kVK_Escape))
                || NSEvent.pressedMouseButtons & 1 != 0
        )
        handler?(operation, cancelledWithEscape, screenPoint)
    }

    private static let invisibleDragImage = NSImage(
        size: CGSize(width: 1, height: 1),
        flipped: false
    ) { _ in
        true
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !isInteractionSuppressed, !isRenaming else { return }
        activateHover()
        let menu = NSMenu(title: "Preview")
        menu.delegate = self
        menu.autoenablesItems = false

        let saveItem = NSMenuItem(
            title: "Save to Downloads",
            action: #selector(saveToDownloadsFromMenu(_:)),
            keyEquivalent: ""
        )
        saveItem.target = self
        saveItem.isEnabled = isDownloadEnabled
        menu.addItem(saveItem)

        let openInPreviewItem = NSMenuItem(
            title: "Open in Preview",
            action: #selector(openInPreviewFromMenu(_:)),
            keyEquivalent: ""
        )
        openInPreviewItem.target = self
        menu.addItem(openInPreviewItem)

        let shareItem = NSMenuItem(
            title: "Share…",
            action: #selector(shareFromMenu(_:)),
            keyEquivalent: ""
        )
        shareItem.target = self
        menu.addItem(shareItem)

        if let recordingConversionMenu {
            let formats = recordingConversionMenu.availableFormats()
            if !formats.isEmpty {
                let convertItem = NSMenuItem(
                    title: "Convert to",
                    action: nil,
                    keyEquivalent: ""
                )
                let convertMenu = NSMenu(title: "Convert to")
                convertMenu.autoenablesItems = false
                for format in formats {
                    let formatItem = NSMenuItem(
                        title: format.displayName,
                        action: #selector(convertRecordingFromMenu(_:)),
                        keyEquivalent: ""
                    )
                    formatItem.target = self
                    formatItem.representedObject = format.rawValue
                    convertMenu.addItem(formatItem)
                }
                convertItem.submenu = convertMenu
                menu.addItem(convertItem)
            }
        }

        if let videoPlaybackMenu, videoPlaybackMenu.isAvailable() {
            let isPlaying = videoPlaybackMenu.isPlaying()

            let playItem = NSMenuItem(
                title: videoPlaybackMenu.playTitle,
                action: #selector(playFromMenu(_:)),
                keyEquivalent: ""
            )
            playItem.target = self
            playItem.isEnabled = !isPlaying
            menu.addItem(playItem)

            let pauseItem = NSMenuItem(
                title: "Pause",
                action: #selector(pauseFromMenu(_:)),
                keyEquivalent: ""
            )
            pauseItem.target = self
            pauseItem.isEnabled = isPlaying
            menu.addItem(pauseItem)
        }

        let quickLookItem = NSMenuItem(
            title: "Quick Look",
            action: #selector(quickLookFromMenu(_:)),
            keyEquivalent: ""
        )
        quickLookItem.target = self
        menu.addItem(quickLookItem)

        let dismissItem = NSMenuItem(
            title: "Dismiss",
            action: #selector(dismissFromMenu(_:)),
            keyEquivalent: ""
        )
        dismissItem.target = self
        menu.addItem(dismissItem)

        let pinItem = NSMenuItem(
            title: "Pin",
            action: #selector(togglePinFromMenu(_:)),
            keyEquivalent: ""
        )
        pinItem.target = self
        pinItem.state = isPinned() ? .on : .off
        menu.addItem(pinItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    func menuWillOpen(_ menu: NSMenu) {
        onContextMenuOpenChange(true)
    }

    func menuDidClose(_ menu: NSMenu) {
        onContextMenuOpenChange(false)
    }

    @objc private func saveToDownloadsFromMenu(_ sender: NSMenuItem) {
        guard isDownloadEnabled else { return }
        isDownloadEnabled = false
        onDownload()
    }

    @objc private func openInPreviewFromMenu(_ sender: NSMenuItem) {
        onOpenInPreview()
    }

    @objc private func shareFromMenu(_ sender: NSMenuItem) {
        // After the context menu has fully closed, so its close doesn't
        // release the preview's hold while the share picker is up.
        DispatchQueue.main.async { [weak self] in self?.onShare() }
    }

    @objc private func convertRecordingFromMenu(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let format = RecordingFormat(rawValue: rawValue) else { return }
        recordingConversionMenu?.onConvert(format)
    }

    @objc private func playFromMenu(_ sender: NSMenuItem) {
        guard let videoPlaybackMenu, !videoPlaybackMenu.isPlaying() else { return }
        onTogglePlayback()
    }

    @objc private func pauseFromMenu(_ sender: NSMenuItem) {
        guard let videoPlaybackMenu, videoPlaybackMenu.isPlaying() else { return }
        onTogglePlayback()
    }

    @objc private func quickLookFromMenu(_ sender: NSMenuItem) {
        onQuickLook()
    }

    @objc private func dismissFromMenu(_ sender: NSMenuItem) {
        onClose()
    }

    @objc private func togglePinFromMenu(_ sender: NSMenuItem) {
        sender.state = onTogglePin() ? .on : .off
    }

    func setDownloadEnabled(_ enabled: Bool) {
        isDownloadEnabled = enabled
    }

    private func setHovering(_ hovering: Bool) {
        guard isHovering != hovering else { return }
        isHovering = hovering
        onHoverChange(hovering)
    }

    private func activateHover() {
        hoverActivationPointer = nil
        refreshHoverState()
    }
}

@MainActor
private final class PreviewFileDragWindow: NSPanel {
    private static let shadowMargin: CGFloat = 24
    private let previewView: PreviewFileDragView

    init(
        image: CGImage,
        previewFrame: CGRect,
        scale: CGFloat
    ) {
        previewView = PreviewFileDragView(
            image: image,
            scale: scale,
            initialSize: previewFrame.size
        )
        let windowFrame = previewFrame.insetBy(
            dx: -Self.shadowMargin,
            dy: -Self.shadowMargin
        )
        super.init(
            contentRect: windowFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        previewView.frame = CGRect(origin: .zero, size: windowFrame.size)
        contentView = previewView
        WindowConfiguration.apply(.passive, to: self, captureRole: .previewVisual)
        setPreviewFrame(previewFrame)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func previewShadowPreferenceDidChange() {
        previewView.previewShadowPreferenceDidChange()
    }

    func setPreviewFrame(_ previewFrame: CGRect) {
        let windowFrame = previewFrame.insetBy(
            dx: -Self.shadowMargin,
            dy: -Self.shadowMargin
        )
        setFrame(windowFrame, display: false)
        previewView.frame = CGRect(origin: .zero, size: windowFrame.size)
        previewView.setPreviewFrame(
            CGRect(
                origin: CGPoint(
                    x: Self.shadowMargin,
                    y: Self.shadowMargin
                ),
                size: previewFrame.size
            )
        )
    }
}

@MainActor
private final class PreviewFileDragView: NSView {
    private let shadowLayer = CALayer()
    private let imageLayer = CALayer()
    private let shadowInset: CGFloat
    private let initialLargestSide: CGFloat
    private let compactSizeRatio: CGFloat

    init(
        image: CGImage,
        scale: CGFloat,
        initialSize: CGSize
    ) {
        shadowInset = 1 / max(1, scale)
        initialLargestSide = max(1, max(initialSize.width, initialSize.height))
        compactSizeRatio = min(
            1,
            ScreenshotFeedbackStyle.previewFileDragMaximumSide / initialLargestSide
        )
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        shadowLayer.backgroundColor = NSColor.black.cgColor
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = ScreenshotFeedbackStyle.shadowOpacity
        shadowLayer.shadowRadius = ScreenshotFeedbackStyle.shadowRadius
        shadowLayer.shadowOffset = ScreenshotFeedbackStyle.shadowOffset
        shadowLayer.isHidden = MotionSettings.shared.hidesPreviewShadows
        layer?.addSublayer(shadowLayer)

        imageLayer.contents = image
        imageLayer.contentsGravity = .resize
        imageLayer.contentsScale = scale
        imageLayer.minificationFilter = .trilinear
        imageLayer.magnificationFilter = .linear
        imageLayer.masksToBounds = true
        imageLayer.borderColor = NSColor.white.withAlphaComponent(
            ScreenshotFeedbackStyle.thumbnailBorderOpacity
        ).cgColor
        imageLayer.borderWidth = 1 / scale
        layer?.addSublayer(imageLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func previewShadowPreferenceDidChange() {
        shadowLayer.isHidden = MotionSettings.shared.hidesPreviewShadows
    }

    func setPreviewFrame(_ frame: CGRect) {
        let currentSizeRatio = min(
            1,
            max(frame.width, frame.height) / initialLargestSide
        )
        let fullSizeProgress: CGFloat
        if compactSizeRatio >= 0.999 {
            fullSizeProgress = 0
        } else {
            fullSizeProgress = min(
                1,
                max(
                    0,
                    (currentSizeRatio - compactSizeRatio) / (1 - compactSizeRatio)
                )
            )
        }
        let cornerRadius = ScreenshotFeedbackStyle.cornerRadius(for: frame.size)
        func interpolate(_ compact: CGFloat, _ full: CGFloat) -> CGFloat {
            compact + (full - compact) * fullSizeProgress
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.frame = frame.insetBy(dx: shadowInset, dy: shadowInset)
        shadowLayer.cornerRadius = max(0, cornerRadius - shadowInset)
        shadowLayer.shadowOpacity = Float(
            interpolate(
                CGFloat(ScreenshotFeedbackStyle.previewFileDragShadowOpacity),
                CGFloat(ScreenshotFeedbackStyle.shadowOpacity)
            )
        )
        shadowLayer.shadowRadius = interpolate(
            ScreenshotFeedbackStyle.previewFileDragShadowRadius,
            ScreenshotFeedbackStyle.shadowRadius
        )
        shadowLayer.shadowOffset = CGSize(
            width: interpolate(
                ScreenshotFeedbackStyle.previewFileDragShadowOffset.width,
                ScreenshotFeedbackStyle.shadowOffset.width
            ),
            height: interpolate(
                ScreenshotFeedbackStyle.previewFileDragShadowOffset.height,
                ScreenshotFeedbackStyle.shadowOffset.height
            )
        )
        shadowLayer.shadowPath = CGPath(
            roundedRect: shadowLayer.bounds,
            cornerWidth: shadowLayer.cornerRadius,
            cornerHeight: shadowLayer.cornerRadius,
            transform: nil
        )
        imageLayer.frame = frame
        imageLayer.cornerRadius = cornerRadius
        CATransaction.commit()
    }
}

@MainActor
private final class ScreenshotPreviewWindow: NSPanel {
    private let previewView: ScreenshotPreviewView
    var onPlaybackStateChange: ((Bool) -> Void)? {
        didSet {
            previewView.onPlaybackStateChange = onPlaybackStateChange
        }
    }

    var chromeLayout: PreviewChromeLayout? {
        previewView.interactionChromeLayout
    }

    var currentPreviewFrame: CGRect {
        previewView.currentPreviewFrame.offsetBy(dx: frame.minX, dy: frame.minY)
    }

    var isEntranceAnimating: Bool {
        previewView.isEntranceAnimating
    }

    var hasVideoPlayback: Bool {
        previewView.hasVideoPlayback
    }

    init(
        screen: NSScreen,
        image: CGImage,
        sourceFrame: CGRect,
        videoURL: URL?,
        videoDuration: TimeInterval?,
        isRecordingPending: Bool,
        pendingLabel: String?
    ) {
        let localSourceFrame = sourceFrame.offsetBy(
            dx: -screen.frame.minX,
            dy: -screen.frame.minY
        )
        previewView = ScreenshotPreviewView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            image: image,
            scale: screen.backingScaleFactor,
            sourceFrame: localSourceFrame,
            videoURL: videoURL,
            videoDuration: videoDuration,
            isRecordingPending: isRecordingPending,
            pendingLabel: pendingLabel
        )

        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        setFrame(screen.frame, display: true)
        contentView = previewView
        WindowConfiguration.apply(.passive, to: self, captureRole: .previewVisual)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func animate(to globalFrame: CGRect, duration: CFTimeInterval, beginTime: CFTimeInterval? = nil) {
        let localFrame = globalFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        previewView.animate(to: localFrame, duration: duration, beginTime: beginTime)
    }

    func movePreview(to globalFrame: CGRect) {
        let localFrame = globalFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        previewView.movePreview(to: localFrame)
    }

    func updateChromeLayout(for globalFrame: CGRect) {
        let localFrame = globalFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        previewView.updateChromeLayout(for: localFrame)
    }

    func fadeInDurationPill() {
        previewView.fadeInDurationPill()
    }

    func setPreviewControlsVisible(_ visible: Bool) {
        previewView.setPreviewControlsVisible(visible)
    }

    func hidePreviewControlsImmediately() {
        previewView.hidePreviewControlsImmediately()
    }

    func fadeOutDownloadButton() {
        previewView.fadeOutDownloadButton()
    }

    func fadeInDownloadButton() {
        previewView.fadeInDownloadButton()
    }


    func togglePlayback() {
        previewView.togglePlayback()
    }

    func stopPlayback() {
        previewView.stopPlayback()
    }

    func previewShadowPreferenceDidChange() {
        previewView.previewShadowPreferenceDidChange()
    }

    func completeRecordingPreview(showsSaveButton: Bool) {
        previewView.completeRecordingPreview(showsSaveButton: showsSaveButton)
    }

    func attachPlayback(_ url: URL) {
        previewView.attachPlayback(url)
    }

    func beginFormatConversion(to format: RecordingFormat) {
        previewView.beginFormatConversion(to: format)
    }

    func completeFormatConversion() {
        previewView.completeFormatConversion()
    }

    func fadeOut(duration: CFTimeInterval, completion: @escaping () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().alphaValue = 0
        } completionHandler: {
            completion()
        }
    }
}

@MainActor
private final class ScreenshotPreviewView: NSView {
    private let shadowLayer = CALayer()
    private let previewLayer = CALayer()
    private let shadowInset: CGFloat
    private let player: AVPlayer?
    var hasVideoPlayback: Bool { player != nil }
    private let playerLayer: AVPlayerLayer?
    private let flashLayer = CALayer()
    private let hoverTintLayer = CALayer()
    private let durationPillView: VideoDurationPillView?
    private let playIconView: VideoPlaybackIconView?
    private let conversionPillView: PreviewTextPillView
    private let downloadButtonView: PreviewControlButtonView
    private let closeButtonView: PreviewControlButtonView
    private let videoDuration: TimeInterval?
    private var playerStatusObservation: NSKeyValueObservation?
    private var playerLayerObservation: NSKeyValueObservation?
    private var playbackEndObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var isPlaying = false
    private var playbackInvalidated = false
    private var previewControlsVisible = false
    private var isConverting: Bool
    /// Off while a recording's file is only being finished: that's quick
    /// enough to need no label.
    private var showsConversionPill: Bool
    private var hidesDownloadWhileConverting: Bool
    private var downloadButtonAvailable = true
    private var hoverControlsFit = true
    private(set) var chromeLayout: PreviewChromeLayout?
    private var settledPreviewFrame: CGRect?

    var interactionChromeLayout: PreviewChromeLayout? {
        guard let chromeLayout, let settledPreviewFrame else { return nil }
        return chromeLayout.offsetBy(dx: -settledPreviewFrame.minX, dy: -settledPreviewFrame.minY)
    }

    var currentPreviewFrame: CGRect {
        previewLayer.presentation()?.frame ?? previewLayer.frame
    }

    var isEntranceAnimating: Bool {
        previewLayer.animation(forKey: "screenshot-to-thumbnail") != nil
    }
    var onPlaybackStateChange: ((Bool) -> Void)?

    init(
        frame frameRect: NSRect,
        image: CGImage,
        scale: CGFloat,
        sourceFrame: CGRect,
        videoURL: URL?,
        videoDuration: TimeInterval?,
        isRecordingPending: Bool,
        pendingLabel: String?
    ) {
        shadowInset = 1 / max(1, scale)
        // A pending recording gets an empty player, its file attached once
        // it's finished (`attachPlayback`).
        let player: AVPlayer? = videoURL.map { AVPlayer(url: $0) }
            ?? (isRecordingPending ? AVPlayer() : nil)
        player?.automaticallyWaitsToMinimizeStalling = true
        self.player = player
        playerLayer = player.map { AVPlayerLayer(player: $0) }
        self.videoDuration = videoDuration
        let durationPillView = videoDuration.map {
            VideoDurationPillView(duration: $0)
        }
        self.durationPillView = durationPillView
        playIconView = player.flatMap { _ in
            durationPillView.map {
                VideoPlaybackIconView(size: $0.intrinsicContentSize.height)
            }
        }
        conversionPillView = PreviewTextPillView(text: pendingLabel ?? "Converting")
        showsConversionPill = !isRecordingPending || pendingLabel != nil
        self.isConverting = isRecordingPending
        hidesDownloadWhileConverting = isRecordingPending
        downloadButtonView = PreviewControlButtonView(
            systemSymbolName: "arrow.down",
            accessibilityDescription: "Save preview to Downloads",
            size: ScreenshotFeedbackStyle.previewControlSize,
            symbolOffset: CGSize(width: -0.5, height: 0.5)
        )
        closeButtonView = PreviewControlButtonView(
            systemSymbolName: "xmark",
            accessibilityDescription: "Close preview",
            size: ScreenshotFeedbackStyle.previewControlSize
        )
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        shadowLayer.frame = sourceFrame.insetBy(dx: shadowInset, dy: shadowInset)
        shadowLayer.backgroundColor = NSColor.black.cgColor
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0
        shadowLayer.shadowRadius = ScreenshotFeedbackStyle.shadowRadius
        shadowLayer.shadowOffset = ScreenshotFeedbackStyle.shadowOffset
        shadowLayer.isHidden = MotionSettings.shared.hidesPreviewShadows
        layer?.addSublayer(shadowLayer)

        previewLayer.frame = sourceFrame
        previewLayer.contents = image
        previewLayer.contentsGravity = .resize
        previewLayer.contentsScale = scale
        previewLayer.minificationFilter = .trilinear
        previewLayer.magnificationFilter = .linear
        previewLayer.masksToBounds = true
        previewLayer.borderColor = NSColor.white.withAlphaComponent(
            ScreenshotFeedbackStyle.thumbnailBorderOpacity
        ).cgColor
        previewLayer.borderWidth = 1 / scale
        layer?.addSublayer(previewLayer)

        if let playerLayer {
            playerLayer.frame = sourceFrame
            playerLayer.videoGravity = .resize
            playerLayer.opacity = 0
            playerLayer.contentsScale = scale
            playerLayer.masksToBounds = true
            playerLayer.borderColor = NSColor.white.withAlphaComponent(
                ScreenshotFeedbackStyle.thumbnailBorderOpacity
            ).cgColor
            playerLayer.borderWidth = 1 / scale
            layer?.addSublayer(playerLayer)
        }

        flashLayer.frame = sourceFrame
        flashLayer.backgroundColor = NSColor.white.cgColor
        flashLayer.opacity = ScreenshotFeedbackStyle.flashOpacity
        flashLayer.masksToBounds = true
        layer?.addSublayer(flashLayer)

        hoverTintLayer.frame = sourceFrame
        hoverTintLayer.backgroundColor = NSColor.black.cgColor
        hoverTintLayer.opacity = 0
        hoverTintLayer.masksToBounds = true
        layer?.addSublayer(hoverTintLayer)

        if let durationPillView {
            durationPillView.alphaValue = 0
            addSubview(durationPillView)
        }
        if let playIconView {
            playIconView.alphaValue = 0
            addSubview(playIconView)
        }
        conversionPillView.alphaValue = 0
        addSubview(conversionPillView)
        downloadButtonView.alphaValue = 0
        addSubview(downloadButtonView)
        closeButtonView.alphaValue = 0
        addSubview(closeButtonView)

        installPlaybackObservers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        playerStatusObservation?.invalidate()
        playerLayerObservation?.invalidate()
        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
        }
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
    }

    func previewShadowPreferenceDidChange() {
        shadowLayer.isHidden = MotionSettings.shared.hidesPreviewShadows
    }

    func togglePlayback() {
        guard !isConverting, let player, player.currentItem != nil, !playbackInvalidated else { return }

        if isPlaying {
            player.pause()
            let seconds = CMTimeGetSeconds(player.currentTime())
            if seconds.isFinite {
                durationPillView?.update(elapsed: max(0, seconds))
            }
            setPlaying(false)
            return
        }

        let currentSeconds = CMTimeGetSeconds(player.currentTime())
        let duration = videoDuration ?? 0
        let reachedEnd = duration > 0
            && currentSeconds.isFinite
            && currentSeconds >= duration - 0.05

        setPlaying(true)
        if reachedEnd {
            durationPillView?.update(elapsed: 0)
            player.seek(
                to: .zero,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { [weak self] finished in
                guard let view = self else { return }
                Task { @MainActor [view] in
                    guard finished,
                          view.isPlaying,
                          !view.playbackInvalidated else { return }
                    view.player?.play()
                    view.revealPlayerLayerIfReady()
                }
            }
        } else {
            durationPillView?.update(elapsed: max(0, currentSeconds.isFinite ? currentSeconds : 0))
            player.play()
            revealPlayerLayerIfReady()
        }
    }

    func stopPlayback() {
        guard !playbackInvalidated else { return }
        playbackInvalidated = true
        player?.pause()
        player?.cancelPendingPrerolls()
        if isPlaying {
            isPlaying = false
            playIconView?.setPlaying(false)
        }

        playerStatusObservation?.invalidate()
        playerStatusObservation = nil
        playerLayerObservation?.invalidate()
        playerLayerObservation = nil
        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
            self.playbackEndObserver = nil
        }
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
    }

    private func installPlaybackObservers() {
        guard let player, let playerLayer else { return }

        // Prime the local recording as soon as AVFoundation is ready. The
        // thumbnail remains visible above the empty player surface, so decode
        // preparation happens during the corner animation without a flash.
        playerStatusObservation = player.observe(
            \.status,
            options: [.initial, .new]
        ) { [weak self] player, _ in
            guard let view = self else { return }
            Task { @MainActor [view] in
                view.playerStatusDidChange(player.status)
            }
        }

        playerLayerObservation = playerLayer.observe(
            \.isReadyForDisplay,
            options: [.initial, .new]
        ) { [weak self] _, _ in
            guard let view = self else { return }
            Task { @MainActor [view] in
                view.revealPlayerLayerIfReady()
            }
        }

        observePlaybackEnd()

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let view = self else { return }
            Task { @MainActor [view] in
                let seconds = CMTimeGetSeconds(time)
                guard seconds.isFinite else { return }
                view.updateElapsedTime(seconds)
            }
        }
    }

    /// The end of the player's item; none yet for a pending recording (a nil
    /// object would hear every item in the app end).
    private func observePlaybackEnd() {
        guard let item = player?.currentItem else { return }
        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let view = self else { return }
            Task { @MainActor [view] in
                view.playbackDidEnd()
            }
        }
    }

    /// A pending recording's file, now it's finished.
    func attachPlayback(_ url: URL) {
        guard let player, player.currentItem == nil, !playbackInvalidated else { return }
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        observePlaybackEnd()
        playerStatusDidChange(player.status)
    }

    private func playerStatusDidChange(_ status: AVPlayer.Status) {
        guard let player, player.currentItem != nil, !playbackInvalidated else { return }
        switch status {
        case .readyToPlay:
            // Apple documents preroll as the way to prime the media pipeline.
            // It is safe for an early play request to cancel this preparation;
            // in that case AVPlayer continues through its normal play path.
            guard player.rate == 0 else { return }
            player.preroll(atRate: 1) { _ in }
        case .failed:
            player.pause()
            setPlaying(false)
            if let error = player.error {
                SnapLog.error(
                    .capture,
                    "recording preview playback failed: \(error.localizedDescription)"
                )
            }
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func revealPlayerLayerIfReady() {
        guard isPlaying,
              let playerLayer,
              playerLayer.isReadyForDisplay,
              playerLayer.opacity < 1 else { return }

        // Keep the generated first frame in front until AVFoundation has a
        // decoded frame. The tiny crossfade covers sub-frame differences
        // without ever exposing the player layer's empty/black state.
        let reveal = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        reveal.fromValue = playerLayer.presentation()?.opacity ?? 0
        reveal.toValue = 1
        reveal.duration = MotionSpec.videoReveal
        reveal.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.opacity = 1
        CATransaction.commit()
        playerLayer.add(reveal, forKey: "video-first-frame-reveal")
    }

    private func playbackDidEnd() {
        guard !playbackInvalidated else { return }
        if let videoDuration {
            durationPillView?.update(elapsed: videoDuration)
        }
        setPlaying(false)
    }

    private func updateElapsedTime(_ seconds: TimeInterval) {
        guard isPlaying, !playbackInvalidated else { return }
        durationPillView?.update(elapsed: max(0, seconds))
    }

    private func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
        playIconView?.setPlaying(playing)
        onPlaybackStateChange?(playing)
    }

    /// With a `beginTime` (media time) the flight is set off for then, held
    /// at its start until it comes, and put on screen now: something else
    /// flying with it (the selection's bar) shares that time, so a busy main
    /// thread can't set them apart.
    func animate(to frame: CGRect, duration: CFTimeInterval, beginTime: CFTimeInterval? = nil) {
        let startBounds = previewLayer.bounds
        let startPosition = previewLayer.position
        let startShadowBounds = shadowLayer.bounds
        let startShadowPosition = shadowLayer.position
        let startShadowCornerRadius = shadowLayer.cornerRadius
        let targetBounds = CGRect(origin: .zero, size: frame.size)
        let targetPosition = CGPoint(x: frame.midX, y: frame.midY)
        let targetCornerRadius = ScreenshotFeedbackStyle.cornerRadius(for: targetBounds.size)
        let timing = ScreenshotFeedbackStyle.animationTimingFunction()

        layoutChrome(in: frame)
        applySettledLayerState(bounds: targetBounds, position: targetPosition)
        func timed(_ animation: CAAnimation, on layer: CALayer) -> CAAnimation {
            guard let beginTime else { return animation }
            animation.beginTime = layer.convertTime(beginTime, from: nil)
            animation.fillMode = .backwards
            return animation
        }

        shadowLayer.add(
            timed(transitionAnimation(
                fromBounds: startShadowBounds,
                fromPosition: startShadowPosition,
                toBounds: shadowBounds(for: targetBounds),
                toPosition: targetPosition,
                duration: duration,
                timing: timing,
                shadowFadesIn: true,
                fromCornerRadius: startShadowCornerRadius,
                toCornerRadius: max(0, targetCornerRadius - shadowInset)
            ), on: shadowLayer),
            forKey: "screenshot-shadow-to-thumbnail"
        )
        previewLayer.add(
            timed(transitionAnimation(
                fromBounds: startBounds,
                fromPosition: startPosition,
                toBounds: targetBounds,
                toPosition: targetPosition,
                duration: duration,
                timing: timing
            ), on: previewLayer),
            forKey: "screenshot-to-thumbnail"
        )
        flashLayer.add(
            timed(transitionAnimation(
                fromBounds: startBounds,
                fromPosition: startPosition,
                toBounds: targetBounds,
                toPosition: targetPosition,
                duration: duration,
                timing: timing,
                fadesOut: true
            ), on: flashLayer),
            forKey: "screenshot-flash-to-thumbnail"
        )
        hoverTintLayer.add(
            timed(transitionAnimation(
                fromBounds: startBounds,
                fromPosition: startPosition,
                toBounds: targetBounds,
                toPosition: targetPosition,
                duration: duration,
                timing: timing
            ), on: hoverTintLayer),
            forKey: "screenshot-hover-to-thumbnail"
        )
        if beginTime != nil {
            CATransaction.flush()
        }
    }

    func movePreview(to frame: CGRect) {
        removeEntranceAnimations()
        guard let settledPreviewFrame else {
            layoutChrome(in: frame)
            applySettledLayerState(
                bounds: CGRect(origin: .zero, size: frame.size),
                position: CGPoint(x: frame.midX, y: frame.midY)
            )
            return
        }

        let deltaX = frame.minX - settledPreviewFrame.minX
        let deltaY = frame.minY - settledPreviewFrame.minY
        chromeLayout = chromeLayout?.offsetBy(dx: deltaX, dy: deltaY)
        self.settledPreviewFrame = frame
        let chromeViews: [NSView?] = [
            durationPillView,
            playIconView,
            conversionPillView,
            downloadButtonView,
            closeButtonView,
        ]
        for chromeView in chromeViews.compactMap({ $0 }) {
            chromeView.frame = chromeView.frame.offsetBy(dx: deltaX, dy: deltaY)
        }
        applySettledLayerState(
            bounds: CGRect(origin: .zero, size: frame.size),
            position: CGPoint(x: frame.midX, y: frame.midY)
        )
    }

    func updateChromeLayout(for frame: CGRect) {
        layoutChrome(in: frame)
    }

    private func removeEntranceAnimations() {
        shadowLayer.removeAnimation(forKey: "screenshot-shadow-to-thumbnail")
        previewLayer.removeAnimation(forKey: "screenshot-to-thumbnail")
        flashLayer.removeAnimation(forKey: "screenshot-flash-to-thumbnail")
        hoverTintLayer.removeAnimation(forKey: "screenshot-hover-to-thumbnail")
    }

    private func layoutChrome(in frame: CGRect) {
        let previouslyFitHoverControls = hoverControlsFit
        let playbackChromeSize = isConverting && showsConversionPill
            ? conversionPillView.intrinsicContentSize
            : playIconView?.intrinsicContentSize
        let layout = PreviewChromeLayout.calculate(
            in: frame,
            durationPillSize: durationPillView?.intrinsicContentSize,
            playbackButtonSize: playbackChromeSize,
            downloadButtonSize: downloadButtonView.intrinsicContentSize,
            closeButtonSize: closeButtonView.intrinsicContentSize
        )
        chromeLayout = layout
        settledPreviewFrame = frame
        hoverControlsFit = layout.showsHoverControls
        if let durationPillView {
            if let durationFrame = layout.durationPill {
                durationPillView.frame = durationFrame
                durationPillView.isHidden = false
            } else {
                durationPillView.isHidden = true
            }
        }
        if let playIconView {
            if let playbackFrame = layout.playbackButton {
                let size = playIconView.intrinsicContentSize
                playIconView.frame = CGRect(
                    x: playbackFrame.maxX - size.width,
                    y: playbackFrame.midY - size.height / 2,
                    width: size.width,
                    height: size.height
                )
                playIconView.isHidden = false
            } else {
                playIconView.isHidden = true
            }
        }
        if isConverting, showsConversionPill, let playbackFrame = layout.playbackButton {
            conversionPillView.frame = playbackFrame
            conversionPillView.isHidden = false
        } else {
            conversionPillView.isHidden = true
        }
        if let closeFrame = layout.closeButton {
            closeButtonView.frame = closeFrame
            closeButtonView.isHidden = false
        } else {
            closeButtonView.isHidden = true
        }
        if let downloadFrame = layout.downloadButton {
            downloadButtonView.frame = downloadFrame
            downloadButtonView.isHidden = false
        } else {
            downloadButtonView.isHidden = true
        }
        if previouslyFitHoverControls != hoverControlsFit {
            let alpha: CGFloat = hoverControlsFit && previewControlsVisible ? 1 : 0
            playIconView?.alphaValue = isConverting ? 0 : alpha
            downloadButtonView.alphaValue = hidesDownloadWhileConverting
                ? 0
                : (downloadButtonAvailable ? alpha : 0)
            closeButtonView.alphaValue = alpha
        }
    }

    private func applySettledLayerState(bounds: CGRect, position: CGPoint) {
        let cornerRadius = ScreenshotFeedbackStyle.cornerRadius(for: bounds.size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for animatedLayer in [previewLayer, flashLayer, hoverTintLayer] {
            animatedLayer.bounds = bounds
            animatedLayer.position = position
            animatedLayer.cornerRadius = cornerRadius
        }
        shadowLayer.bounds = shadowBounds(for: bounds)
        shadowLayer.position = position
        shadowLayer.cornerRadius = max(0, cornerRadius - shadowInset)
        playerLayer?.bounds = bounds
        playerLayer?.position = position
        playerLayer?.cornerRadius = cornerRadius
        shadowLayer.shadowOpacity = ScreenshotFeedbackStyle.shadowOpacity
        flashLayer.opacity = 0
        CATransaction.commit()
    }

    private func shadowBounds(for previewBounds: CGRect) -> CGRect {
        CGRect(
            origin: .zero,
            size: CGSize(
                width: max(0, previewBounds.width - shadowInset * 2),
                height: max(0, previewBounds.height - shadowInset * 2)
            )
        )
    }

    func fadeInDurationPill() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = ScreenshotFeedbackStyle.previewChromeFadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            if hoverControlsFit, let durationPillView, !durationPillView.isHidden {
                durationPillView.animator().alphaValue = 1
            }
            if isConverting, !conversionPillView.isHidden {
                conversionPillView.animator().alphaValue = 1
            }
        }
    }

    func setPreviewControlsVisible(_ visible: Bool) {
        guard previewControlsVisible != visible else { return }
        previewControlsVisible = visible
        animateHoverTint(visible)
        // Compact previews skip hover chrome; right-click menu covers actions.
        guard hoverControlsFit else {
            playIconView?.alphaValue = 0
            downloadButtonView.alphaValue = 0
            closeButtonView.alphaValue = 0
            return
        }
        let alpha: CGFloat = visible ? 1 : 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = ScreenshotFeedbackStyle.previewControlFadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            playIconView?.animator().alphaValue = isConverting ? 0 : alpha
            downloadButtonView.animator().alphaValue = hidesDownloadWhileConverting
                ? 0
                : (downloadButtonAvailable ? alpha : 0)
            closeButtonView.animator().alphaValue = alpha
        }
    }

    func hidePreviewControlsImmediately() {
        previewControlsVisible = false
        hoverTintLayer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverTintLayer.opacity = 0
        CATransaction.commit()

        for control in [playIconView, downloadButtonView, closeButtonView].compactMap({ $0 }) {
            control.layer?.removeAllAnimations()
            control.alphaValue = 0
        }
    }

    private func animateHoverTint(_ visible: Bool) {
        let targetOpacity: Float = visible
            ? ScreenshotFeedbackStyle.previewHoverTintOpacity
            : 0
        let animation = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        animation.fromValue = hoverTintLayer.presentation()?.opacity
            ?? hoverTintLayer.opacity
        animation.toValue = targetOpacity
        animation.duration = ScreenshotFeedbackStyle.previewControlFadeDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverTintLayer.opacity = targetOpacity
        CATransaction.commit()
        hoverTintLayer.add(animation, forKey: "preview-hover-tint")
    }

    func fadeOutDownloadButton() {
        downloadButtonAvailable = false
        guard hoverControlsFit else { return }
        animateDownloadButton(to: 0)
    }

    func fadeInDownloadButton() {
        downloadButtonAvailable = true
        guard hoverControlsFit else { return }
        animateDownloadButton(to: previewControlsVisible ? 1 : 0)
    }

    func completeRecordingPreview(showsSaveButton: Bool) {
        guard isConverting else { return }
        isConverting = false
        hidesDownloadWhileConverting = false
        downloadButtonAvailable = showsSaveButton
        animateHoverTint(previewControlsVisible)

        let targetAlpha: CGFloat = previewControlsVisible && hoverControlsFit ? 1 : 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = ScreenshotFeedbackStyle.previewControlFadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            conversionPillView.animator().alphaValue = 0
            playIconView?.animator().alphaValue = targetAlpha
            downloadButtonView.animator().alphaValue = showsSaveButton ? targetAlpha : 0
        }
    }

    func beginFormatConversion(to format: RecordingFormat) {
        guard !isConverting else { return }
        isConverting = true
        showsConversionPill = true
        hidesDownloadWhileConverting = false
        conversionPillView.setText(
            "Converting to \(format.rawValue)",
            updatesIntrinsicSize: true
        )
        if let settledPreviewFrame {
            layoutChrome(in: settledPreviewFrame)
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = ScreenshotFeedbackStyle.previewControlFadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            playIconView?.animator().alphaValue = 0
            if !conversionPillView.isHidden {
                conversionPillView.animator().alphaValue = 1
            }
        }
    }

    func completeFormatConversion() {
        guard isConverting else { return }
        isConverting = false
        hidesDownloadWhileConverting = false
        animateHoverTint(previewControlsVisible)

        let targetAlpha: CGFloat = previewControlsVisible && hoverControlsFit ? 1 : 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = ScreenshotFeedbackStyle.previewControlFadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            conversionPillView.animator().alphaValue = 0
            playIconView?.animator().alphaValue = targetAlpha
            downloadButtonView.animator().alphaValue = downloadButtonAvailable
                ? targetAlpha
                : 0
        }
    }

    private func animateDownloadButton(to alpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = ScreenshotFeedbackStyle.previewControlDismissDuration
            context.timingFunction = ScreenshotFeedbackStyle
                .previewControlDismissTimingFunction()
            downloadButtonView.animator().alphaValue = alpha
        }
    }

    private func transitionAnimation(
        fromBounds: CGRect,
        fromPosition: CGPoint,
        toBounds: CGRect,
        toPosition: CGPoint,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction,
        fadesOut: Bool = false,
        shadowFadesIn: Bool = false,
        fromCornerRadius: CGFloat = 0,
        toCornerRadius: CGFloat? = nil
    ) -> CAAnimation {
        let boundsAnimation = CABasicAnimation(keyPath: #keyPath(CALayer.bounds))
        boundsAnimation.fromValue = NSValue(rect: fromBounds)
        boundsAnimation.toValue = NSValue(rect: toBounds)

        let positionAnimation = CABasicAnimation(keyPath: #keyPath(CALayer.position))
        positionAnimation.fromValue = NSValue(point: fromPosition)
        positionAnimation.toValue = NSValue(point: toPosition)

        let cornerAnimation = CABasicAnimation(keyPath: #keyPath(CALayer.cornerRadius))
        cornerAnimation.fromValue = fromCornerRadius
        cornerAnimation.toValue = toCornerRadius
            ?? ScreenshotFeedbackStyle.cornerRadius(for: toBounds.size)

        var animations: [CAAnimation] = [
            boundsAnimation,
            positionAnimation,
            cornerAnimation,
        ]
        if fadesOut {
            let opacityAnimation = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
            opacityAnimation.fromValue = ScreenshotFeedbackStyle.flashOpacity
            opacityAnimation.toValue = 0
            animations.append(opacityAnimation)
        }
        if shadowFadesIn {
            let shadowOpacityAnimation = CABasicAnimation(
                keyPath: #keyPath(CALayer.shadowOpacity)
            )
            shadowOpacityAnimation.fromValue = 0
            shadowOpacityAnimation.toValue = ScreenshotFeedbackStyle.shadowOpacity
            animations.append(shadowOpacityAnimation)
        }

        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = duration
        group.timingFunction = timing
        group.isRemovedOnCompletion = true
        return group
    }
}

private final class VideoPlaybackIconView: NSView {
    private let model: VideoPlaybackIconModel
    private let hostingView: NSHostingView<VideoPlaybackIcon>
    private let fixedSize: CGSize

    init(size: CGFloat) {
        let model = VideoPlaybackIconModel()
        let fixedSize = CGSize(width: size, height: size)
        self.model = model
        self.fixedSize = fixedSize
        hostingView = NSHostingView(
            rootView: VideoPlaybackIcon(model: model, size: size)
        )
        super.init(
            frame: CGRect(
                origin: .zero,
                size: fixedSize
            )
        )
        PillChrome.configureShadow(self)
        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        hostingView.sizingOptions = []
        addSubview(hostingView)
        setAccessibilityLabel("Play recording preview")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        fixedSize
    }

    func setPlaying(_ isPlaying: Bool) {
        model.isPlaying = isPlaying
        setAccessibilityLabel(
            isPlaying ? "Pause recording preview" : "Play recording preview"
        )
    }
}

@MainActor
private final class VideoPlaybackIconModel: ObservableObject {
    @Published var isPlaying = false
}

private struct VideoPlaybackIconTransition: ViewModifier {
    let isVisible: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isVisible ? 1 : 0)
            .scaleEffect(isVisible ? 1 : 0.25)
            .blur(radius: isVisible ? 0 : 4)
    }
}

private extension AnyTransition {
    static var previewPlaybackIcon: AnyTransition {
        .modifier(
            active: VideoPlaybackIconTransition(isVisible: false),
            identity: VideoPlaybackIconTransition(isVisible: true)
        )
    }
}

private struct VideoPlaybackIcon: View {
    @ObservedObject var model: VideoPlaybackIconModel
    let size: CGFloat

    var body: some View {
        ZStack {
            if model.isPlaying {
                RoundedPauseIcon(size: size)
                    .transition(.previewPlaybackIcon)
            } else {
                RoundedPlayIcon()
                    .padding(.horizontal, size * 0.16)
                    .padding(.vertical, size * 0.12)
                    .offset(x: 1)
                    .transition(.previewPlaybackIcon)
            }
        }
        .frame(width: size, height: size)
        .animation(
            .spring(duration: MotionSpec.videoPlaybackIcon, bounce: 0),
            value: model.isPlaying
        )
    }
}

private struct RoundedPlayIcon: View {
    var body: some View {
        RoundedPlayShape()
            .fill(Color(nsColor: MeasurementPillLayout.baseFill))
            .overlay {
                RoundedPlayShape()
                    .stroke(
                        Color(nsColor: PillChrome.previewOutline),
                        lineWidth: PillChrome.outlineWidth
                    )
            }
    }
}

private struct RoundedPlayShape: Shape {
    func path(in rect: CGRect) -> Path {
        let vertices = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.midY),
        ]
        let cornerInset = rect.width * 0.19

        func insetPoint(_ vertex: CGPoint, toward point: CGPoint) -> CGPoint {
            let dx = point.x - vertex.x
            let dy = point.y - vertex.y
            let length = hypot(dx, dy)
            guard length > 0 else { return vertex }
            return CGPoint(
                x: vertex.x + dx / length * cornerInset,
                y: vertex.y + dy / length * cornerInset
            )
        }

        var icon = Path()
        icon.move(to: insetPoint(vertices[0], toward: vertices[2]))
        for index in vertices.indices {
            let vertex = vertices[index]
            let previous = vertices[(index + vertices.count - 1) % vertices.count]
            let next = vertices[(index + 1) % vertices.count]
            let curveStart = insetPoint(vertex, toward: previous)
            let curveEnd = insetPoint(vertex, toward: next)
            icon.addLine(to: curveStart)
            icon.addCurve(
                to: curveEnd,
                control1: CGPoint(
                    x: curveStart.x + (vertex.x - curveStart.x) * 2 / 3,
                    y: curveStart.y + (vertex.y - curveStart.y) * 2 / 3
                ),
                control2: CGPoint(
                    x: curveEnd.x + (vertex.x - curveEnd.x) * 2 / 3,
                    y: curveEnd.y + (vertex.y - curveEnd.y) * 2 / 3
                )
            )
        }
        icon.closeSubpath()
        return icon
    }
}

private struct RoundedPauseIcon: View {
    let size: CGFloat

    var body: some View {
        HStack(spacing: size * 0.14) {
            pauseBar
            pauseBar
        }
        .frame(width: size, height: size)
    }

    private var pauseBar: some View {
        RoundedRectangle(cornerRadius: size * 0.11, style: .continuous)
            .fill(Color(nsColor: MeasurementPillLayout.baseFill))
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.11, style: .continuous)
                    .stroke(
                        Color(nsColor: PillChrome.previewOutline),
                        lineWidth: PillChrome.outlineWidth
                    )
            }
            .frame(width: size * 0.22, height: size * 0.7)
    }
}

@MainActor
private final class PreviewControlButtonView: NSView {
    private let symbolView: NSImageView
    private let symbolOffset: CGSize
    private let fixedSize: CGSize
    private let loadingModel: PreviewSaveControlIconModel?
    private let loadingHostingView: NSHostingView<PreviewSaveControlIcon>?
    private let accessibilityDescription: String

    init(
        systemSymbolName: String,
        accessibilityDescription: String,
        size: CGFloat,
        symbolOffset: CGSize = .zero,
        supportsLoading: Bool = false
    ) {
        let image = NSImage(
            systemSymbolName: systemSymbolName,
            accessibilityDescription: accessibilityDescription
        ) ?? NSImage(size: .zero)
        let fixedSize = CGSize(width: size, height: size)
        symbolView = NSImageView(image: image)
        self.symbolOffset = symbolOffset
        self.fixedSize = fixedSize
        self.accessibilityDescription = accessibilityDescription
        let loadingModel = supportsLoading ? PreviewSaveControlIconModel() : nil
        self.loadingModel = loadingModel
        loadingHostingView = loadingModel.map {
            NSHostingView(rootView: PreviewSaveControlIcon(
                model: $0, symbol: systemSymbolName, size: size, symbolOffset: symbolOffset
            ))
        }
        super.init(
            frame: CGRect(
                origin: .zero,
                size: fixedSize
            )
        )

        symbolView.frame = bounds.offsetBy(
            dx: symbolOffset.width,
            dy: symbolOffset.height
        )
        symbolView.imageAlignment = .alignCenter
        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.contentTintColor = MeasurementPillLayout.labelColor
        symbolView.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: size * 0.46,
            weight: .bold
        )
        if let loadingHostingView {
            loadingHostingView.frame = bounds
            loadingHostingView.autoresizingMask = [.width, .height]
            loadingHostingView.sizingOptions = []
            addSubview(loadingHostingView)
        } else {
            addSubview(symbolView)
        }
        setAccessibilityLabel(accessibilityDescription)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        fixedSize
    }

    override func layout() {
        super.layout()
        loadingHostingView?.frame = bounds
        symbolView.frame = bounds.offsetBy(
            dx: symbolOffset.width,
            dy: symbolOffset.height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        PillChrome.drawPreviewChrome(in: bounds)
    }

    func setLoading(_ loading: Bool) {
        loadingModel?.isLoading = loading
        setAccessibilityLabel(loading ? "Saving capture" : accessibilityDescription)
    }
}

@MainActor
private final class PreviewSaveControlIconModel: ObservableObject {
    @Published var isLoading = false
}

private struct PreviewSaveControlIcon: View {
    @ObservedObject var model: PreviewSaveControlIconModel
    let symbol: String
    let size: CGFloat
    let symbolOffset: CGSize

    var body: some View {
        ZStack {
            if model.isLoading {
                PreviewNativeSaveSpinner()
                    .frame(width: 12, height: 12)
                    .transition(.previewPlaybackIcon)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .bold))
                    .foregroundStyle(Color(nsColor: MeasurementPillLayout.labelColor))
                    .offset(x: symbolOffset.width, y: -symbolOffset.height)
                    .transition(.previewPlaybackIcon)
            }
        }
        .frame(width: size, height: size)
        .animation(.spring(duration: MotionSpec.videoPlaybackIcon, bounce: 0), value: model.isLoading)
    }
}

private struct PreviewNativeSaveSpinner: NSViewRepresentable {
    func makeNSView(context: Context) -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.startAnimation(nil)
        return spinner
    }

    func updateNSView(_ spinner: NSProgressIndicator, context: Context) {}

    static func dismantleNSView(_ spinner: NSProgressIndicator, coordinator: ()) {
        spinner.stopAnimation(nil)
    }
}

/// Presents a file in the system Quick Look panel.
///
/// Uses a temporary key window so the responder-chain based `QLPreviewPanel`
/// controller protocol works from this LSUIElement menu-bar app.
@MainActor
private final class PreviewQuickLookPresenter: NSResponder, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = PreviewQuickLookPresenter()

    private var itemURL: URL?
    private var hostWindow: QuickLookHostWindow?

    private override init() {
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(_ url: URL) {
        itemURL = url

        let window = hostWindow ?? makeHostWindow()
        hostWindow = window
        window.nextResponder = self

        SnapApplicationActivation.activateForTransientUI(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        guard let panel = QLPreviewPanel.shared() else {
            openWithQLManage(url)
            return
        }

        // With our host as the key window, makeKeyAndOrderFront discovers this
        // responder via acceptsPreviewPanelControl / beginPreviewPanelControl.
        panel.makeKeyAndOrderFront(nil)
        // Some macOS versions skip discovery for invisible hosts; always ensure
        // the panel has a data source so Quick Look still appears.
        if panel.dataSource == nil {
            panel.dataSource = self
            panel.delegate = self
            panel.reloadData()
        }
        if !panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        itemURL != nil
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
        itemURL = nil
        hostWindow?.orderOut(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        itemURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        itemURL as NSURL?
    }

    private func makeHostWindow() -> QuickLookHostWindow {
        let window = QuickLookHostWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.alphaValue = 0
        window.hasShadow = false
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        return window
    }

    private func openWithQLManage(_ url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
        process.arguments = ["-p", url.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            SnapLog.error(
                .capture,
                "qlmanage Quick Look fallback failed: \(error.localizedDescription)"
            )
        }
    }
}

private final class QuickLookHostWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
