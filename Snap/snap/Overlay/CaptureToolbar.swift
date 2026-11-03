//
//  CaptureToolbar.swift
//  snap
//
//  A floating bar along the bottom of the screen with every way to capture:
//  pictures (area, window, screen, page, full page), recordings (area,
//  screen), measuring, text and colour. Pictures and recordings each end
//  in a settings key for their saved settings; right-clicking a key picks
//  options for that one capture, then starts it. In the capture viewer's
//  style: its grey keys, rounded to match the bar at each end, names in a
//  popover on hover, and options in a native popover.
//
//  It takes the keys while it's up, as Spotlight does, without making Snap
//  the app in front: that app stays frontmost, so Window and Page capture
//  it, and the bar's popovers draw as they should (a popover in an app
//  without focus is drawn dimmed, dark at the top). A key's press hides the
//  bar, then does what it says; the keys go back to that app.
//
//  The same bar, with what can be done with an area, sits under a measure-
//  mode selection once it has closed in (SelectionActionBarController),
//  moving above it when there isn't room below.
//

import AppKit
import QuartzCore
import SharedUI
import SwiftUI

@MainActor
final class CaptureToolbarController {
    static let shared = CaptureToolbarController()

    private var panel: CaptureToolbarPanel?
    private(set) var isShown = false
    private static let bottomGap: CGFloat = 20

    /// The toolbar's shortcut: shows it, or hides it if it's up.
    func toggle() {
        isShown ? hide() : show()
    }

    /// Along the bottom of the screen the pointer is on.
    func show() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let panel = panel ?? CaptureToolbarPanel(
            barView: CaptureToolbarView(
                groups: CaptureToolbarView.captureGroups,
                popoverEdge: .maxY,
                // Out of the way first, then the capture, so nothing of the
                // bar is in it or in the way of choosing an area.
                perform: { key, options in
                    CaptureToolbarController.shared.hide { key.start(with: options) }
                },
                onClose: { CaptureToolbarController.shared.hide() }
            ),
            takesKeys: true,
            onEscape: { _ = CaptureToolbarController.shared.handleEscape() }
        )
        self.panel = panel
        let size = panel.barSize
        let visible = screen.visibleFrame
        panel.present(
            at: CGRect(
                x: (visible.midX - size.width / 2).rounded(),
                y: visible.minY + Self.bottomGap,
                width: size.width,
                height: size.height
            ),
            // Rising into place.
            entranceOffset: -CaptureToolbarPanel.entranceTravel
        )
        isShown = true
        HotkeyManager.shared.setCaptureToolbarShown(true)
    }

    /// Escape, ×, the shortcut, or a key doing its job.
    func hide(completion: (() -> Void)? = nil) {
        guard isShown, let panel else {
            completion?()
            return
        }
        isShown = false
        HotkeyManager.shared.setCaptureToolbarShown(false)
        panel.dismiss(completion: completion)
    }

    /// Escape: closes the options first, then the bar.
    func handleEscape() -> Bool {
        guard isShown, let panel else { return false }
        if !panel.closeOptions() {
            hide()
        }
        return true
    }
}

// MARK: - Alongside a selection

/// Alongside a measure-mode selection once it has closed in: what can be done
/// with that area (copy, save, record, its text, its size), in the capture
/// toolbar's style, coming down into place. It follows the selection as ⌥
/// resizes it, and goes when the selection does.
@MainActor
final class SelectionActionBarController {
    static let shared = SelectionActionBarController()

    private var panel: CaptureToolbarPanel?
    private var barView: CaptureToolbarView?
    private var isShown = false
    /// Gone for a key that ends the selection: it stays gone, even if the
    /// selection is shown again on the way out, until the next one.
    private var isDismissedForAction = false
    /// Below `selection` (global coordinates), or above if it won't fit:
    /// comes in the first time, then follows it.
    func show(for selection: CGRect) {
        guard !isDismissedForAction else { return }
        let barView = barView ?? CaptureToolbarView(
            groups: CaptureToolbarView.selectionGroups,
            popoverEdge: .minY,
            perform: { key, options in
                guard key.endsSelection() else {
                    key.start(with: options)
                    return
                }
                // Stopping a recording: its preview takes the bar along, on
                // its own flight from the same moment.
                if key.recordsArea, MeasurementSession.shared.isSelectionRecordingActive {
                    key.start(with: options)
                    return
                }
                // A key that ends the selection takes the bar with it at once,
                // along the way its capture will fly, and only then starts
                // (finishing a recording can keep Snap busy a moment).
                SelectionActionBarController.shared.dismissForAction(flyingTo: key.flightPlacement())
                DispatchQueue.main.async { key.start(with: options) }
            },
            onClose: {
                SelectionActionBarController.shared.dismissForAction()
                MeasurementSession.shared.handleEscape()
            },
            onExpand: {
                SelectionActionBarController.shared.expand()
            }
        )
        self.barView = barView
        let panel = panel ?? CaptureToolbarPanel(
            barView: barView,
            // Snap is in front while measuring; the selection keeps the keys.
            takesKeys: false
        )
        self.panel = panel
        // Back from a recording that never started.
        if barView.isRecording, !MeasurementSession.shared.isSelectionRecordingActive {
            barView.setRecording(false, animated: true)
        }
        if isShown {
            let layout = Self.layout(for: panel.barSize, selection: selection)
            barView.popoverEdge = layout.isAboveSelection ? .maxY : .minY
            panel.move(to: layout.frame)
            // The selection's input window is ordered front on each update.
            // Keep the buttons clickable even if neither side has room.
            panel.orderFrontRegardless()
            return
        }
        isShown = true
        // A small area gets the few keys that matter most, to open out from;
        // one drawn to record (⌘⇧8) is recording at once, with nothing to
        // open out to until it's done.
        barView.setCompact(
            selection.width < barView.fullBarWidth,
            expandable: AppState.shared.selectionVisualStyle != .recording
        )
        let layout = Self.layout(for: barView.frame.size, selection: selection)
        barView.popoverEdge = layout.isAboveSelection ? .maxY : .minY
        panel.present(
            at: layout.frame,
            entranceOffset: layout.isAboveSelection
                ? -CaptureToolbarPanel.entranceTravel : CaptureToolbarPanel.entranceTravel
        )
        // Kept out of the selection's own captures, should it overlap.
        let excluded = CaptureExclusionRegistry.shared.windowNumbers
        Task { await ScreenCaptureService.shared.setExcludedWindowNumbers(excluded) }
    }

    /// The selection has gone (or the bar with it).
    func hide() {
        isDismissedForAction = false
        dismiss()
    }

