import SwiftUI

@MainActor
struct BrainsSettingsPane: View {
    @Bindable private var store: SettingsStore
    @State private var keyError: String?
    @State private var savedNotice = false

    init(store: SettingsStore = .shared) {
        self.store = store
    }

    private var selectedProvider: SettingsStore.Provider {
        SettingsStore.Provider(rawValue: store.provider) ?? .openai
    }

    var body: some View {
        Form {
            Section {
                Picker("Provider", selection: $store.provider) {
                    ForEach(SettingsStore.Provider.allCases) { provider in
                        Text(provider.title).tag(provider.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: store.provider) { oldValue, newValue in
                    store.providerDidChange(from: oldValue, to: newValue)
                    keyError = nil
                    savedNotice = false
                }
            } header: {
                Text("Provider")
            } footer: {
                Text("Mac talks to one provider at a time. Your key is sent only to that provider.")
            }

            if selectedProvider == .mock {
                Section {
                    Label("Local test route — no key or network needed", systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                } footer: {
                    Text("Mock answers deterministically so you can try Mac without an account.")
                }
            } else {
                endpointSection
                keySection
            }

            saveSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }

    @ViewBuilder
    private var endpointSection: some View {
        Section {
            TextField(
                "Base URL",
                text: $store.baseURL,
                prompt: Text(SettingsStore.defaultBaseURL(for: store.provider))
            )
            TextField(
                "Model",
                text: $store.model,
                prompt: Text(selectedProvider.modelPlaceholder)
            )
            if selectedProvider == .openai {
                Text("For a local OpenAI-compatible server such as Ollama or LM Studio, enter its loopback address like http://127.0.0.1:<port>/v1 and the model name that server exposes.")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Endpoint")
        } footer: {
            Text("Remote endpoints must use https. Loopback addresses may use http.")
        }
    }

    private var keySection: some View {
        Section {
            SecureField("API key", text: $store.apiKey, prompt: Text("Paste API key"))
            HStack {
                Button("Save Key") {
                    if store.saveKey(store.apiKey) {
                        keyError = nil
                        savedNotice = false
                    } else {
                        keyError = "Could not save the key to the Keychain."
                    }
                }
                Spacer()
                Text(keyStatusText)
                    .font(.caption)
                    .foregroundStyle(keyStatusColor)
            }
        } header: {
            Text("API Key")
        } footer: {
            Text("Stored in your Keychain and sent only to the configured provider. Never written to preferences or logs.")
        }
    }

    private var saveSection: some View {
        Section {
            HStack {
                Button("Save") {
                    store.save()
                    keyError = nil
                    savedNotice = true
                }
                Spacer()
                if savedNotice {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
            }
        }
    }

    private var keyStatusText: String {
        if let keyError {
            return keyError
        }
        return store.hasKey ? "Saved in Keychain" : "No key saved"
    }

    private var keyStatusColor: Color {
        if keyError != nil {
            return DesignTokens.Palette.danger
        }
        return store.hasKey ? DesignTokens.Palette.success : DesignTokens.Palette.secondaryLabel
    }
}
