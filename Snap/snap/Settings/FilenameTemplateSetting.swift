//
//  FilenameTemplateSetting.swift
//  snap
//

import SharedUI
import SwiftUI

struct FilenameTemplateSetting: View {
    @Binding var template: String
    @Binding var lowercaseAppName: Bool
    let subtitle: String
    let defaultTemplate: String

    private var validationMessage: String? {
        MediaFilenameTemplate.validationMessage(for: template)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Customize file name")
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    SettingsPlaceholderTextField(
                        text: $template,
                        placeholder: defaultTemplate,
                        accessibilityLabel: "Custom file name",
                        style: .anyBraces,
                        allowsChange: { proposed in
                            !MediaFilenameTemplate.containsWhitespaceInsidePlaceholder(proposed)
                        }
                    )
                    .frame(height: 24)

                    PlaceholderHelpButton(
                        items: Self.helpItems,
                        footer: "The file extension is added automatically.",
                        tokenWidth: 128,
                        accessibilityLabel: "Show available file name placeholders"
                    )
                }

                if let validationMessage {
                    Text(validationMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if template.contains("{app}") {
                SwitchSettingRow(
                    isOn: $lowercaseAppName,
                    title: "Lowercase app name",
                    subtitle: "Writes the captured application name in lowercase."
                )
            }
        }
    }

    private static let helpItems = [
        PlaceholderHelpItem(token: "{dateTime}", description: "Full date and time, for example 18-09-2026-18-59"),
        PlaceholderHelpItem(token: "{date-{ ... }}", description: "Modular date, supports DD, MM, YY, YYYY, hh, mm, ss within the inside parentheses"),
        PlaceholderHelpItem(token: "{app}", description: "The application being captured"),
        PlaceholderHelpItem(token: "{window}", description: "The foremost captured window’s title"),
        PlaceholderHelpItem(token: "{dimensions}", description: "Output size, for example 1920x1080"),
        PlaceholderHelpItem(token: "{width}", description: "Output width in pixels"),
        PlaceholderHelpItem(token: "{height}", description: "Output height in pixels"),
    ]
}
