import SwiftUI

public struct KeyboardShortcutSettingRow: View {
    let title: String
    let subtitle: String
    let shortcut: SharedShortcut?
    /// Return `nil` to accept, or an error string to reject and beep.
    let onRecord: (SharedShortcut?) -> String?
    var onRecordingActiveChange: ((Bool) -> Void)?
    let allowsUnmodifiedKeys: Bool

    @State private var errorMessage: String?

    public init(
        title: String,
        subtitle: String,
        shortcut: SharedShortcut?,
        onRecord: @escaping (SharedShortcut?) -> String?,
        onRecordingActiveChange: ((Bool) -> Void)? = nil,
        allowsUnmodifiedKeys: Bool = false
    ) {
        self.title = title
        self.subtitle = subtitle
        self.shortcut = shortcut
        self.onRecord = onRecord
        self.onRecordingActiveChange = onRecordingActiveChange
        self.allowsUnmodifiedKeys = allowsUnmodifiedKeys
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                SettingLabel(title: title, subtitle: subtitle)
                Spacer()
                ShortcutRecorderControl(
                    shortcut: shortcut,
                    onRecord: { candidate in
                        if let message = onRecord(candidate) {
                            errorMessage = message
                            return false
                        }
                        errorMessage = nil
                        return true
                    },
                    onRecordingActiveChange: onRecordingActiveChange,
                    allowsUnmodifiedKeys: allowsUnmodifiedKeys
                )
                .frame(width: 104, height: 26)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}
