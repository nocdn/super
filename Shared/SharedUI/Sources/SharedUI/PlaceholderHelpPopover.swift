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
    /// False (default): key column monospaced, value column regular — the
    /// placeholder layout. True: key column regular, value column
    /// monospaced — the status layout.
    var valueMonospaced: Bool

    public init(
        items: [PlaceholderHelpItem],
        footer: String? = nil,
        tokenWidth: CGFloat = 154,
        valueMonospaced: Bool = false
    ) {
        self.items = items
        self.footer = footer
        self.tokenWidth = tokenWidth
        self.valueMonospaced = valueMonospaced
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(item.token)
                        .font(.system(.body, design: valueMonospaced ? .default : .monospaced))
                        .frame(width: tokenWidth, alignment: .leading)
                    Text(item.description)
                        .font(.system(.body, design: valueMonospaced ? .monospaced : .default))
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
    var valueMonospaced: Bool
    var accessibilityLabel: String
    var helpText: String

    @State private var showsHelp = false

    public init(
        items: [PlaceholderHelpItem],
        footer: String? = nil,
        tokenWidth: CGFloat = 154,
        valueMonospaced: Bool = false,
        accessibilityLabel: String = "Show available placeholders",
        helpText: String = "Show available placeholders"
    ) {
        self.items = items
        self.footer = footer
        self.tokenWidth = tokenWidth
        self.valueMonospaced = valueMonospaced
        self.accessibilityLabel = accessibilityLabel
        self.helpText = helpText
    }

    public var body: some View {
        Button {
            showsHelp.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
        }
        .padding(.leading, 4)
        .buttonStyle(.borderless)
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
        .popover(isPresented: $showsHelp, arrowEdge: .trailing) {
            PlaceholderHelpPopover(
                items: items,
                footer: footer,
                tokenWidth: tokenWidth,
                valueMonospaced: valueMonospaced
            )
        }
    }
}