    /// A key ending the selection was pressed: out of the way straight
    /// away, not when the selection catches up; with a `placement`, setting
    /// off with the selection toward that corner's preview as it fades.
    func dismissForAction(flyingTo placement: PreviewPlacement? = nil) {
        isDismissedForAction = true
        guard let placement, let corner = placement.stackCorner,
              let selection = MeasurementSession.shared.committedSelectionRect,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: selection.midX, y: selection.midY)) }) ?? NSScreen.main
        else {
            dismiss()
            return
        }
        // The preview's own frame for this shape, in that corner.
        let size = ScreenGeometry.previewFrame(aspectRatio: selection.width / max(1, selection.height), on: screen).size
        let destination = corner.frame(for: size, in: screen.visibleFrame, inset: ScreenshotFeedbackStyle.edgeInset)
        dismiss(following: (selection, destination))
    }

    /// A recording has stopped and its preview is flying from `source` to
    /// `destination`, setting off at `beginTime` (media time): the bar goes
    /// with it, on the same curve from the same moment.
    func dismiss(flyingFrom source: CGRect, to destination: CGRect, beginningAt beginTime: CFTimeInterval) {
        isDismissedForAction = true
        dismiss(following: (source, destination), beginTime: beginTime)
    }

    /// The compact bar's Show All: the window widens to the whole bar's
    /// place under the selection at once (unseen, as only the bar is drawn),
    /// then the bar springs out within it.
    func expand() {
        guard isShown, let panel, let barView, barView.isCompact,
              let selection = MeasurementSession.shared.committedSelectionRect else { return }
        let shown = panel.barFrame
        let size = barView.size(compact: false)
        let layout = Self.layout(for: size, selection: selection)
        let target = layout.frame
        barView.popoverEdge = layout.isAboveSelection ? .maxY : .minY
        panel.disableScreenUpdatesUntilFlush()
        panel.setFrame(panel.windowFrame(forBar: target), display: false)
        barView.frame = CGRect(origin: CGPoint(x: 0, y: CaptureToolbarPanel.motionRoom), size: size)
        barView.expand(shiftingBy: CGVector(dx: shown.minX - target.minX, dy: shown.minY - target.minY))
        panel.displayIfNeeded()
        // The window's shadow follows the bar once it has settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak panel] in
            panel?.invalidateShadow()
        }
    }

    /// The pressed key didn't end the selection after all.
    func reappear() {
        isDismissedForAction = false
        if let selection = MeasurementSession.shared.committedSelectionRect {
            show(for: selection)
        }
    }

    /// The area has started recording: the bar stays, its record key now a
    /// stop key counting up.
    func recordingDidStart() {
        guard isShown else { return }
        barView?.setRecording(true, animated: true)
    }

    private func dismiss(
        following flight: (from: CGRect, to: CGRect)? = nil,
        beginTime: CFTimeInterval? = nil
    ) {
        guard isShown, let panel else { return }
        isShown = false
        // Without a flight it's going with the selection (×, Escape), so it
        // fades as the selection does.
        panel.dismiss(following: flight, beginTime: beginTime, fadesWithSelection: flight == nil) { [weak self] in
            // Ready for the next selection.
            self?.barView?.setRecording(false, animated: false)
        }
    }

    private static func layout(for size: CGSize, selection: CGRect) -> SelectionActionBarLayout {
        SelectionActionBarLayout(
            size: size,
            selection: selection,
            visibleFrame: ScreenGeometry.screen(for: selection)?.visibleFrame ?? selection
        )
    }
}

// MARK: - Panel

@MainActor
private final class CaptureToolbarPanel: NSPanel {
    private let barView: CaptureToolbarView
    private let takesKeys: Bool
    private let onEscape: (() -> Void)?

    /// `takesKeys`: key while up, without activating Snap (the capture
    /// toolbar, so its popovers draw as active); a bar shown while Snap is
    /// already in front leaves the keys where they are.
    init(barView: CaptureToolbarView, takesKeys: Bool, onEscape: (() -> Void)? = nil) {
        self.barView = barView
        self.takesKeys = takesKeys
        self.onEscape = onEscape
        let windowSize = CGSize(width: barView.frame.width, height: barView.frame.height + Self.motionRoom * 2)
        super.init(
            contentRect: CGRect(origin: .zero, size: windowSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Held in a plain view, so it can move within the window on its way
        // in and out.
        let container = NSView(frame: CGRect(origin: .zero, size: windowSize))
        container.wantsLayer = true
        barView.setFrameOrigin(CGPoint(x: 0, y: Self.motionRoom))
        container.addSubview(barView)
        contentView = container
        var policy = OverlayWindowPolicy.interactive
        policy.ignoresCycle = true
        policy.floatingPanel = true
        // Enumerable, so captures leave it out by its number.
        policy.sharingType = .readOnly
        WindowConfiguration.apply(policy, to: self)
        hasShadow = true
    }

    // Key without activating Snap (it's a non-activating panel).
    override var canBecomeKey: Bool { takesKeys }
    override var canBecomeMain: Bool { false }

    /// Escape when the bar has the keys (the global Escape usually gets
    /// there first).
    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    /// Clear room above and below the bar in its window, for it to travel
    /// in on its way in and out without being cut off.
    static let motionRoom: CGFloat = 8

    /// Where the bar itself is (its window has `motionRoom` around it).
    var barFrame: CGRect { frame.insetBy(dx: 0, dy: Self.motionRoom) }
    var barSize: CGSize { barView.frame.size }

    func windowFrame(forBar barFrame: CGRect) -> CGRect {
        barFrame.insetBy(dx: 0, dy: -Self.motionRoom)
    }

    /// Shows the bar at `target` (the bar's own frame), coming in from
    /// `entranceOffset` points up (positive) or down (negative) of it as it
    /// grows and fades in.
    func present(at target: CGRect, entranceOffset: CGFloat) {
        let windowTarget = windowFrame(forBar: target)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration: CFTimeInterval = reduceMotion ? 0.15 : 0.24
        let timing = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
        // Shown again while fading out where it is now: it turns around from
        // just as it is on screen, so it can be toggled as fast as you like.
        let reversesExit = isExiting && isExitingWhole && isVisible && frame == windowTarget
        if isExiting {
            dismissalGeneration += 1
            isExiting = false
            if !reversesExit {
                resetAfterDismissal()
                orderOut(nil)
            }
        }
        barView.refresh()
        lastEntranceOffset = entranceOffset
        if reversesExit {
            ignoresMouseEvents = false
            if let layer = barView.layer {
                let shown = layer.presentation()?.transform ?? CATransform3DIdentity
                layer.removeAnimation(forKey: "bar-exit-away")
                if !reduceMotion {
                    barView.travel(from: shown, duration: duration, timing: timing)
                }
            }
            if takesKeys {
                makeKey()
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = timing
                animator().alphaValue = 1
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated { self?.invalidateShadow() }
            }
            return
        }
        barView.setFrameOrigin(CGPoint(x: 0, y: Self.motionRoom))
        let isAppearing = !isVisible || alphaValue < 1
        // The window goes straight to its place; the bar travels within it,
        // drawn by Core Animation in fractions of a pixel. (Moving the window
        // itself goes in whole pixels, so the curve's slow end showed as a
        // last 1px jump.)
        if isAppearing {
            setFrame(windowTarget, display: false)
            alphaValue = 0
            if !reduceMotion {
                barView.travel(
                    from: Self.offsetAndScaled(dy: entranceOffset, scale: Self.entranceScale, in: barView.bounds),
                    duration: duration,
                    timing: timing
                )
            }
        }
        orderFrontRegardless()
        if takesKeys {
            makeKey()
        }
        invalidateShadow()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = timing
            if !isAppearing {
                animator().setFrame(windowTarget, display: true)
            }
            animator().alphaValue = 1
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.invalidateShadow() }
        }
    }

    /// How far it travels, and how small it starts, as it comes in.
    static let entranceTravel: CGFloat = 6
    private static let entranceScale: CGFloat = 0.95
    /// On its way out (not with a flight): quicker, back a little of the
    /// way it came, and only a touch smaller.
    private static let exitDuration: CFTimeInterval = 0.09
    private static let exitTravelFraction: CGFloat = 0.5
    private static let exitScale: CGFloat = 0.98
    private var lastEntranceOffset: CGFloat = 0

