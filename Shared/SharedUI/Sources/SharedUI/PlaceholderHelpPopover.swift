import SwiftUI

public struct PlaceholderHelpItem: Identifiable, Sendable {
    public var token: String
    public var description: String

    public var id: String { token }

    public init(token: String, description: String) {
        self.token = token
        self.description = description
    }
}

public struct PlaceholderHelpPopover: View {
    let items: [PlaceholderHelpItem]
    var footer: String?
    var tokenWidth: CGFloat

    public init(
        items: [PlaceholderHelpItem],
        footer: String? = nil,
        tokenWidth: CGFloat = 154
    ) {
        self.items = items
        self.footer = footer
        self.tokenWidth = tokenWidth
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(item.token)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: tokenWidth, alignment: .leading)
                    Text(item.description)
                        .foregroundStyle(.secondary)
                }
            }
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(width: 470, alignment: .leading)
    }
}

public struct PlaceholderHelpButton: View {
    let items: [PlaceholderHelpItem]
    var footer: String?
    var tokenWidth: CGFloat
    var accessibilityLabel: String

    @State private var showsHelp = false

    public init(
        items: [PlaceholderHelpItem],
        footer: String? = nil,
        tokenWidth: CGFloat = 154,
        accessibilityLabel: String = "Show available placeholders"
    ) {
        self.items = items
        self.footer = footer
        self.tokenWidth = tokenWidth
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        Button {
            showsHelp.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
        }
        .padding(.leading, 4)
        .buttonStyle(.borderless)
        .help("Show available placeholders")
        .accessibilityLabel(accessibilityLabel)
        .popover(isPresented: $showsHelp, arrowEdge: .trailing) {
            PlaceholderHelpPopover(
                items: items,
                footer: footer,
                tokenWidth: tokenWidth
            )
        }
    }
}
