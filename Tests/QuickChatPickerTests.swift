import AppKit
import SwiftUI

@main
private enum QuickChatPickerTests {
    @MainActor
    static func main() {
        let button = StableMenuPopUpButton(frame: .zero, pullsDown: false)
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .regular))
        button.addItems(withTitles: ["gpt-5.6-luna", "A much longer model name from another provider"])
        button.selectItem(at: 0)
        let initialWidth = button.intrinsicContentSize.width
        precondition(initialWidth > 32 && initialWidth < 180)

        button.menu?.update()
        _ = button.menu?.size
        button.invalidateIntrinsicContentSize()
        precondition(button.intrinsicContentSize.width == initialWidth)

        var selectedID = "luna"
        button.item(at: 1)?.representedObject = "long-model"
        let coordinator = StableMenuPicker<String>.Coordinator(selection: Binding(
            get: { selectedID }, set: { selectedID = $0 }
        ))
        button.selectItem(at: 1)
        coordinator.selectItem(button)
        precondition(selectedID == "long-model")
        precondition(button.intrinsicContentSize.width == 180)

        button.selectItem(at: 0)
        precondition(button.intrinsicContentSize.width == initialWidth)

        for title in ["gpt-5.6-luna", "gpt-5.4-2026-03-05", "OpenAI", "Fireworks", "OpenCode", "Low", "Medium", "XHigh", "Default"] {
            let nativeButton = NSPopUpButton(frame: .zero, pullsDown: false)
            nativeButton.font = button.font
            nativeButton.addItem(withTitle: title)
            button.item(at: 0)?.title = title
            let requiredSize = nativeButton.intrinsicContentSize
            precondition(requiredSize.width <= 180)
            let fittedSize = button.intrinsicContentSize
            precondition(fittedSize.width >= requiredSize.width
                         && fittedSize.width <= requiredSize.width + 1
                         && fittedSize.height == requiredSize.height,
                         "\(title): expected native size \(requiredSize), got \(button.intrinsicContentSize)")
            precondition(button.numberOfItems == 2,
                         "Sizing must not modify the actual menu")
            button.menu?.update()
            _ = button.menu?.size
            button.invalidateIntrinsicContentSize()
            precondition(button.intrinsicContentSize == fittedSize,
                         "Measuring the menu must not grow the selected control")
        }
        verifySettingsPicker()
        print("Shared menu picker tests passed")
    }

    private enum Effort: Hashable { case low, high }

    @MainActor
    private static func verifySettingsPicker() {
        var selection = Effort.low
        var values: [(id: Effort, title: String)] = [
            (.low, "Low"), (.high, "A much longer option that should only widen the open menu"),
        ]
        func row(disabled: Bool) -> some View {
            SettingsMenuRow(
                title: "Reasoning effort",
                subtitle: "Choose an effort",
                selection: Binding(get: { selection }, set: { selection = $0 }),
                menuWidth: 220,
                items: values
            )
            .controlSize(.small)
            .disabled(disabled)
        }
        let host = NSHostingView(rootView: row(disabled: false))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 80)
        func layout() {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
        }
        layout()
        guard let button = descendant(in: host, of: StableMenuPopUpButton.self) else {
            preconditionFailure("Settings rows must use the shared native picker")
        }
        precondition(button.controlSize == .small && button.isEnabled)
        precondition(button.accessibilityLabel() == "Reasoning effort")
        precondition(button.maximumWidth == 220 && button.title == "Low")
        let initialSize = button.intrinsicContentSize
        button.menu?.update()
        _ = button.menu?.size
        precondition(button.intrinsicContentSize == initialSize)

        button.selectItem(at: 1)
        precondition(button.sendAction(button.action, to: button.target))
        precondition(selection == .high, "Native selection must update the typed binding")
        precondition(button.intrinsicContentSize.width == 220)

        values = [(.high, "High renamed"), (.low, "Low")]
        host.rootView = row(disabled: true)
        layout()
        precondition(!button.isEnabled && button.indexOfSelectedItem == 0)
        precondition(button.title == "High renamed" && button.numberOfItems == 2)
        precondition(selection == .high, "Updating options must not write a different selection")

        let native = NSPopUpButton(frame: .zero, pullsDown: false)
        native.controlSize = .small
        native.font = button.font
        native.addItem(withTitle: button.title)
        let fitted = button.intrinsicContentSize
        let required = native.intrinsicContentSize
        precondition(fitted.width >= required.width && fitted.width <= required.width + 1)
        precondition(fitted.height == required.height)
    }

    @MainActor
    private static func descendant<T: NSView>(in view: NSView, of type: T.Type) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { descendant(in: $0, of: type) }.first
    }
}