    /// Moved by `dy` and scaled by `scale` about the middle of `bounds` (a
    /// view's layer turns about its corner).
    private static func offsetAndScaled(dy: CGFloat, scale: CGFloat, in bounds: CGRect) -> CATransform3D {
        var transform = CATransform3DMakeTranslation(bounds.midX, bounds.midY + dy, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        return CATransform3DTranslate(transform, -bounds.midX, -bounds.midY, 0)
    }

    /// Follows what it belongs to (a selection being resized), at once.
    func move(to target: CGRect) {
        let windowTarget = windowFrame(forBar: target)
        guard frame != windowTarget else { return }
        setFrame(windowTarget, display: true)
    }

    /// How long it takes to fade on its way out.
    static let exitFade: CFTimeInterval = 0.16
    private var isExiting = false
    /// The exit under way is the whole-window fade (not a flight), which
    /// `present` can turn around where it is.
    private var isExitingWhole = false
    private var dismissalGeneration = 0

    /// Fades out, drawn by Core Animation so it goes at once even while
    /// Snap is busy (finishing a recording). With a `flight` (a selection
    /// flying to a corner preview) it travels and shrinks with it, on the
    /// same curve, gone long before it lands. With a `beginTime` (media
    /// time, shared with what it follows) it holds still until then.
    /// `fadesWithSelection`: as the selection's own chrome fades (×, Escape),
    /// at its rate and on its curve.
    func dismiss(
        following flight: (from: CGRect, to: CGRect)? = nil,
        beginTime: CFTimeInterval? = nil,
        fadesWithSelection: Bool = false,
        completion: (() -> Void)?
    ) {
        barView.dismissPopovers()
        guard let layer = barView.layer, isVisible else {
            orderOut(nil)
            completion?()
            return
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard flight != nil, !reduceMotion else {
            fadeOutWhole(fadesWithSelection: fadesWithSelection, completion: completion)
            return
        }
        // The window's shadow is drawn from the bar as it last settled and
        // can't travel with it.
        hasShadow = false
        var travel = CATransform3DIdentity
        var travelDuration: CFTimeInterval = 0
        if let flight, !reduceMotion, let screen = screen ?? NSScreen.main {
            // The whole screen, so the bar can travel within the window.
            let shown = barFrame
            setFrame(screen.frame, display: false)
            barView.setFrameOrigin(CGPoint(x: shown.minX - screen.frame.minX, y: shown.minY - screen.frame.minY))
            displayIfNeeded()
            // Where a point under the selection goes as it flies.
            let scale = flight.to.width / max(1, flight.from.width)
            let start = CGPoint(x: shown.midX, y: shown.midY)
            let end = CGPoint(
                x: flight.to.midX + (start.x - flight.from.midX) * scale,
                y: flight.to.midY + (start.y - flight.from.midY) * scale
            )
            let middle = CGPoint(x: barView.bounds.midX, y: barView.bounds.midY)
            travel = CATransform3DMakeTranslation(end.x - start.x + middle.x, end.y - start.y + middle.y, 0)
            travel = CATransform3DScale(travel, scale, scale, 1)
            travel = CATransform3DTranslate(travel, -middle.x, -middle.y, 0)
            travelDuration = ScreenshotFeedbackStyle.animationDuration
        }
        // Nothing to click on its way out.
        ignoresMouseEvents = true
        isExiting = true
        isExitingWhole = false
        dismissalGeneration += 1
        let generation = dismissalGeneration
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.dismissalGeneration == generation else { return }
                self.isExiting = false
                self.orderOut(nil)
                self.resetAfterDismissal()
                completion?()
            }
        }
        let fade = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        fade.fromValue = layer.presentation()?.opacity ?? 1
        fade.toValue = 0
        if fadesWithSelection {
            fade.duration = MotionSpec.chromeFade
            fade.timingFunction = DisplayAnimationCurve.easeOut.mediaTimingFunction()
        } else {
            fade.duration = Self.exitFade
            fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        }
        if let beginTime {
            fade.beginTime = layer.convertTime(beginTime, from: nil)
            fade.fillMode = .backwards
        }
        // Through the view, not just its layer: AppKit puts the layer back to
        // the view's alpha when it next updates it (a closing tooltip will),
        // which would flash the bar back in mid-fade.
        barView.alphaValue = 0
        layer.add(fade, forKey: "bar-exit-fade")
        if travelDuration > 0 {
            let move = CABasicAnimation(keyPath: #keyPath(CALayer.transform))
            move.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            move.toValue = NSValue(caTransform3D: travel)
            // As far as it gets while it's still to be seen.
            move.duration = travelDuration
            move.timingFunction = ScreenshotFeedbackStyle.animationTimingFunction()
            move.fillMode = beginTime == nil ? .forwards : .both
            move.isRemovedOnCompletion = false
            if let beginTime {
                move.beginTime = layer.convertTime(beginTime, from: nil)
            }
            layer.add(move, forKey: "bar-exit-flight")
        }
        CATransaction.commit()
        // On screen now, before whatever comes next takes the main thread.
        CATransaction.flush()
    }

    /// Fades out as it came in: the whole window, its shadow with it, so it
    /// goes as one (fading only the bar left the window's shadow behind),
    /// the bar slipping a little back the way it came and shrinking a touch.
    /// It starts from just as it is, even partway in, and `present` can turn
    /// it around partway out.
    private func fadeOutWhole(fadesWithSelection: Bool, completion: (() -> Void)?) {
        ignoresMouseEvents = true
        isExiting = true
        isExitingWhole = true
        dismissalGeneration += 1
        let generation = dismissalGeneration
        let duration = fadesWithSelection ? MotionSpec.chromeFade : Self.exitDuration
        let timing = fadesWithSelection
            ? DisplayAnimationCurve.easeOut.mediaTimingFunction()
            : CAMediaTimingFunction(name: .easeIn)
        if let layer = barView.layer {
            let shown = layer.presentation()?.transform ?? CATransform3DIdentity
            layer.removeAnimation(forKey: "capture-toolbar-entrance")
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let away = CABasicAnimation(keyPath: #keyPath(CALayer.transform))
                away.fromValue = NSValue(caTransform3D: shown)
                away.toValue = NSValue(caTransform3D: Self.offsetAndScaled(
                    dy: lastEntranceOffset * Self.exitTravelFraction,
                    scale: Self.exitScale,
                    in: barView.bounds
                ))
                away.duration = duration
                away.timingFunction = timing
                away.fillMode = .forwards
                away.isRemovedOnCompletion = false
                layer.add(away, forKey: "bar-exit-away")
            }
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = timing
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.dismissalGeneration == generation else { return }
                self.isExiting = false
                self.orderOut(nil)
                self.resetAfterDismissal()
                completion?()
            }
        }
    }

    /// Back as it was, for next time.
    private func resetAfterDismissal() {
        guard let layer = barView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "bar-exit-flight")
        layer.removeAnimation(forKey: "bar-exit-fade")
        layer.removeAnimation(forKey: "bar-exit-away")
        barView.alphaValue = 1
        CATransaction.commit()
        barView.setFrameOrigin(CGPoint(x: 0, y: Self.motionRoom))
        setContentSize(CGSize(width: barView.frame.width, height: barView.frame.height + Self.motionRoom * 2))
        hasShadow = true
        ignoresMouseEvents = false
    }

    /// Whether there were options open to close.
    func closeOptions() -> Bool {
        barView.closeOptions()
    }
}

// MARK: - Bar

/// What a key's options are about.
private enum CaptureToolbarOptionsKind {
    case picture, recording, text, color
    /// A picture of an area already chosen: only whether the cursor shows.
    case areaPicture
}

