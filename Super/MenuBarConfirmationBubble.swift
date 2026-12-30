import AppKit
import SwiftUI

struct MenuBarConfirmationText: Equatable {
    enum Status: Equatable {
        /// Green when turning on, red when turning off.
        case colored(String)
        case plain(String)
    }

    var feature: String
    var isEnabled: Bool
    var detail: String?
    var status: Status?

    /// The line's parts in reading order; each can change on its own.
    fileprivate var words: [(string: String, color: NSColor)] {
        let color: NSColor = isEnabled ? .systemGreen : .systemRed
        let state: (String, NSColor) = switch status {
        case .colored(let word): (word, color)
        case .plain(let word): (word, .labelColor)
        case nil: (isEnabled ? "enabled" : "disabled", color)
        }
        return [
            ("\(feature) ", .labelColor),
            state,
            (detail.map { " \($0)" } ?? "", .labelColor),
        ]
    }
}

/// Fixed-size transparent window the confirmation bubble is drawn in.
@MainActor
final class MenuBarConfirmationPanel: NSPanel {
    var onCancel: (() -> Void)?

    init(bubble: MenuBarConfirmationBubble) {
        super.init(
            contentRect: NSRect(origin: .zero, size: MenuBarConfirmationBubble.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MenuBarConfirmationBubbleView(bubble: bubble))
        host.sizingOptions = []
        contentView = host
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    /// The panel is wider than the bubble and may reach past a screen edge.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// What the bubble shows right now. When a feature changes state, its name
/// stays put and only the words after it slide, up for on and down for off.
/// Another feature's confirmation slides the whole line. One clock moves the
/// words and the bubble's edges, so they start, ease and stop together.
@MainActor
@Observable
final class MenuBarConfirmationBubble {
    static let panelSize = NSSize(width: 640, height: 72)
    /// Room above the bubble's body for the arrow, as in a system popover.
    static let bodyTop: CGFloat = 13
    static let bodyHeight: CGFloat = 32

    struct Word: Identifiable {
        let id: Int
        let string: String
        let color: Color
        /// From the body's left edge, and up from the resting line.
        var x: CGFloat
        var rise: CGFloat = 0
        var opacity: Double = 1
    }

    private struct Motion {
        let id: Int
        let from: (x: CGFloat, rise: CGFloat, opacity: Double)
        let to: (x: CGFloat, rise: CGFloat, opacity: Double)
    }

    private static let changeDuration: TimeInterval = 0.15
    /// When in the change (0...1) old words are gone and new ones appear.
    private static let fadeOutEnd: CGFloat = 0.4
    private static let fadeInStart: CGFloat = 0.2
    private static let slideDistance: CGFloat = 9
    /// The text's inset from the body's side, as an AppKit label has it.
    private static let textInset = MenuBarConfirmationPopover.horizontalPadding + 2
    private static let screenMargin: CGFloat = 8

    private(set) var words: [Word] = []
    private(set) var left: CGFloat = 0
    private(set) var right: CGFloat = 0
    private(set) var arrowX: CGFloat = 0
    private(set) var isOpen = false

    @ObservationIgnored private var lineIDs: [Int] = []
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var bodyWidth: CGFloat = 0
    @ObservationIgnored private var bounds: ClosedRange<CGFloat> = 0...0
    @ObservationIgnored private var scale: CGFloat = 2
    @ObservationIgnored private var motions: [Motion] = []
    @ObservationIgnored private var startEdges: (left: CGFloat, right: CGFloat) = (0, 0)
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var changeStart: CFTimeInterval?

    func place(arrowX: CGFloat, within bounds: ClosedRange<CGFloat>, scale: CGFloat) {
        self.arrowX = arrowX
        self.bounds = bounds
        self.scale = scale
    }

    func open() {
        guard !isOpen else { return }
        withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
            isOpen = true
        }
    }

    func close(completion: @escaping () -> Void) {
        withAnimation(.easeInOut(duration: 0.14)) {
            isOpen = false
        } completion: {
            // Shown again while closing.
            guard !self.isOpen else { return }
            self.finishChange()
            completion()
        }
    }

    /// Animates on the window's display when it is given one.
    func setText(_ text: MenuBarConfirmationText, animatedIn window: NSWindow?) {
        let font = NSFont.menuBarFont(ofSize: 0)
        var x = Self.textInset
        let next = text.words.map { word in
            nextID += 1
            defer { x += (word.string as NSString).size(withAttributes: [.font: font]).width }
            return Word(id: nextID, string: word.string, color: Color(nsColor: word.color), x: x)
        }
        bodyWidth = (x + Self.textInset).rounded(.up)

        let line = lineIDs.compactMap { id in words.first { $0.id == id } }
        let isSameFeature = line.first?.string == next.first?.string
        let slide = text.isEnabled ? Self.slideDistance : -Self.slideDistance

        // Everything starts from where it is now, which may be mid-change.
        startEdges = (left, right)
        motions = words.filter { !lineIDs.contains($0.id) }.map { word in
            Motion(id: word.id, from: Self.state(of: word), to: (word.x, word.rise, 0))
        }
        lineIDs = next.enumerated().map { index, new in
            let old = line.indices.contains(index) ? line[index] : nil
            if let old, isSameFeature, old.string == new.string {
                motions.append(Motion(id: old.id, from: Self.state(of: old), to: Self.state(of: new)))
                return old.id
            }
            if let old {
                motions.append(Motion(id: old.id, from: Self.state(of: old), to: (old.x, slide, 0)))
            }
            words.append(new)
            motions.append(Motion(id: new.id, from: (new.x, -slide, 0), to: Self.state(of: new)))
            return new.id
        }

        guard let window, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            finishChange()
            return
        }
        showChange(at: 0)
        changeStart = nil
        if displayLink == nil {
            let link = window.displayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        // Timed from the first frame, so a busy moment cannot eat the start.
        let start = changeStart ?? link.timestamp
        changeStart = start
        let time = (link.targetTimestamp - start) / Self.changeDuration
        if time < 1 {
            showChange(at: time)
        } else {
            finishChange()
        }
    }

    private func showChange(at time: CGFloat) {
        let progress = Self.easeOut(time)
        for motion in motions {
            guard let index = words.firstIndex(where: { $0.id == motion.id }) else { continue }
            let fade = motion.to.opacity < motion.from.opacity
                ? Self.easeOut(time / Self.fadeOutEnd)
                : Self.easeOut((time - Self.fadeInStart) / (1 - Self.fadeInStart))
            words[index].x = motion.from.x + (motion.to.x - motion.from.x) * progress
            words[index].rise = motion.from.rise + (motion.to.rise - motion.from.rise) * progress
            words[index].opacity = motion.from.opacity + (motion.to.opacity - motion.from.opacity) * fade
        }

        // Centered under the arrow, kept on screen, and sharp once it rests.
        let centered = min(max(arrowX - bodyWidth / 2, bounds.lowerBound + Self.screenMargin),
                           bounds.upperBound - Self.screenMargin - bodyWidth)
        let restingLeft = (centered * scale).rounded() / scale
        left = startEdges.left + (restingLeft - startEdges.left) * progress
        right = startEdges.right + (restingLeft + bodyWidth - startEdges.right) * progress
    }

    private func finishChange() {
        displayLink?.invalidate()
        displayLink = nil
        guard !motions.isEmpty else { return }
        showChange(at: 1)
        motions = []
        words.removeAll { !lineIDs.contains($0.id) }
    }

    private static func state(of word: Word) -> (x: CGFloat, rise: CGFloat, opacity: Double) {
        (word.x, word.rise, word.opacity)
    }

    private static func easeOut(_ time: CGFloat) -> CGFloat {
        let remaining = 1 - min(max(time, 0), 1)
        return 1 - remaining * remaining
    }
}

private struct MenuBarConfirmationBubbleView: View {
    let bubble: MenuBarConfirmationBubble
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let size = MenuBarConfirmationBubble.panelSize
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(bubble.words) { word in
                Text(word.string)
                    .foregroundStyle(word.color)
                    .fixedSize()
                    .opacity(word.opacity)
                    .offset(
                        x: bubble.left + word.x,
                        y: MenuBarConfirmationBubble.bodyTop + MenuBarConfirmationPopover.verticalPadding - word.rise
                    )
            }
        }
        .font(Font(NSFont.menuBarFont(ofSize: 0)))
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .glassEffect(.regular, in: MenuBarBubbleShape(left: bubble.left, right: bubble.right, arrowX: bubble.arrowX))
        // Grows out of the arrow's tip, as system popovers do.
        .scaleEffect(
            bubble.isOpen || reduceMotion ? 1 : 0.2,
            anchor: UnitPoint(x: bubble.arrowX / size.width, y: 2.35 / size.height)
        )
        .opacity(bubble.isOpen ? 1 : 0)
        .accessibilityElement(children: .combine)
    }
}

