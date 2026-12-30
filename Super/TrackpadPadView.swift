import AppKit
import os
import simd
import SwiftUI

/// A live picture of the built-in trackpad: fingers, taps, clicks, and the
/// corners that respond to a double-tap. It only watches; the trackpad works
/// as usual. Look inspired by Receptor (github.com/flewgg/Receptor).
struct TrackpadPadView: NSViewRepresentable {
    let layout: TrackpadCornerLayout
    let actions: [TrackpadCorner: TrackpadCornerAction]

    static var aspectRatio: CGFloat {
        let surface = MultitouchDeviceListener.shared.surfaceSize
        return surface.width / surface.height
    }

    func makeNSView(context: Context) -> TrackpadPadNSView {
        TrackpadPadNSView(surface: MultitouchDeviceListener.shared.surfaceSize, layout: layout, actions: actions)
    }

    func updateNSView(_ view: TrackpadPadNSView, context: Context) {
        view.cornerLayout = layout
        view.actions = actions
    }

    static func dismantleNSView(_ view: TrackpadPadNSView, coordinator: ()) {
        view.stop()
    }
}

/// What is happening on the trackpad, collected on the trackpad's own thread.
/// Positions are in millimetres from the bottom left.
nonisolated final class TrackpadActivity: TrackpadFrameReceiver, @unchecked Sendable {
    struct Finger {
        let id: Int32
        /// Keeps a finger's color while it is down, and differs between fingers.
        let slot: Int
        var position: SIMD2<Float>
        var velocity = SIMD2<Float>.zero
        var isPressing = false

        fileprivate var start: SIMD2<Float>
        fileprivate var startTime: TimeInterval
        fileprivate var lastTime: TimeInterval
        fileprivate var pressure: Float
        fileprivate var travel: Float = 0
    }

    /// A wave through the dots from a tap or a click.
    struct Ripple {
        let center: SIMD2<Float>
        let slot: Int
        let startTime: TimeInterval
        let isClick: Bool
    }

    struct CornerFlash {
        let corner: TrackpadCorner
        let startTime: TimeInterval
        let isDoubleTap: Bool
    }

    struct Snapshot {
        var fingers: [Finger] = []
        var ripples: [Ripple] = []
        var flashes: [CornerFlash] = []
    }

    static let rippleDuration: TimeInterval = 0.6
    static let flashDuration: TimeInterval = 0.9

    private struct State {
        var snapshot = Snapshot()
        var recognizer: TrackpadCornerDoubleTap
        var isButtonDown = false
    }

    private let surface: CGSize
    private let state: OSAllocatedUnfairLock<State>
    private let onActivity: @Sendable () -> Void
    private let surroundings = TrackpadCornerDoubleTap.Surroundings(
        secondsSinceKeyPress: {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        },
        isButtonDown: { TrackpadActivity.isButtonDown }
    )

    init(surface: CGSize, layout: TrackpadCornerLayout, onActivity: @escaping @Sendable () -> Void) {
        self.surface = surface
        self.onActivity = onActivity
        let recognizer = TrackpadCornerDoubleTap(surface: surface, layout: layout)
        state = OSAllocatedUnfairLock(uncheckedState: State(recognizer: recognizer))
    }

    var snapshot: Snapshot {
        let now = ProcessInfo.processInfo.systemUptime
        return state.withLockUnchecked { state in
            state.snapshot.ripples.removeAll { now - $0.startTime > Self.rippleDuration }
            state.snapshot.flashes.removeAll { now - $0.startTime > Self.flashDuration }
            return state.snapshot
        }
    }

    func setLayout(_ layout: TrackpadCornerLayout) {
        state.withLock { $0.recognizer.layout = layout }
    }

    func trackpadDidRestart() {
        state.withLockUnchecked { state in
            state.recognizer.reset()
            state.snapshot.fingers = []
        }
        onActivity()
    }

    func receive(_ frame: TrackpadTouchFrame) {
        let now = ProcessInfo.processInfo.systemUptime
        let isButtonDown = Self.isButtonDown
        state.withLockUnchecked { state in
            update(&state, with: frame.touches.filter(\.isContact), at: now, isButtonDown: isButtonDown)
            for event in state.recognizer.process(frame.touches, at: frame.timestamp, surroundings: surroundings) {
                switch event {
                case .tapped(let corner):
                    state.snapshot.flashes.append(CornerFlash(corner: corner, startTime: now, isDoubleTap: false))
                case .doubleTapped(let corner):
                    state.snapshot.flashes.append(CornerFlash(corner: corner, startTime: now, isDoubleTap: true))
                case .landed, .otherTouchLanded:
                    break
                }
            }
        }
        onActivity()
    }

    private func update(_ state: inout State, with touches: [TrackpadTouch], at now: TimeInterval, isButtonDown: Bool) {
        let current = Set(touches.map(\.id))
        for finger in state.snapshot.fingers where !current.contains(finger.id) {
            let isTap = now - finger.startTime <= TrackpadCornerDoubleTap.maxTapDuration
                && finger.travel <= Float(TrackpadCornerDoubleTap.maxTapTravel)
                && !finger.isPressing
            if isTap {
                state.snapshot.ripples.append(
                    Ripple(center: finger.start, slot: finger.slot, startTime: now, isClick: false)
                )
            }
        }
        state.snapshot.fingers.removeAll { !current.contains($0.id) }

        for touch in touches {
            let position = SIMD2(touch.x * Float(surface.width), touch.y * Float(surface.height))
            if let index = state.snapshot.fingers.firstIndex(where: { $0.id == touch.id }) {
                var finger = state.snapshot.fingers[index]
                let elapsed = Float(now - finger.lastTime)
                if elapsed > 0.001 {
                    let measured = (position - finger.position) / elapsed
                    finger.velocity += (measured - finger.velocity) * min(1, elapsed * 40)
                }
                finger.position = position
                finger.travel = max(finger.travel, simd_distance(position, finger.start))
                finger.pressure = touch.pressure
                finger.lastTime = now
                state.snapshot.fingers[index] = finger
            } else {
                let used = Set(state.snapshot.fingers.map(\.slot))
                state.snapshot.fingers.append(Finger(
                    id: touch.id,
                    slot: (0...used.count).first { !used.contains($0) } ?? 0,
                    position: position,
                    start: position,
                    startTime: now,
                    lastTime: now,
                    pressure: touch.pressure
                ))
            }
        }

        // The whole surface clicks as one; the finger pushing hardest did it.
        if isButtonDown, !state.isButtonDown,
           let index = state.snapshot.fingers.indices.max(by: {
               state.snapshot.fingers[$0].pressure < state.snapshot.fingers[$1].pressure
           }) {
            state.snapshot.fingers[index].isPressing = true
            let finger = state.snapshot.fingers[index]
            state.snapshot.ripples.append(
                Ripple(center: finger.position, slot: finger.slot, startTime: now, isClick: true)
            )
        } else if !isButtonDown, state.isButtonDown {
            for index in state.snapshot.fingers.indices {
                state.snapshot.fingers[index].isPressing = false
                // A click is not also a tap.
                state.snapshot.fingers[index].travel = .infinity
            }
        }
        state.isButtonDown = isButtonDown
    }

    private static var isButtonDown: Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
    }
}