/// A key on a bar: what it shows, its shortcut, its one-time options and
/// what it does.
@MainActor
private struct CaptureToolbarKey {
    let title: String
    let symbol: String
    /// Its shortcut, shown in its name.
    let shortcut: () -> String?
    /// Its options, for a right-click (one capture only).
    let options: CaptureToolbarOptionsKind?
    /// Whether pressing it now ends what the bar is for (the selection),
    /// so the bar goes at once rather than when that catches up.
    let endsSelection: () -> Bool
    /// Records the area: while that's going it's a stop key with a timer.
    let recordsArea: Bool
    /// Where what it makes now lands, flying from the selection to a corner
    /// preview (the bar goes along); `nil` when nothing flies.
    let flightPlacement: () -> PreviewPlacement?
    /// One of the few keys a compact bar (under a small area) keeps.
    let inCompactBar: Bool
    /// Stays on while the area records (the rest step back).
    let worksWhileRecording: Bool
    let run: () async -> Void

    init(
        title: String,
        symbol: String,
        shortcut: AppShortcutAction? = nil,
        shortcutText: String? = nil,
        options: CaptureToolbarOptionsKind?,
        endsSelection: @escaping () -> Bool = { false },
        recordsArea: Bool = false,
        flightPlacement: @escaping () -> PreviewPlacement? = { nil },
        inCompactBar: Bool = false,
        worksWhileRecording: Bool = false,
        run: @escaping () async -> Void
    ) {
        self.flightPlacement = flightPlacement
        self.inCompactBar = inCompactBar
        self.worksWhileRecording = worksWhileRecording
        self.title = title
        self.symbol = symbol
        self.shortcut = { shortcut.flatMap { AppSettings.shared.shortcut(for: $0)?.displayString } ?? shortcutText }
        self.options = options
        self.endsSelection = endsSelection
        self.recordsArea = recordsArea
        self.run = run
    }

    /// Runs it, with `options` for this time only if there are any.
    func start(with options: CaptureOptions?) {
        Task { @MainActor in
            if let options {
                await AppSettings.shared.withCaptureOptions(options) { await run() }
            } else {
                await run()
            }
        }
    }
}

private enum CaptureToolbarSlot {
    case key(CaptureToolbarKey)
    /// The saved settings for a group's keys.
    case settings(CaptureToolbarOptionsKind)
    /// On a compact bar: opens it out into the whole bar.
    case expand
    case close
}

@MainActor
private final class CaptureToolbarView: NSView {
    static let height: CGFloat = 52
    static let padding: CGFloat = 8
    static let keyWidth: CGFloat = 44
    static let keyGap: CGFloat = 6
    /// Between groups, with a thin line in the middle.
    static let groupGap: CGFloat = 17
    static let keyRadius: CGFloat = 8
    /// Concentric with the bar's round ends.
    static var outerKeyRadius: CGFloat { height / 2 - padding }

    private typealias OptionsKind = CaptureToolbarOptionsKind
    private typealias Key = CaptureToolbarKey
    private typealias Slot = CaptureToolbarSlot

