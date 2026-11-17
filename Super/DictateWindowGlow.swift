import AppKit
import ApplicationServices
import QuartzCore

/// A click-through voice visualization, confined to the focused window's foot.
@MainActor
final class DictateWindowGlow {
    private var panel: DictateWindowGlowPanel?
    private var view: DictateWindowGlowView?
    private var trackingTask: Task<Void, Never>?

    func connect(audioLevel: @escaping () -> Float) {
        view?.audioLevel = audioLevel
    }

    func beginProcessing() {
        // Settle back to the gentle resting flow until transcription finishes.
        view?.audioLevel = { 0 }
    }

    func start(audioLevel: @escaping () -> Float) {
        stop(immediately: true)
        let view = DictateWindowGlowView(audioLevel: audioLevel)
        let panel = DictateWindowGlowPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = view
        self.panel = panel
        self.view = view

        // AX reads stay off the audio and main threads, have bounded timeouts,
        // and never ask for permission. Only geometry is read, never field text.
        trackingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let frame = await Task.detached(priority: .utility) {
                    DictateGlowWindowGeometry.focusedFrame(fallbackPID: pid)
                }.value
                guard !Task.isCancelled, let self else { return }
                self.update(frame: frame)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func stop(immediately: Bool = false) {
        trackingTask?.cancel()
        trackingTask = nil
        view?.stop()
        view = nil
        guard let panel else { return }
        self.panel = nil
        if immediately {
            panel.close()
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().alphaValue = 0
            } completionHandler: {
                panel.close()
            }
        }
    }

    private func update(frame axFrame: CGRect?) {
        guard let panel, let view else { return }
        guard let axFrame, let primaryScreen = NSScreen.screens.first else {
            panel.orderOut(nil)
            view.pause()
            return
        }
        let frame = DictateWindowGlowRenderer.appKitFrame(
            axFrame: axFrame,
            primaryScreenHeight: primaryScreen.frame.maxY
        )
        let strip = CGRect(
            x: frame.minX, y: frame.minY, width: frame.width,
            height: DictateWindowGlowRenderer.stripHeight(windowHeight: frame.height)
        )
        guard NSScreen.screens.contains(where: { $0.frame.intersects(strip) }) else {
            panel.orderOut(nil)
            view.pause()
            return
        }
        if panel.frame != strip { panel.setFrame(strip, display: true) }
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                panel.animator().alphaValue = 1
            }
        }
        view.start()
    }
}

private final class DictateWindowGlowPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class DictateWindowGlowView: NSView {
    var audioLevel: () -> Float
    private var displayLink: CADisplayLink?
    private var energy: CGFloat = 0
    private var lastTimestamp: CFTimeInterval = 0
    private var phase: CFTimeInterval = 0

    init(audioLevel: @escaping () -> Float) {
        self.audioLevel = audioLevel
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func start() {
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func pause() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = 0
    }

    func stop() { pause() }

    @objc private func tick(_ link: CADisplayLink) {
        let delta = lastTimestamp == 0 ? 1.0 / 60 : min(0.1, max(0, link.timestamp - lastTimestamp))
        lastTimestamp = link.timestamp
        let raw = CGFloat(audioLevel())
        let target = raw.isFinite ? min(1, max(0, (raw - 0.18) / 0.82)) : 0
        // Fast attack follows syllables, slower release keeps pauses fluid.
        let response = target > energy ? 0.055 : 0.24
        energy += (target - energy) * (1 - exp(-delta / response))
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Keep an easy flow in silence, accelerating continuously as the
            // voice comes in. Integrated phase avoids jumps between speeds.
            phase += delta * (0.9 + energy * 2.2)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(bounds)
        DictateWindowGlowRenderer.draw(in: context, size: bounds.size, level: energy, time: phase)
    }
}

private nonisolated enum DictateGlowWindowGeometry {
    static func focusedFrame(fallbackPID: pid_t?) -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.08)
        var window: AXUIElement?
        // A nonactivating Quick Chat panel can hold focus while another app
        // remains frontmost. Follow the actual text target in that case too.
        if let focused = element(kAXFocusedUIElementAttribute, on: system) {
            window = element(kAXWindowAttribute, on: focused)
        }
        if window == nil, let fallbackPID {
            let app = AXUIElementCreateApplication(fallbackPID)
            AXUIElementSetMessagingTimeout(app, 0.08)
            window = element(kAXFocusedWindowAttribute, on: app)
        }
        guard let window else { return nil }
        var minimized: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success,
           (minimized as? Bool) == true { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard let point = value(kAXPositionAttribute, on: window, type: .cgPoint),
              let dimensions = value(kAXSizeAttribute, on: window, type: .cgSize),
              AXValueGetValue(point, .cgPoint, &position),
              AXValueGetValue(dimensions, .cgSize, &size),
              position.x.isFinite, position.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              size.width >= 100, size.height >= 80 else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func element(_ attribute: String, on root: AXUIElement) -> AXUIElement? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, attribute as CFString, &result) == .success,
              let result, CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeBitCast(result, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.08)
        return element
    }

    private static func value(_ attribute: String, on window: AXUIElement, type: AXValueType) -> AXValue? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, attribute as CFString, &result) == .success,
              let result, CFGetTypeID(result) == AXValueGetTypeID() else { return nil }
        let value = unsafeBitCast(result, to: AXValue.self)
        return AXValueGetType(value) == type ? value : nil
    }
}
