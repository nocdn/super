import AppKit
import SwiftUI

struct QuickChatPicker: NSViewRepresentable {
    let label: String
    let items: [(id: String, title: String)]
    @Binding var selection: String

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> QuickChatPopUpButton {
        let button = QuickChatPopUpButton(frame: .zero, pullsDown: false)
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .regular))
        button.cell?.lineBreakMode = .byTruncatingTail
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectItem(_:))
        button.setAccessibilityLabel(label)
        return button
    }

    func updateNSView(_ button: QuickChatPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        button.setAccessibilityLabel(label)
        let menuMatches = button.numberOfItems == items.count
            && zip(button.itemArray, items).allSatisfy { item, option in
                item.representedObject as? String == option.id && item.title == option.title
            }
        if !menuMatches {
            button.removeAllItems()
            for option in items {
                let item = NSMenuItem(title: option.title, action: nil, keyEquivalent: "")
                item.representedObject = option.id
                button.menu?.addItem(item)
            }
        }
        if let index = items.firstIndex(where: { $0.id == selection }) {
            button.selectItem(at: index)
        }
        button.isEnabled = context.environment.isEnabled
        button.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: QuickChatPopUpButton,
        context: Context
    ) -> CGSize? {
        nsView.intrinsicContentSize
    }

    final class Coordinator: NSObject {
        var selection: Binding<String>

        init(selection: Binding<String>) {
            self.selection = selection
        }

        @objc func selectItem(_ button: QuickChatPopUpButton) {
            guard let id = button.selectedItem?.representedObject as? String else { return }
            selection.wrappedValue = id
            button.invalidateIntrinsicContentSize()
        }
    }
}

final class QuickChatPopUpButton: NSPopUpButton {
    override var intrinsicContentSize: NSSize {
        guard let sizingCell = cell?.copy() as? NSPopUpButtonCell else {
            return super.intrinsicContentSize
        }
        // Measure native chrome with only the selected title, not the widest option.
        sizingCell.menu = NSMenu()
        sizingCell.addItem(withTitle: selectedItem?.title ?? "")
        sizingCell.selectItem(at: 0)
        var size = sizingCell.cellSize
        // Detached cell measurements can round one point below the drawn control.
        size.width = min(180, ceil(size.width) + 1)
        return size
    }
}
