import AppKit
import SwiftUI

@main
private enum QuickChatPickerTests {
    @MainActor
    static func main() {
        let button = QuickChatPopUpButton(frame: .zero, pullsDown: false)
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
        let coordinator = QuickChatPicker.Coordinator(selection: Binding(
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
        print("Quick Chat picker tests passed")
    }
}