final class TrackpadPadNSView: NSView {
    var cornerLayout: TrackpadCornerLayout {
        didSet {
            guard cornerLayout != oldValue else { return }
            activity?.setLayout(cornerLayout)
            wake()
        }
    }

    var actions: [TrackpadCorner: TrackpadCornerAction] {
        didSet {
            if actions != oldValue {
                needsDisplay = true
            }
        }
    }

    private let surface: SIMD2<Float>
    private var activity: TrackpadActivity?
    private var occlusionObserver: NSObjectProtocol?
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval?
    private var dots: TrackpadDots
    private var snapshot = TrackpadActivity.Snapshot()
    /// Follows the entered size, so a change grows or shrinks the corners smoothly.
    private var shownCornerSize: CGFloat

    init(surface: CGSize, layout: TrackpadCornerLayout, actions: [TrackpadCorner: TrackpadCornerAction]) {
        self.surface = SIMD2(Float(surface.width), Float(surface.height))
        cornerLayout = layout
        self.actions = actions
        shownCornerSize = layout.size
        dots = TrackpadDots(surface: self.surface)
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        updateBorderColor()
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Live view of the trackpad and its corner areas")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Watching

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        link?.invalidate()
        link = nil
        if let window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateWatching() }
            }
            let link = displayLink(target: self, selector: #selector(step(_:)))
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        updateWatching()
    }

    func stop() {
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        link?.invalidate()
        link = nil
        setWatching(false)
    }

    /// The Settings window lives on after it is closed, so its visibility decides.
    private func updateWatching() {
        setWatching(window?.occlusionState.contains(.visible) == true)
    }

    private func setWatching(_ isWatching: Bool) {
        if isWatching, activity == nil {
            let activity = TrackpadActivity(
                surface: CGSize(width: CGFloat(surface.x), height: CGFloat(surface.y)),
                layout: cornerLayout
            ) { [weak self] in
                DispatchQueue.main.async { self?.wake() }
            }
            if MultitouchDeviceListener.shared.addFrameReceiver(activity) {
                self.activity = activity
            }
        } else if !isWatching, let activity {
            MultitouchDeviceListener.shared.removeFrameReceiver(activity)
            self.activity = nil
            snapshot = TrackpadActivity.Snapshot()
        }
    }

    private func wake() {
        guard let link, link.isPaused else { return }
        lastFrame = nil
        link.isPaused = false
    }

    @objc private func step(_ link: CADisplayLink) {
        let elapsed = min(max(link.timestamp - (lastFrame ?? link.timestamp), 1.0 / 240), 1.0 / 30)
        lastFrame = link.timestamp
        snapshot = activity?.snapshot ?? TrackpadActivity.Snapshot()

        let now = ProcessInfo.processInfo.systemUptime
        let isMoving = dots.advance(by: Float(elapsed), fingers: snapshot.fingers, ripples: snapshot.ripples, at: now)
        let sizeChange = cornerLayout.size - shownCornerSize
        shownCornerSize = abs(sizeChange) < 0.02
            ? cornerLayout.size
            : shownCornerSize + sizeChange * (1 - exp(-CGFloat(elapsed) * 18))
        needsDisplay = true

        if !isMoving, snapshot.fingers.isEmpty, snapshot.ripples.isEmpty, snapshot.flashes.isEmpty,
           shownCornerSize == cornerLayout.size {
            link.isPaused = true
        }
    }

    // MARK: Drawing

    private static let palette: [NSColor] = [.systemBlue, .systemPink, .systemOrange, .systemPurple, .systemTeal]
    /// In millimetres.
    static let cornerRadius: CGFloat = 3.2

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderColor()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = Self.cornerRadius * bounds.width / CGFloat(surface.x)
    }

    private func updateBorderColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, bounds.width > 0 else { return }
        let scale = bounds.width / CGFloat(surface.x)
        let now = ProcessInfo.processInfo.systemUptime
        context.setFillColor(NSColor.quaternarySystemFill.cgColor)
        context.fill(bounds)
        let keys = cornerKeys(at: now)
        dots.drawResting(in: context, scale: scale, keys: keys)
        for key in keys {
            key.drawFace(in: context, scale: scale)
        }
        dots.drawLit(in: context, scale: scale, palette: Self.palette)
        for key in keys {
            key.drawIcon(scale: scale)
        }
    }

    private func cornerKeys(at now: TimeInterval) -> [TrackpadCornerKey] {
        var layout = cornerLayout
        layout.size = shownCornerSize
        return TrackpadCorner.allCases.map { corner in
            func secondsSinceFlash(isDoubleTap: Bool) -> TimeInterval {
                snapshot.flashes.last { $0.corner == corner && $0.isDoubleTap == isDoubleTap }
                    .map { now - $0.startTime } ?? .infinity
            }
            return TrackpadCornerKey(
                corner: corner,
                action: actions[corner] ?? .disabled,
                area: layout.area(of: corner, on: CGSize(width: CGFloat(surface.x), height: CGFloat(surface.y))),
                sinceTap: secondsSinceFlash(isDoubleTap: false),
                sinceDoubleTap: secondsSinceFlash(isDoubleTap: true)
            )
        }
    }
}

