import SwiftUI

@MainActor
struct BrainsSettingsPane: View {
    @Bindable private var store: SettingsStore
    @State private var keyErrorKey: L10nKey?
    @State private var savedNotice = false

    init(store: SettingsStore = .shared) {
        self.store = store
    }

    private var selectedProvider: SettingsStore.Provider {
        SettingsStore.Provider(rawValue: store.provider) ?? .openai
    }

    var body: some View {
        @Bindable var l10n = L10n.shared

        Form {
            Section {
                Picker(l10n.t(.settingsProvider), selection: $store.provider) {
                    ForEach(SettingsStore.Provider.allCases) { provider in
                        Text(l10n.t(provider.titleKey)).tag(provider.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: store.provider) { oldValue, newValue in
                    store.providerDidChange(from: oldValue, to: newValue)
                    keyErrorKey = nil
                    savedNotice = false
                }
            } header: {
                Text(l10n.t(.settingsProvider))
            } footer: {
                Text(l10n.t(.settingsProviderFooter))
            }

            if selectedProvider == .mock {
                Section {
                    Label(l10n.t(.settingsMockRoute), systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                } footer: {
                    Text(l10n.t(.settingsMockRouteFooter))
                }
            } else {
                endpointSection(l10n)
                keySection(l10n)
            }

            saveSection(l10n)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }

    @ViewBuilder
    private func endpointSection(_ l10n: L10n) -> some View {
        Section {
            TextField(
                l10n.t(.settingsBaseURL),
                text: $store.baseURL,
                prompt: Text(SettingsStore.defaultBaseURL(for: store.provider))
            )
            TextField(
                l10n.t(.settingsModel),
                text: $store.model,
                prompt: Text(selectedProvider.modelPlaceholder)
            )
            if selectedProvider == .openai {
                Text(l10n.t(.settingsLocalServerNote))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(l10n.t(.settingsEndpoint))
        } footer: {
            Text(l10n.t(.settingsEndpointFooter))
        }
    }

    private func keySection(_ l10n: L10n) -> some View {
        Section {
            SecureField(
                l10n.t(.settingsAPIKey),
                text: $store.apiKey,
                prompt: Text(l10n.t(.settingsAPIKeyPrompt))
            )
            HStack {
                Button(l10n.t(.settingsSaveKey)) {
                    if store.saveKey(store.apiKey) {
                        keyErrorKey = nil
                        savedNotice = false
                    } else {
                        keyErrorKey = .settingsKeySaveFailed
                    }
                }
                Spacer()
                Text(keyStatusText(l10n))
                    .font(.caption)
                    .foregroundStyle(keyStatusColor)
            }
        } header: {
            Text(l10n.t(.settingsAPIKey))
        } footer: {
            Text(l10n.t(.settingsKeyFooter))
        }
    }

    private func saveSection(_ l10n: L10n) -> some View {
        Section {
            HStack {
                Button(l10n.t(.actionSave)) {
                    store.save()
                    keyErrorKey = nil
                    savedNotice = true
                }
                Spacer()
                if savedNotice {
                    Label(l10n.t(.settingsSaved), systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
            }
        }
    }

    private func keyStatusText(_ l10n: L10n) -> String {
        if let keyErrorKey {
            return l10n.t(keyErrorKey)
        }
        return l10n.t(store.hasKey ? .settingsKeySaved : .settingsNoKey)
    }

    private var keyStatusColor: Color {
        if keyErrorKey != nil {
            return DesignTokens.Palette.danger
        }
        return store.hasKey ? DesignTokens.Palette.success : DesignTokens.Palette.secondaryLabel
    }
}
