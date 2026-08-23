import SwiftUI

public struct SettingLabel: View {
    let title: String
    let subtitle: String
    let subtitleFont: Font

    public init(
        title: String,
        subtitle: String,
        subtitleFont: Font = .caption
    ) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleFont = subtitleFont
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle)
                .font(subtitleFont)
                .foregroundStyle(.secondary)
        }
    }
}