/// The grid of dots. Fingers push them aside and light them up, taps send waves through them, and
/// springs pull them back.
struct TrackpadDots {
    private struct Dot {
        let rest: SIMD2<Float>
        var offset = SIMD2<Float>.zero
        var velocity = SIMD2<Float>.zero
        var light: Float = 0
        var slot = 0
    }

    private static let spacing: Float = 3.2
    private static let edgeInset: Float = 2.4
    private static let radius: CGFloat = 0.27
    /// Below this a dot counts as resting.
    private static let leastLight: Float = 0.02
    private static let fingerReach: Float = 17
    private static let maxOffset: Float = 3
    private static let stiffness: Float = 180
    private static let damping: Float = 13

    private var dots: [Dot]

    init(surface: SIMD2<Float>) {
        let room = surface - Self.edgeInset * 2
        let columns = Int(room.x / Self.spacing) + 1
        let rows = Int(room.y / Self.spacing) + 1
        let gap = SIMD2(room.x / Float(columns - 1), room.y / Float(rows - 1))
        dots = (0..<rows).flatMap { row in
            (0..<columns).map { column in
                Dot(rest: SIMD2(Float(column), Float(row)) * gap + Self.edgeInset)
            }
        }
    }

    /// Returns whether anything is still moving or lit.
    mutating func advance(
        by elapsed: Float,
        fingers: [TrackpadActivity.Finger],
        ripples: [TrackpadActivity.Ripple],
        at now: TimeInterval
    ) -> Bool {
        let rise = 1 - exp(-elapsed / 0.035)
        let fall = 1 - exp(-elapsed / 0.28)
        let waves = ripples.map { ripple in
            let progress = Float(min(max((now - ripple.startTime) / TrackpadActivity.rippleDuration, 0), 1))
            let remaining = 1 - progress
            return (
                ripple: ripple,
                radius: 4 + (1 - remaining * remaining) * (ripple.isClick ? 34 : 18),
                strength: remaining * remaining * (ripple.isClick ? 1 : 0.6)
            )
        }
        var isMoving = false

        for index in dots.indices {
            var dot = dots[index]
            let position = dot.rest + dot.offset
            var push = SIMD2<Float>.zero
            var light: Float = 0

            for finger in fingers {
                let away = position - finger.position
                let squared = simd_length_squared(away)
                guard squared < Self.fingerReach * Self.fingerReach else { continue }
                let distance = squared.squareRoot()
                if distance > 0.01 {
                    push += away / distance * (finger.isPressing ? 260 : 170) * exp(-squared / 40)
                }
                let speed = simd_length(finger.velocity)
                let drag = speed > 350 ? finger.velocity * (350 / speed) : finger.velocity
                push += drag * 0.8 * exp(-squared / 80)
                let glow = exp(-squared / (finger.isPressing ? 90 : 55))
                if glow > light {
                    light = glow
                    dot.slot = finger.slot
                }
            }
            for wave in waves {
                let away = position - wave.ripple.center
                let distance = simd_length(away)
                let band = (distance - wave.radius) / 2.6
                guard abs(band) < 3 else { continue }
                let strength = exp(-band * band) * wave.strength
                if distance > 0.01 {
                    push += away / distance * 230 * strength
                }
                if strength * 0.8 > light {
                    light = strength * 0.8
                    dot.slot = wave.ripple.slot
                }
            }

            dot.light += (light - dot.light) * (light > dot.light ? rise : fall)
            // Two short steps keep the springs stable at 60 Hz.
            for _ in 0..<2 {
                dot.velocity += (push - dot.offset * Self.stiffness - dot.velocity * Self.damping) * (elapsed / 2)
                dot.offset += dot.velocity * (elapsed / 2)
            }
            let reach = simd_length(dot.offset)
            if reach > Self.maxOffset {
                dot.offset *= Self.maxOffset / reach
            }
            if dot.light > 0.004 || reach > 0.01 || simd_length_squared(dot.velocity) > 0.05 {
                isMoving = true
            } else {
                dot.light = 0
                dot.offset = .zero
                dot.velocity = .zero
            }
            dots[index] = dot
        }
        return isMoving
    }

