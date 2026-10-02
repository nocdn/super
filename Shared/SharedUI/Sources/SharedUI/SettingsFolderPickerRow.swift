import AppKit
import SwiftUI

public struct SettingsFolderPickerRow: View {
    @Binding var folderPath: String
    var defaultPath: String
    var mediaName: String

    public init(folderPath: Binding<String>, defaultPath: String, mediaName: String) {
        _folderPath = folderPath
        self.defaultPath = defaultPath
        self.mediaName = mediaName
    }

    public var body: some View {
        HStack(spacing: 8) {
            SettingLabel(
                title: "Save folder",
                subtitle: (folderPath as NSString).abbreviatingWithTildeInPath
            )
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 280, alignment: .leading)

            Spacer()

            if folderPath != defaultPath {
                Button("Reset") {
                    folderPath = defaultPath
                }
            }

            Button("Choose…") {
                chooseFolder()
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a folder where \(mediaName) are automatically saved."
        panel.directoryURL = URL(fileURLWithPath: folderPath, isDirectory: true)

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folderPath = url.standardizedFileURL.path
    }
}

public struct SettingsTextAreaStyle: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    let accessibilityLabel: String

    public init(accessibilityLabel: String) {
        self.accessibilityLabel = accessibilityLabel
    }

    public func body(content: Content) -> some View {
        content
            .frame(minHeight: 130)
            .padding(4)
            // Disabled areas recede to the window fill, like a disabled field.
            .background(isEnabled ? AnyShapeStyle(.background) : AnyShapeStyle(.quinary))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .stroke(.separator)
            }
            .padding(.top, 6)
            .accessibilityLabel(accessibilityLabel)
    }
}

public extension View {
    func settingsTextArea(accessibilityLabel: String) -> some View {
        modifier(SettingsTextAreaStyle(accessibilityLabel: accessibilityLabel))
    }
}
