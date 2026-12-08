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
        print("Bottom pill message tests passed")
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }
}