    private func fill(_ dot: Dot, growth: CGFloat, in context: CGContext, scale: CGFloat) {
        let center = dot.rest + dot.offset
        let radius = Self.radius * (1 + growth) * scale
        context.fillEllipse(in: CGRect(
            x: CGFloat(center.x) * scale - radius,
            y: CGFloat(center.y) * scale - radius,
            width: radius * 2,
            height: radius * 2
        ))
    }

    func drawResting(in context: CGContext, scale: CGFloat, keys: [TrackpadCornerKey]) {
        context.setFillColor(NSColor.labelColor.withAlphaComponent(0.22).cgColor)
        for dot in dots where dot.light <= Self.leastLight {
            let point = CGPoint(x: CGFloat(dot.rest.x), y: CGFloat(dot.rest.y))
            if !keys.contains(where: { $0.covers(point, radius: Self.radius) }) {
                fill(dot, growth: 0, in: context, scale: scale)
            }
        }
    }

    func drawLit(in context: CGContext, scale: CGFloat, palette: [NSColor]) {
        let colors = palette.map(\.cgColor)
        for dot in dots where dot.light > Self.leastLight {
            let light = CGFloat(min(dot.light, 1))
            context.setFillColor(colors[dot.slot % colors.count].copy(alpha: 0.25 + 0.75 * light) ?? colors[0])
            fill(dot, growth: 1.1 * light, in: context, scale: scale)
        }
    }
}
