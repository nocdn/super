import SwiftUI

public struct SettingsSectionHeader: View {
    let title: String

    public init(title: String) {
        self.title = title
    }

    public var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.headline)
                .fontWeight(.medium)

            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
        }
    }
}