/// The system popover's outline: a pill with continuous corners and an arrow
/// on top. Distances are read off the outline AppKit draws.
private struct MenuBarBubbleShape: Shape {
    var left: CGFloat
    var right: CGFloat
    var arrowX: CGFloat

    func path(in rect: CGRect) -> Path {
        let top = rect.minY + MenuBarConfirmationBubble.bodyTop
        let bottom = top + MenuBarConfirmationBubble.bodyHeight

        var path = Path()
        path.move(to: CGPoint(x: left + 22.93, y: top))
        // Arrow, left to right.
        path.addLine(to: CGPoint(x: arrowX - 15.99, y: top))
        path.addCurve(
            to: CGPoint(x: arrowX - 10.42, y: top - 2.35),
            control1: CGPoint(x: arrowX - 13.89, y: top),
            control2: CGPoint(x: arrowX - 11.88, y: top - 0.85)
        )
        path.addLine(to: CGPoint(x: arrowX - 3.86, y: top - 9.05))
        path.addCurve(
            to: CGPoint(x: arrowX + 3.86, y: top - 9.05),
            control1: CGPoint(x: arrowX - 1.73, y: top - 11.18),
            control2: CGPoint(x: arrowX + 1.73, y: top - 11.18)
        )
        path.addLine(to: CGPoint(x: arrowX + 10.42, y: top - 2.35))
        path.addCurve(
            to: CGPoint(x: arrowX + 15.99, y: top),
            control1: CGPoint(x: arrowX + 11.88, y: top - 0.85),
            control2: CGPoint(x: arrowX + 13.89, y: top)
        )
        path.addLine(to: CGPoint(x: right - 22.93, y: top))
        addCap(to: &path, side: right, inward: -1, from: top, to: bottom)
        path.addLine(to: CGPoint(x: left + 22.93, y: bottom))
        addCap(to: &path, side: left, inward: 1, from: bottom, to: top)
        path.closeSubpath()
        return path
    }

