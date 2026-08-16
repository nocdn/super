import SwiftUI

public struct SwitchSettingRow: View {
    @Binding var isOn: Bool
    let title: String
    let subtitle: String

    public init(isOn: Binding<Bool>, title: String, subtitle: String) {
        _isOn = isOn
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity)
    }
}