    private let groups: [[Slot]]
    /// Popovers and names open away from the selection as the bar switches sides.
    var popoverEdge: NSRectEdge {
        didSet {
            guard popoverEdge != oldValue else { return }
            dismissPopovers()
            hint.preferredEdge = popoverEdge
        }
    }
    private let performKey: (Key, CaptureOptions?) -> Void
    private let onClose: () -> Void
    private let onExpand: (() -> Void)?
    private var tiles: [(tile: CaptureViewerOptionTile, key: Key?)] = []
    /// The tiles in their groups, for laying out.
    private var tileGroups: [[CaptureViewerOptionTile]] = []
    /// Only the few keys that matter most (and ×), for a small area; it
    /// opens out into the whole bar.
    private(set) var isCompact = false
    private var isExpandable = true
    private var fullBarOnlyTiles: Set<ObjectIdentifier> = []
    private var compactBarOnlyTiles: Set<ObjectIdentifier> = []
    /// The bar itself, drawn as a layer so it can spring wider with a key.
    private let backgroundLayer = CALayer()
    /// The key that records the area, and what it shows (an icon, or the
    /// stop square and how long it's been recording).
    private var recordTile: CaptureViewerOptionTile?
    private weak var closeTile: CaptureViewerOptionTile?
    private let recordLabel = CaptureViewerTileLabelModel(text: "0:00")
    private(set) var isRecording = false
    private var recordingStarted = Date()
    private var recordingTimer: Timer?
    static let recordingKeyWidth: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        let digits = NSAttributedString(string: "00:00", attributes: [.font: font]).size().width
        return ceil(CaptureToolbarRecordLabel.squareSize + CaptureToolbarRecordLabel.spacing + digits + 24)
    }()
    private var settingsTiles: [(tile: CaptureViewerOptionTile, kind: OptionsKind)] = []
    private var separators: [CALayer] = []
    private let outlineLayer = CALayer()
    private let highlightLayer = CALayer()
    private let hint = CaptureViewerOptionHint()
    private var optionsPopover: NSPopover?
    private var optionsController: CaptureViewerOptionsController?
    /// The key the open options came from (shown selected meanwhile).
    private weak var optionsAnchor: CaptureViewerOptionTile?
    private var outsideClickMonitor: Any?

    init(
        groups: [[CaptureToolbarSlot]],
        popoverEdge: NSRectEdge,
        perform: @escaping (CaptureToolbarKey, CaptureOptions?) -> Void,
        onClose: @escaping () -> Void,
        onExpand: (() -> Void)? = nil
    ) {
        self.groups = groups
        self.popoverEdge = popoverEdge
        self.performKey = perform
        self.onClose = onClose
        self.onExpand = onExpand
        super.init(frame: .zero)
        hint.preferredEdge = popoverEdge
        // A bar's popovers draw as active whether or not it has the keys.
        hint.takesKeys = true
        wantsLayer = true
        for edge in [backgroundLayer, highlightLayer, outlineLayer] {
            edge.cornerCurve = .continuous
            layer?.addSublayer(edge)
        }
        build()
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The capture toolbar: everything there is to capture.
    static var captureGroups: [[CaptureToolbarSlot]] {
        [
            [
                .key(Key(title: "Capture Area", symbol: "rectangle.dashed", shortcut: .screenshotSelection, options: .picture) {
                    await SystemScreenshotService.captureSelectionToClipboard()
                }),
                .key(Key(title: "Capture Window", symbol: "macwindow", shortcut: .screenshotWindow, options: .picture) {
                    await SystemScreenshotService.captureActiveWindowToClipboard()
                }),
                .key(Key(title: "Capture Screen", symbol: "menubar.dock.rectangle", shortcut: .screenshotScreen, options: .picture) {
                    await SystemScreenshotService.captureScreenToClipboard()
                }),
                .key(Key(title: "Capture Page", symbol: "globe", shortcut: .screenshotPage, options: .picture) {
                    await SystemScreenshotService.captureBrowserPageToClipboard()
                }),
                .key(Key(title: "Capture Full Page", symbol: "scroll", shortcut: .screenshotFullPage, options: .picture) {
                    await SystemScreenshotService.captureBrowserFullPageToClipboard()
                }),
                .settings(.picture),
            ],
            [
                .key(Key(title: "Record Area", symbol: "rectangle.dashed.badge.record", shortcut: .selectionRecording, options: .recording) {
                    await SelectionRecordingService.selectAndStart()
                }),
                .key(Key(title: "Record Screen", symbol: "menubar.dock.rectangle.badge.record", shortcut: .fullScreenRecording, options: .recording) {
                    await FullScreenRecordingService.shared.start()
                }),
                .settings(.recording),
            ],
            [
                .key(Key(title: "Measure", symbol: "ruler", shortcut: .toggleMeasure, options: nil) {
                    AppState.shared.toggleMeasuring()
                }),
                .key(Key(title: "Copy Text", symbol: "text.viewfinder", shortcut: .recognizeText, options: .text) {
                    await SystemScreenshotService.recognizeSelectionToClipboard()
                }),
                .key(Key(title: "Pick Color", symbol: "eyedropper", shortcut: .pickColor, options: .color) {
                    ColorSamplerService.shared.pickColor()
                }),
            ],
            [.close],
        ]
    }

    /// Under a measure-mode selection: what can be done with that area.
    static var selectionGroups: [[CaptureToolbarSlot]] {
        let session = MeasurementSession.shared
        return [
            [
                .key(Key(
                    title: "Copy Screenshot",
                    symbol: "doc.on.doc",
                    shortcutText: "⌘C",
                    options: .areaPicture,
                    // While the area records, a picture of it now: the
                    // recording, the selection and its bar carry on.
                    endsSelection: { !session.isSelectionRecordingActive },
                    flightPlacement: { AppSettings.shared.picturePreviewPlacement },
                    inCompactBar: true,
                    worksWhileRecording: true
                ) {
                    if session.isSelectionRecordingActive {
                        await session.copySelectionPictureWhileRecording()
                    } else {
                        await session.captureSelectionToClipboard()
                    }
                }),
                .key(Key(
                    title: "Save Screenshot",
                    symbol: "square.and.arrow.down",
                    shortcutText: "⌘S",
                    options: .areaPicture,
                    endsSelection: { true }
                ) {
                    await session.captureCurrent(style: .cleanAsset)
                }),
                .key(Key(title: "Save with Measurements", symbol: "ruler", shortcutText: "⇧⌘S", options: .areaPicture, endsSelection: { true }) {
                    await session.captureCurrent(style: .withMeasurements)
                }),
            ],
            [
                // Records, then (pressed again) stops and delivers it.
                .key(Key(
                    title: "Record",
                    symbol: "record.circle",
                    shortcutText: "⌘R",
                    options: .recording,
                    endsSelection: { session.isSelectionRecordingActive },
                    recordsArea: true,
                    flightPlacement: { session.isSelectionRecordingActive ? AppSettings.shared.recordingPreviewPlacement : nil },
                    inCompactBar: true
                ) {
                    if session.isSelectionRecordingActive {
                        await session.stopSelectionRecording()
                    } else {
                        await session.startSelectionRecording()
                    }
                }),
                .settings(.recording),
            ],
            [
                .key(Key(title: "Copy Text", symbol: "text.viewfinder", options: .text, endsSelection: { true }) {
                    guard let rect = session.committedSelectionRect else { return }
                    if await SystemScreenshotService.recognizeTextToClipboard(in: rect) {
                        AppState.shared.stopMeasuring()
                    } else {
                        // Nothing read: the selection stays, and so does its bar.
                        SelectionActionBarController.shared.reappear()
                    }
                }),
                .key(Key(title: "Copy Size", symbol: "arrow.up.left.and.down.right.and.arrow.up.right.and.down.left", options: nil) {
                    guard let rect = session.committedSelectionRect else { return }
                    let scale = ScreenGeometry.screen(for: rect)?.backingScaleFactor ?? 2
                    let size = MeasurementPillLayout.dimensionLabel(for: rect, scale: scale)
                    guard ClipboardService.copy(size.replacingOccurrences(of: " × ", with: " x ")) else { return }
                    CursorStatusPillPresenter.shared.show(text: "Copied \(size)")
                }),
            ],
            [.expand, .close],
        ]
    }

    private func build() {
        let groups = self.groups
        let slotCount = groups.reduce(0) { $0 + $1.count }
        var index = 0
        for (groupIndex, group) in groups.enumerated() {
            if groupIndex > 0 {
                let line = CALayer()
                layer?.addSublayer(line)
                separators.append(line)
            }
            var groupTiles: [CaptureViewerOptionTile] = []
            for slot in group {
                let leading = index == 0 ? Self.outerKeyRadius : Self.keyRadius
                let trailing = index == slotCount - 1 ? Self.outerKeyRadius : Self.keyRadius
                let tile: CaptureViewerOptionTile
                switch slot {
                case .key(let key):
                    tile = Self.makeTile(key.title, symbol: key.symbol, radii: (leading, trailing))
                    if !key.inCompactBar { fullBarOnlyTiles.insert(ObjectIdentifier(tile)) }
                    tile.onPress = { [weak self] in self?.perform(key, with: nil) }
                    if key.options != nil {
                        tile.onSecondaryPress = { [weak self, weak tile] in
                            guard let self, let tile, !(key.recordsArea && self.isRecording) else { return }
                            self.showOneTimeOptions(for: key, from: tile)
                        }
                    }
                    if key.recordsArea {
                        // Live, so it can turn into the stop key and timer.
                        let model = recordLabel
                        tile.setLabels(model) {
                            Image(systemName: key.symbol)
                                .font(.system(size: 14, weight: .medium))
                        } alternate: {
                            CaptureToolbarRecordLabel(model: model)
                        }
                        recordTile = tile
                    }
                    tiles.append((tile, key))
                case .settings(let kind):
                    let title = kind == .recording ? "Recording Settings" : "Capture Settings"
                    tile = Self.makeTile(title, symbol: "slider.horizontal.3", radii: (leading, trailing))
                    tile.onPress = { [weak self, weak tile] in
                        guard let self, let tile else { return }
                        self.showSettings(kind, from: tile)
                    }
                    // A right-click opens them too, as on the other keys.
                    tile.onSecondaryPress = tile.onPress
                    settingsTiles.append((tile, kind))
                    fullBarOnlyTiles.insert(ObjectIdentifier(tile))
                    tiles.append((tile, nil))
                case .expand:
                    tile = Self.makeTile("Show All", symbol: "ellipsis", radii: (leading, trailing))
                    tile.onPress = { [weak self] in
                        self?.hint.dismiss()
                        self?.onExpand?()
                    }
                    compactBarOnlyTiles.insert(ObjectIdentifier(tile))
                    tiles.append((tile, nil))
                case .close:
                    tile = Self.makeTile("Close", symbol: "xmark", radii: (leading, trailing))
                    tile.onPress = { [weak self] in self?.onClose() }
                    closeTile = tile
                    tiles.append((tile, nil))
                }
                tile.onHoverChange = { [weak self, weak tile] hovered in
                    guard let self, let tile else { return }
                    self.hover(tile, hovered)
                }
                addSubview(tile)
                groupTiles.append(tile)
                index += 1
            }
            tileGroups.append(groupTiles)
        }
        setCompact(false)
    }

    private func keyWidth(_ tile: CaptureViewerOptionTile) -> CGFloat {
        tile === recordTile && isRecording ? Self.recordingKeyWidth : Self.keyWidth
    }

    private func isInBar(_ tile: CaptureViewerOptionTile, compact: Bool) -> Bool {
        if compact, !isExpandable, compactBarOnlyTiles.contains(ObjectIdentifier(tile)) { return false }
        return !(compact ? fullBarOnlyTiles : compactBarOnlyTiles).contains(ObjectIdentifier(tile))
    }

    /// The groups with their keys in the bar as it is (compact or whole);
    /// a group left with none goes, its line with it.
    private func barGroups(compact: Bool) -> [[CaptureViewerOptionTile]] {
        tileGroups.map { $0.filter { isInBar($0, compact: compact) } }.filter { !$0.isEmpty }
    }

    private var visibleGroups: [[CaptureViewerOptionTile]] { barGroups(compact: isCompact) }

    private func contentWidth(compact: Bool) -> CGFloat {
        let groups = barGroups(compact: compact)
        let keys = groups.joined().reduce(0) { $0 + keyWidth($1) }
        let gaps = groups.reduce(0) { $0 + CGFloat(max(0, $1.count - 1)) * Self.keyGap }
        return Self.padding * 2 + keys + gaps + CGFloat(max(0, groups.count - 1)) * Self.groupGap
    }

    /// How wide the bar is drawn, its keys as they are now.
    private var contentWidth: CGFloat { contentWidth(compact: isCompact) }

    /// The whole bar's width: an area narrower than it gets the compact bar.
    var fullBarWidth: CGFloat { contentWidth(compact: false) }

    /// The view's size for the bar, compact or whole, with room for the
    /// record key to grow into, so the window never resizes mid-spring;
    /// the bar is drawn centred within it.
    func size(compact: Bool) -> CGSize {
        let room = recordTile == nil ? 0 : Self.recordingKeyWidth - Self.keyWidth
        return CGSize(width: contentWidth(compact: compact) + room, height: Self.height)
    }

    /// Compact (or whole) at once, sized to match, for a bar coming in.
    /// Not `expandable` (no Show All): an area recording from the start,
    /// whose other keys stay off until it's done.
    func setCompact(_ compact: Bool, expandable: Bool = true) {
        isCompact = compact
        isExpandable = expandable
        for (tile, _) in tiles {
            tile.isHidden = !isInBar(tile, compact: compact)
        }
        frame = CGRect(origin: frame.origin, size: size(compact: compact))
        layoutKeys(springs: false)
    }

    /// Opens a compact bar out into the whole one, the view already widened
    /// to `size(compact: false)` and its window moved, so what's shown is
    /// `shift` away from where it was drawn: the keys there and the bar
    /// spring out to their places, the others springing up among them.
    func expand(shiftingBy shift: CGVector) {
        guard isCompact else { return }
        hint.dismiss()
        closeOptions()
        let shownSeparators = visibleGroups.count - 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (tile, _) in tiles where !tile.isHidden {
            tile.setFrame(tile.frame.offsetBy(dx: shift.dx, dy: shift.dy), springs: false)
        }
        for edge in [backgroundLayer, outlineLayer, highlightLayer] + separators {
            edge.frame = edge.frame.offsetBy(dx: shift.dx, dy: shift.dy)
        }
        CATransaction.commit()
        // The springs start from what's on screen: the shift, committed now
        // (with the window's move, so it shows as no move at all).
        CATransaction.flush()

        isCompact = false
        let layout = barLayout()
        let appearing = layout.tiles.filter { fullBarOnlyTiles.contains(ObjectIdentifier($0.tile)) }
        let leaving = tiles.map(\.tile).filter { compactBarOnlyTiles.contains(ObjectIdentifier($0)) }
        // The new keys and lines start out in their places, to spring up there.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (tile, frame) in appearing {
            tile.isHidden = false
            tile.setFrame(frame, springs: false)
        }
        for (index, frame) in layout.separators.enumerated() where index >= shownSeparators {
            separators[index].frame = frame
        }
        CATransaction.commit()
        layoutKeys(springs: true)

        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            leaving.forEach { $0.isHidden = true }
            return
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            MainActor.assumeIsolated {
                for tile in leaving {
                    tile.isHidden = true
                    tile.layer?.removeAnimation(forKey: "bar-expand-leave-scale")
                    tile.layer?.removeAnimation(forKey: "bar-expand-leave-opacity")
                }
            }
        }
        for tile in leaving {
            guard let layer = tile.layer else { continue }
            let shrink = CABasicAnimation(keyPath: #keyPath(CALayer.transform))
            shrink.toValue = NSValue(caTransform3D: Self.scaleAboutMiddle(0.82, of: layer.bounds))
            let fade = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
            fade.toValue = 0
            for animation in [shrink, fade] {
                animation.duration = 0.14
                animation.timingFunction = CAMediaTimingFunction(name: .easeIn)
                animation.fillMode = .forwards
                animation.isRemovedOnCompletion = false
            }
            layer.add(shrink, forKey: "bar-expand-leave-scale")
            layer.add(fade, forKey: "bar-expand-leave-opacity")
        }
        CATransaction.commit()
        // One after another from the left, as the editor's keys come in.
        let now = CACurrentMediaTime()
        for (index, (tile, _)) in appearing.enumerated() {
            guard let layer = tile.layer else { continue }
            let begin = layer.convertTime(now, from: nil) + 0.06 + Double(index) * 0.022
            let grow = CASpringAnimation(perceptualDuration: 0.32, bounce: 0.32)
            grow.keyPath = #keyPath(CALayer.transform)
            grow.fromValue = NSValue(caTransform3D: Self.scaleAboutMiddle(0.82, of: layer.bounds))
            grow.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            grow.duration = grow.settlingDuration
            grow.beginTime = begin
            grow.fillMode = .backwards
            layer.add(grow, forKey: "bar-expand-grow")
            let fade = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.16
            fade.beginTime = begin
            fade.fillMode = .backwards
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(fade, forKey: "bar-expand-fade")
        }
        for line in separators.dropFirst(shownSeparators) {
            let fade = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.2
            fade.beginTime = line.convertTime(now, from: nil) + 0.06
            fade.fillMode = .backwards
            line.add(fade, forKey: "bar-expand-fade")
        }
    }

    /// Scales by `scale` about the middle of `bounds` (a view's layer turns
    /// about its corner).
    private static func scaleAboutMiddle(_ scale: CGFloat, of bounds: CGRect) -> CATransform3D {
        var transform = CATransform3DMakeTranslation(bounds.midX, bounds.midY, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        return CATransform3DTranslate(transform, -bounds.midX, -bounds.midY, 0)
    }

    /// Where the bar (centred), its keys and the lines between its groups go.
    private func barLayout() -> (bar: CGRect, tiles: [(tile: CaptureViewerOptionTile, frame: CGRect)], separators: [CGRect]) {
        let width = contentWidth
        let barFrame = CGRect(x: ((bounds.width - width) / 2).rounded(), y: 0, width: width, height: Self.height)
        var x = barFrame.minX + Self.padding
        var tileFrames: [(tile: CaptureViewerOptionTile, frame: CGRect)] = []
        var separatorFrames: [CGRect] = []
        for (groupIndex, group) in visibleGroups.enumerated() {
            if groupIndex > 0 {
                separatorFrames.append(CGRect(x: (x - Self.keyGap + Self.groupGap / 2).rounded() - 0.5, y: 16, width: 1, height: Self.height - 32))
                x += Self.groupGap - Self.keyGap
            }
            for tile in group {
                let width = keyWidth(tile)
                tileFrames.append((tile, CGRect(x: x, y: Self.padding, width: width, height: Self.height - Self.padding * 2)))
                x += width + Self.keyGap
            }
        }
        return (barFrame, tileFrames, separatorFrames)
    }

    /// Places the bar (centred) and its keys, springing there as the
    /// editor's tool keys do when `springs`.
    private func layoutKeys(springs: Bool) {
        let layout = barLayout()
        let barFrame = layout.bar
        for (tile, frame) in layout.tiles {
            tile.setFrame(frame, springs: springs)
        }
        for (index, line) in separators.enumerated() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.opacity = index < layout.separators.count ? 1 : 0
            CATransaction.commit()
            if index < layout.separators.count {
                spring(line, to: layout.separators[index], springs: springs)
            }
        }
        let hairline = 1 / max(1, window?.backingScaleFactor ?? 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundLayer.cornerRadius = Self.height / 2
        outlineLayer.cornerRadius = Self.height / 2
        // The bar is a pill too: smoothed corners, as every pill's are.
        backgroundLayer.cornerCurve = .continuous
        outlineLayer.cornerCurve = .continuous
        highlightLayer.cornerCurve = .continuous
        outlineLayer.borderWidth = hairline
        highlightLayer.cornerRadius = Self.height / 2 - hairline
        highlightLayer.borderWidth = hairline
        CATransaction.commit()
        spring(backgroundLayer, to: barFrame, springs: springs)
        spring(outlineLayer, to: barFrame, springs: springs)
        spring(highlightLayer, to: barFrame.insetBy(dx: hairline, dy: hairline), springs: springs)
    }

    private func spring(_ moved: CALayer, to frame: CGRect, springs: Bool) {
        let bounds = moved.presentation()?.bounds ?? moved.bounds
        let position = moved.presentation()?.position ?? moved.position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        moved.frame = frame
        CATransaction.commit()
        guard springs, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        moved.add(captureViewerKeySpring(#keyPath(CALayer.bounds), from: NSValue(rect: bounds), to: NSValue(rect: moved.bounds)), forKey: "bar-spring-bounds")
        moved.add(captureViewerKeySpring(#keyPath(CALayer.position), from: NSValue(point: position), to: NSValue(point: moved.position)), forKey: "bar-spring-position")
    }

    // MARK: Recording

    /// While the area records: the record key springs wider into a stop key
    /// counting up, and the rest step back (bar ×).
    func setRecording(_ recording: Bool, animated: Bool) {
        guard recording != isRecording else { return }
        isRecording = recording
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStarted = Date()
        recordLabel.text = Self.elapsedText(0)
        recordTile?.setAccessibilityLabel(recording ? "Stop Recording" : "Record")
        if recording {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            recordingTimer = timer
        }
        for (tile, key) in tiles where tile !== recordTile && tile !== closeTile && key?.worksWhileRecording != true {
            tile.setEnabled(!recording, animated: animated)
        }
        if recording { closeOptions() }
        layoutKeys(springs: animated)
        // After the key has its new size, so each face swaps about its middle.
        recordTile?.showAlternateLabel(recording, animated: animated)
        // The window's shadow follows the bar once it has settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + (animated ? 0.6 : 0)) { [weak self] in
            self?.window?.invalidateShadow()
        }
    }

    private func tick() {
        let text = Self.elapsedText(Date().timeIntervalSince(recordingStarted))
        if recordLabel.text != text { recordLabel.text = text }
    }

    static func elapsedText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static func makeTile(_ title: String, symbol: String, radii: (CGFloat, CGFloat)) -> CaptureViewerOptionTile {
        CaptureViewerOptionTile(accessibilityLabel: title, cornerRadii: radii) { color, scale in
            CaptureViewerOptionGlyphs.symbol(symbol, pointSize: 14, color: color, scale: scale)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutKeys(springs: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let appearance = effectiveAppearance
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundLayer.backgroundColor = CaptureViewerStyle.windowBackgroundColor(for: appearance)
        outlineLayer.borderColor = CaptureViewerStyle.windowOuterOutlineColor(for: appearance)
        highlightLayer.borderColor = CaptureViewerStyle.windowInnerHighlightColor(for: appearance)
        var separator = NSColor.separatorColor.cgColor
        appearance.performAsCurrentDrawingAppearance { separator = NSColor.separatorColor.cgColor }
        separators.forEach { $0.backgroundColor = separator }
        CATransaction.commit()
    }

    /// Comes in from `start` (moved and shrunk) to where it belongs.
    func travel(from start: CATransform3D, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        guard let layer else { return }
        let grow = CABasicAnimation(keyPath: #keyPath(CALayer.transform))
        grow.fromValue = NSValue(caTransform3D: start)
        grow.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        grow.duration = duration
        grow.timingFunction = timing
        layer.add(grow, forKey: "capture-toolbar-entrance")
    }

    /// Before showing: recording keys (and their settings) only when
    /// nothing is recording.
    func refresh() {
        let recording = Self.isRecording
        for (tile, key) in tiles where key?.options == .recording {
            tile.setEnabled(!recording, animated: false)
        }
        optionsController?.refresh()
    }

    private static var isRecording: Bool {
        FullScreenRecordingService.shared.isActive
            || MeasurementSession.shared.isSelectionRecordingActive
            || RegionRecorder.shared.isActive
    }

    // MARK: Keys

    private func hover(_ tile: CaptureViewerOptionTile, _ hovered: Bool) {
        guard hovered, tile !== optionsAnchor else {
            hint.hover(nil)
            return
        }
        let key = tiles.first { $0.tile === tile }?.key
        // The record key says what it does now.
        if tile === recordTile, isRecording {
            hint.hover(("Stop Recording", nil, tile))
            return
        }
        let title = key?.title ?? tile.accessibilityLabel() ?? ""
        // While recording, the key's shortcut (⌘C) stops it instead.
        let shortcut = isRecording && key?.worksWhileRecording == true ? nil : key?.shortcut()
        hint.hover((title, shortcut, tile))
    }

    /// `options` are for this capture only.
    private func perform(_ key: Key, with options: CaptureOptions?) {
        hint.dismiss()
        performKey(key, options)
    }

    // MARK: Options

    /// A group's settings key: the saved settings, changed as they're picked.
    private func showSettings(_ kind: OptionsKind, from tile: CaptureViewerOptionTile) {
        let settings = AppSettings.shared
        let rows = Self.optionRows(
            kind,
            get: { settings.savedCaptureOptions },
            set: { settings.save($0) },
            refresh: { [weak self] in self?.optionsController?.refresh() }
        )
        showPopover(rows, from: tile)
    }

    /// A right-click: the same options, starting from the saved ones, for
    /// this capture only, and the key itself at the bottom to start it.
    private func showOneTimeOptions(for key: Key, from tile: CaptureViewerOptionTile) {
        guard let kind = key.options else { return }
        final class Choice { var options = AppSettings.shared.savedCaptureOptions }
        let choice = Choice()
        var rows = Self.optionRows(
            kind,
            get: { choice.options },
            set: { choice.options = $0 },
            refresh: { [weak self] in self?.optionsController?.refresh() }
        )
        rows.append(.tiles([
            CaptureViewerOptionItem(
                label: key.title,
                glyph: { CaptureViewerOptionGlyphs.label(key.title, symbol: key.symbol, color: $0, scale: $1) },
                isSelected: { false },
                select: { [weak self] in
                    guard let self else { return }
                    self.closeOptions()
                    self.perform(key, with: choice.options)
                },
                highlightsOnHover: true
            ),
        ]))
        showPopover(rows, from: tile)
    }

    /// Options in a native popover above `tile`; the same key again (or
    /// a click elsewhere) closes it.
    private func showPopover(_ rows: [CaptureViewerOptionRow], from tile: CaptureViewerOptionTile) {
        let sameKey = tile === optionsAnchor
        closeOptions()
        guard !sameKey else { return }
        hint.dismiss()
        let controller = CaptureViewerOptionsController(rows: rows)
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.show(relativeTo: tile.bounds, of: tile, preferredEdge: popoverEdge)
        popover.takeKeys()
        if let popoverWindow = controller.view.window {
            // Above the bar, and left out of captures as it is.
            popoverWindow.level = window?.level ?? .screenSaver
            CaptureExclusionRegistry.shared.register(popoverWindow)
        }
        optionsPopover = popover
        optionsController = controller
        optionsAnchor = tile
        tile.setSelected(true, animated: true)
        // A click anywhere else (in another app) closes them.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.closeOptions() }
        }
    }

    @discardableResult
    func closeOptions() -> Bool {
        guard let optionsPopover else { return false }
        optionsPopover.close()
        self.optionsPopover = nil
        optionsController = nil
        optionsAnchor?.setSelected(false, animated: true)
        optionsAnchor = nil
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        outsideClickMonitor = nil
        return true
    }

    func dismissPopovers() {
        hint.dismiss()
        optionsPopover?.animates = false
        closeOptions()
    }

    /// The options for one kind of capture, read with `get` and changed
    /// with `set` (the saved settings, or one capture's own).
    private static func optionRows(
        _ kind: OptionsKind,
        get: @escaping () -> CaptureOptions,
        set: @escaping (CaptureOptions) -> Void,
        refresh: @escaping () -> Void
    ) -> [CaptureViewerOptionRow] {
        func text(_ title: String) -> (NSColor, CGFloat) -> CGImage? {
            { CaptureViewerOptionGlyphs.text(title, pointSize: NSFont.systemFontSize, bold: false, color: $0, scale: $1) }
        }
        func label(_ title: String, _ symbol: String) -> (NSColor, CGFloat) -> CGImage? {
            { CaptureViewerOptionGlyphs.label(title, symbol: symbol, color: $0, scale: $1) }
        }
        func item(
            _ title: String,
            glyph: @escaping (NSColor, CGFloat) -> CGImage?,
            isSelected: @escaping (CaptureOptions) -> Bool,
            change: @escaping (inout CaptureOptions) -> Void
        ) -> CaptureViewerOptionItem {
            CaptureViewerOptionItem(label: title, glyph: glyph, isSelected: { isSelected(get()) }, select: {
                var options = get()
                change(&options)
                set(options)
                refresh()
            })
        }
        let notRecording: () -> Bool = { !isRecording }
        switch kind {
        case .areaPicture:
            return [
                .label { "Cursor" },
                .tiles([
                    item("Hide Cursor", glyph: label("Hidden", "cursorarrow.slash"),
                         isSelected: { !$0.pictureIncludesCursor }, change: { $0.pictureIncludesCursor = false }),
                    item("Show Cursor", glyph: label("Shown", "cursorarrow"),
                         isSelected: { $0.pictureIncludesCursor }, change: { $0.pictureIncludesCursor = true }),
                ]),
            ]
        case .picture:
            return [
                .label { "Cursor" },
                .tiles([
                    item("Hide Cursor", glyph: label("Hidden", "cursorarrow.slash"),
                         isSelected: { !$0.pictureIncludesCursor }, change: { $0.pictureIncludesCursor = false }),
                    item("Show Cursor", glyph: label("Shown", "cursorarrow"),
                         isSelected: { $0.pictureIncludesCursor }, change: { $0.pictureIncludesCursor = true }),
                ]),
                .label { "After capturing" },
                .tiles([
                    item("Copy Automatically", glyph: label("Copy", "doc.on.doc"),
                         isSelected: { $0.pictureAutomaticallyCopies }, change: { $0.pictureAutomaticallyCopies.toggle() }),
                    item("Save Automatically", glyph: label("Save", "square.and.arrow.down"),
                         isSelected: { $0.pictureAutomaticallySaves }, change: { $0.pictureAutomaticallySaves.toggle() }),
                ]),
            ]
        case .recording:
            let frameRates: [RecordingFrameRate] = [.fps24, .fps30, .fps60, .fps120]
            return [
                .label { "Recording format" },
                .tiles(RecordingFormat.allCases.map { format in
                    item(format.rawValue.uppercased(), glyph: text(format.rawValue.uppercased()),
                         isSelected: { $0.recordingFormat == format }, change: { $0.recordingFormat = format })
                }, isEnabled: notRecording),
                .label { "Frame rate" },
                .tiles(frameRates.map { rate in
                    item(rate.displayName, glyph: text("\(rate.rawValue)"),
                         isSelected: { $0.recordingFrameRate == rate }, change: { $0.recordingFrameRate = rate })
                }, isEnabled: notRecording),
                .label { "Sound" },
                .tiles([
                    item("No Sound", glyph: label("Off", "speaker.slash"),
                         isSelected: { !$0.recordingAudioEnabled }, change: { $0.recordingAudioEnabled = false }),
                    item("Internal Sound", glyph: label("Mac", "speaker.wave.2"),
                         isSelected: { $0.recordingAudioEnabled && $0.recordingAudioSource == .internalAudio },
                         change: {
                             $0.recordingAudioSource = .internalAudio
                             $0.recordingAudioEnabled = true
                         }),
                    item("Microphone", glyph: label("Mic", "mic"),
                         isSelected: { $0.recordingAudioEnabled && $0.recordingAudioSource == .microphone },
                         change: {
                             $0.recordingAudioSource = .microphone
                             $0.recordingAudioEnabled = true
                         }),
                    item("Internal Sound and Microphone", glyph: label("Both", "waveform.and.mic"),
                         isSelected: { $0.recordingAudioEnabled && $0.recordingAudioSource == .both },
                         change: {
                             $0.recordingAudioSource = .both
                             $0.recordingAudioEnabled = true
                         }),
                ], isEnabled: notRecording),
                .label { "Size" },
                .tiles(RecordingScale.allCases.map { scale in
                    item(scale.displayName, glyph: text(scale.displayName),
                         isSelected: { $0.recordingScale == scale }, change: { $0.recordingScale = scale })
                }, isEnabled: notRecording),
            ]
        case .text:
            return [
                .label { "Recognition" },
                .tiles(OCRRecognitionMode.allCases.map { mode in
                    item(mode.displayName, glyph: text(mode.displayName),
                         isSelected: { $0.ocrRecognitionMode == mode }, change: { $0.ocrRecognitionMode = mode })
                }),
                .label { "Line breaks" },
                .tiles([
                    item("Keep Line Breaks", glyph: label("Keep", "text.alignleft"),
                         isSelected: { !$0.automaticallyStripOCRLineBreaks }, change: { $0.automaticallyStripOCRLineBreaks = false }),
                    item("Join Lines", glyph: label("Join", "text.justify.leading"),
                         isSelected: { $0.automaticallyStripOCRLineBreaks }, change: { $0.automaticallyStripOCRLineBreaks = true }),
                ], isEnabled: { get().ocrRecognitionMode != .llm }),
            ]
        case .color:
            return [
                .label { "Copy as" },
                .tiles(ColorCopyFormat.allCases.map { format in
                    item(format.displayName, glyph: text(format.displayName),
                         isSelected: { $0.colorCopyFormat == format }, change: { $0.colorCopyFormat = format })
                }),
            ]
        }
    }
}

/// The record key's face: its icon, or (recording) a red stop square and
/// how long it's been going, the digits rolling as they change.
/// The record key's face while recording: the stop square and how long
/// it's been going. (The tile swaps it in for the record icon.)
struct CaptureToolbarRecordLabel: View {
    static let squareSize: CGFloat = 9
    static let spacing: CGFloat = 6

    @ObservedObject var model: CaptureViewerTileLabelModel

    var body: some View {
        HStack(spacing: Self.spacing) {
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .fill(Color(nsColor: .systemRed))
                .frame(width: Self.squareSize, height: Self.squareSize)
            Text(model.text)
                .font(.system(size: NSFont.systemFontSize, weight: .medium).monospacedDigit())
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.3), value: model.text)
        }
    }
}
