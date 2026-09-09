import SharedUI
import SwiftUI

struct LLMOCRSettingsView: View {
    @ObservedObject private var preferences = LLMOCRPreferences.shared

    var body: some View {
        SettingsMenuRow(
            title: "Provider",
            subtitle: "Sends the selected screenshot to OpenAI for text extraction.",
            selection: .constant("openai"),
            menuWidth: 160,
            items: [(id: "openai", title: "OpenAI")]
        )

        HStack {
            SettingLabel(
                title: "OpenAI API key",
                subtitle: preferences.apiKeyStatusText
            )
            Spacer()
            SecureField("API key", text: Binding(
                get: { preferences.apiKey },
                set: { preferences.setAPIKey($0) }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(width: 220)
            .onSubmit { preferences.refreshModels() }
            .settingsResignsFocusOnCommit()
            .accessibilityLabel("OpenAI API key")
        }

        HStack {
            SettingLabel(
                title: "Available OpenAI models",
                subtitle: preferences.modelStatusText
            )
            Spacer()
            if preferences.isLoadingModels {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading available models")
            }
            Button("Refresh") { preferences.refreshModels() }
                .disabled(!preferences.canRefreshModels)
        }

        SettingsMenuRow(
            title: "Model",
            subtitle: "The image-capable model used to extract text.",
            selection: Binding(
                get: { preferences.modelID },
                set: { preferences.setModelID($0) }
            ),
            menuWidth: 220,
            items: preferences.models.map { (id: $0.id, title: $0.displayName) }
        )

        SettingsMenuRow(
            title: "Default reasoning effort",
            subtitle: "The effort used for each text extraction.",
            selection: Binding(
                get: { preferences.reasoningEffort },
                set: { preferences.setReasoningEffort($0) }
            ),
            menuWidth: 160,
            items: preferences.supportedReasoningEfforts.map { (id: $0, title: $0.title) }
        )
        .onAppear { preferences.refreshModels() }
    }
}
