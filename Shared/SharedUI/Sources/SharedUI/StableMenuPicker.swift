import AppKit
import SwiftUI

/// A native menu picker whose closed width depends only on its selected title.
public struct StableMenuPicker<Selection: Hashable>: NSViewRepresentable {
    /// Items under an optional heading.
    public struct Section {
        let title: String?
        let items: [(id: Selection, title: String)]

        public init(title: String? = nil, items: [(id: Selection, title: String)]) {
            self.title = title
            self.items = items
        }
    }

    let label: String
    let sections: [Section]
    @Binding var selection: Selection
    let maximumWidth: CGFloat

    public init(
        label: String,
        items: [(id: Selection, title: String)],
        selection: Binding<Selection>,
        maximumWidth: CGFloat = 180
    ) {
        self.init(label: label, sections: [Section(items: items)], selection: selection, maximumWidth: maximumWidth)
    }

    public init(
        label: String,
        sections: [Section],
        selection: Binding<Selection>,
        maximumWidth: CGFloat = 180
    ) {
        self.label = label
        self.sections = sections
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
        // A nil id is a section's heading.
        let entries: [(id: Selection?, title: String)] = sections.flatMap { section in
            (section.title.map { [(id: nil, title: $0)] } ?? []) + section.items.map { (id: $0.id, title: $0.title) }
        }
        let menuMatches = button.numberOfItems == entries.count
            && zip(button.itemArray, entries).allSatisfy { item, entry in
                item.representedObject as? Selection == entry.id && item.title == entry.title
            }
        if !menuMatches {
            button.removeAllItems()
            for entry in entries {
                let item: NSMenuItem
                if let id = entry.id {
                    item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
                    item.representedObject = id
                } else {
                    item = .sectionHeader(title: entry.title)
                }
                button.menu?.addItem(item)
            }
        }
        button.selectItem(at: entries.firstIndex(where: { $0.id == selection }) ?? -1)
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
