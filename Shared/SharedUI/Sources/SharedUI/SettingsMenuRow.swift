import SwiftUI

public struct SettingsMenuRow<Selection: Hashable, MenuContent: View>: View {
    let title: String
    let subtitle: String
    @Binding var selection: Selection
    var menuWidth: CGFloat
    let menuContent: MenuContent
    private var items: [(id: Selection, title: String)]?

    public init(
        title: String,
        subtitle: String,
        selection: Binding<Selection>,
        menuWidth: CGFloat = 140,
        @ViewBuilder menuContent: () -> MenuContent
    ) {
        self.title = title
        self.subtitle = subtitle
        _selection = selection
        self.menuWidth = menuWidth
        self.menuContent = menuContent()
    }

    public var body: some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()
            Group {
                if let items {
                    StableMenuPicker(
                        label: title,
                        items: items,
                        selection: $selection,
                        maximumWidth: menuWidth
                    )
                } else {
                    Picker(title, selection: $selection) {
                        menuContent
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }
            .frame(width: menuWidth, alignment: .trailing)
        }
    }

    public init(
        title: String,
        subtitle: String,
        selection: Binding<Selection>,
        menuWidth: CGFloat = 140,
        items: [(id: Selection, title: String)]
    ) where MenuContent == EmptyView {
        self.title = title
        self.subtitle = subtitle
        _selection = selection
        self.menuWidth = menuWidth
        self.items = items
        menuContent = EmptyView()
    }
}
