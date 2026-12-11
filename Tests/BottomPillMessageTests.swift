import AppKit

@main
private enum BottomPillMessageTests {
    @MainActor
    static func main() {
        let short = BottomPillMessageView.Content.label(text: "Added to Dictation Dictionary")
        let long = BottomPillMessageView.Content.label(
            text: "Selection unavailable. Use right-click → Services in this app."
        )

        // Short messages keep the usual pill; long ones get room to show whole.
        expect(BottomPillMessageView.preferredSize(fitting: [short]) == BottomPillMessageView.preferredSize, "short size")
        let size = BottomPillMessageView.preferredSize(fitting: [long])
        expect(size.width > BottomPillMessageView.preferredSize.width, "long message must widen the pill")
        expect(BottomPillMessageView(content: long, size: size).fits(long), "long message must fit")
        expect(!BottomPillMessageView(content: short).fits(long), "default pill is too narrow for it")
        testCancelShowsUnderThePointer()
        print("Bottom pill message tests passed")
    }

    /// The panel lets clicks through until the pointer is on a pill that can
    /// be cancelled; then only its circle cancels.
    @MainActor
    private static func testCancelShowsUnderThePointer() {
        func files(_ value: Int) -> BottomPillMessageView.Content {
            .label(text: "Transcribing files", count: .init(value: value, total: 3))
        }
        let size = BottomPillMessageView.preferredSize
        let pill = BottomPillMessageView(content: files(1), size: size)
        let panel = CursorFollowingPanel(
            hostedView: pill,
            contentSize: size,
            cursor: .zero,
            screenFrame: CGRect(x: 0, y: 0, width: 1_440, height: 900),
            configuration: BottomPill.panelConfiguration
        )
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        var pointer = CGPoint(x: center.x, y: center.y + 200)
        pill.pointerLocation = { pointer }
        var cancelCount = 0
        func press(_ point: CGPoint) {
            let event = NSEvent.mouseEvent(
                with: .leftMouseDown, location: panel.convertPoint(fromScreen: point), modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )!
            pill.mouseDown(with: event)
        }
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }

        pointer = center
        settle()
        expect(panel.ignoresMouseEvents, "a pill with nothing to cancel never takes clicks")
        pointer.y += 200
        pill.onCancel = { cancelCount += 1 }
        settle()
        expect(panel.ignoresMouseEvents, "clicks pass through while the pointer is elsewhere")

        pointer = center
        settle()
        expect(!panel.ignoresMouseEvents, "the hovered pill takes clicks")
        press(center)
        expect(cancelCount == 0, "only the circle cancels")
        let width = BottomPillLabel(text: "Transcribing files", count: .init(value: 1, total: 3)).pillWidth + 22
        let circle = CGPoint(x: center.x - width / 2 + BottomPill.height / 2, y: center.y)
        press(circle)
        expect(cancelCount == 1, "the circle cancels")

        pill.show(files(2))
        expect(pill.content == files(2), "the count goes up in place")
        pointer.y += 200
        settle()
        expect(panel.ignoresMouseEvents, "clicks pass through once the pointer leaves")
        pointer = center
        settle()
        pill.onCancel = nil
        expect(panel.ignoresMouseEvents, "clicks pass through once there is nothing to cancel")
        press(circle)
        expect(cancelCount == 1, "a finished pill can't be cancelled")
        pill.stop()
    }

    /// Longer than the circle takes to show or go.
    private static func settle() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }
}