    /// One rounded end, drawn from the `start` edge around to the `end` edge.
    private func addCap(to path: inout Path, side: CGFloat, inward: CGFloat, from start: CGFloat, to end: CGFloat) {
        let direction: CGFloat = end > start ? 1 : -1
        func point(_ x: CGFloat, _ y: CGFloat, from edge: CGFloat, _ sign: CGFloat) -> CGPoint {
            CGPoint(x: side + inward * x, y: edge + sign * y)
        }
        let near = { point($0, $1, from: start, direction) }
        let far = { point($0, $1, from: end, -direction) }
        path.addCurve(to: near(9.47, 1.12), control1: near(16.33, 0), control2: near(13.03, 0))
        path.addCurve(to: near(1.07, 9.45), control1: near(5.59, 2.54), control2: near(2.58, 5.62))
        path.addCurve(to: near(0, 16), control1: near(0.32, 11.44), control2: near(0, 13.51))
        path.addCurve(to: far(1.07, 9.45), control1: far(0, 13.51), control2: far(0.32, 11.44))
        path.addCurve(to: far(9.47, 1.12), control1: far(2.58, 5.62), control2: far(5.59, 2.54))
        path.addCurve(to: far(22.93, 0), control1: far(13.03, 0), control2: far(16.33, 0))
    }
}
