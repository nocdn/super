import AppKit
import SwiftUI

/// A native menu picker whose closed width depends only on its selected title.
public struct StableMenuPicker<Selection: Hashable>: NSViewRepresentable {
    let label: String
    let items: [(id: Selection, title: String)]
    @Binding var selection: Selection
    let maximumWidth: CGFloat

    public init(
        label: String,
        items: [(id: Selection, title: String)],
        selection: Binding<Selection>,
        maximumWidth: CGFloat = 180
    ) {
        self.label = label
        self.items = items
        _selection = selection
        self.maximumWidth = maximumWidth
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    public func makeNSView(context: Context) -> StableMenuPopUpButton {
        let button = StableMenuPopUpButton(frame: .zero, pullsDown: false)
        button.cell?.lineBreakMode = .byTruncatingTail
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectItem(_:))
        return button
    }

    public func updateNSView(_ button: StableMenuPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        button.setAccessibilityLabel(label)
        button.maximumWidth = maximumWidth
        switch context.environment.controlSize {
        case .mini: button.controlSize = .mini
        case .small: button.controlSize = .small
        case .regular: button.controlSize = .regular
        case .large: button.controlSize = .large
        case .extraLarge: button.controlSize = .extraLarge
        @unknown default: button.controlSize = .regular
        }
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: button.controlSize))
        let menuMatches = button.numberOfItems == items.count
            && zip(button.itemArray, items).allSatisfy { item, option in
                item.representedObject as? Selection == option.id && item.title == option.title
            }
        if !menuMatches {
            button.removeAllItems()
            for option in items {
                let item = NSMenuItem(title: option.title, action: nil, keyEquivalent: "")
                item.representedObject = option.id
                button.menu?.addItem(item)
            }
        }
        button.selectItem(at: items.firstIndex(where: { $0.id == selection }) ?? -1)
        button.isEnabled = context.environment.isEnabled
        button.invalidateIntrinsicContentSize()
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: StableMenuPopUpButton,
        context: Context
    ) -> CGSize? {
        nsView.intrinsicContentSize
    }

    @MainActor
    public final class Coordinator: NSObject {
        var selection: Binding<Selection>

        init(selection: Binding<Selection>) {
            self.selection = selection
        }

        @objc func selectItem(_ button: StableMenuPopUpButton) {
            guard let id = button.selectedItem?.representedObject as? Selection else { return }
            selection.wrappedValue = id
            button.invalidateIntrinsicContentSize()
        }
    }
}

public final class StableMenuPopUpButton: NSPopUpButton {
    var maximumWidth: CGFloat = 180

    public override var intrinsicContentSize: NSSize {
        guard let sizingCell = cell?.copy() as? NSPopUpButtonCell else {
            return super.intrinsicContentSize
        }
        // Measure native chrome without letting other menu titles affect it.
        sizingCell.menu = NSMenu()
        sizingCell.addItem(withTitle: selectedItem?.title ?? "")
        sizingCell.selectItem(at: 0)
        var size = sizingCell.cellSize
        // Detached cell measurements can round one point below the drawn control.
        size.width = min(maximumWidth, ceil(size.width) + 1)
        return size
    }
}
