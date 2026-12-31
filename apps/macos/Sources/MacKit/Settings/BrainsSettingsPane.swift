import SwiftUI

@MainActor
struct BrainsSettingsPane: View {
    @Bindable private var store: SettingsStore
    @State private var keyErrorKey: L10nKey?
    @State private var savedNotice = false
    @State private var probeResult: ProviderProbeResult?
    @State private var isTesting = false
    @State private var cliProbe: CLIProbeResult?
    @State private var isProbingCLI = false
    @State private var cliTestKey: L10nKey?

    init(store: SettingsStore = .shared) {
        self.store = store
    }

    private var selectedProvider: SettingsStore.Provider {
        SettingsStore.Provider(rawValue: store.provider) ?? .openai
    }

    private var cliProbeTaskID: String {
        "\(store.provider)|\(store.cliCommand)"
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
                    probeResult = nil
                    cliProbe = nil
                    cliTestKey = nil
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
            } else if selectedProvider.isCLI {
                cliConfigurationSection(l10n)
                cliStatusSection(l10n)
                modelSection(l10n, showsLocalNote: false)
                capabilitiesSection(l10n)
                fallbackSection(l10n)
                testConnectionSection(l10n)
            } else {
                endpointSection(l10n)
                keySection(l10n)
                routeStatusSection(l10n)
                capabilitiesSection(l10n)
                fallbackSection(l10n)
                testConnectionSection(l10n)
            }

            saveSection(l10n)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task(id: cliProbeTaskID) {
            await refreshCLIProbe(refresh: false)
        }
    }

    // MARK: API sections

    @ViewBuilder
    private func endpointSection(_ l10n: L10n) -> some View {
        Section {
            TextField(
                l10n.t(.settingsBaseURL),
                text: $store.baseURL,
                prompt: Text(selectedProvider.defaultBaseURL)
            )
            TextField(
                l10n.t(.settingsModel),
                text: $store.model,
                prompt: Text(selectedProvider.modelPlaceholder)
            )
            modelSuggestionsView(l10n)
            if selectedProvider == .openai || selectedProvider == .grok {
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

    // MARK: CLI sections

    @ViewBuilder
    private func cliConfigurationSection(_ l10n: L10n) -> some View {
        Section {
            TextField(
                l10n.t(.settingsCLICommand),
                text: $store.cliCommand,
                prompt: Text(selectedProvider.cliCommand)
            )
            if selectedProvider.verification == .genericUnverified {
                Picker(l10n.t(.settingsCLIProtocol), selection: $store.cliProtocol) {
                    Text(l10n.t(.settingsCLIProtocolDefault)).tag("")
                    Text("ACP").tag("acp")
                    Text("stream-json").tag("stream-json")
                    Text("app-server").tag("app-server")
                }
                .pickerStyle(.menu)
            } else {
                LabeledContent(l10n.t(.settingsCLIProtocol)) {
                    Text(selectedProvider.cliProtocol)
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
            }
        } header: {
            Text(l10n.t(.settingsCLIStatus))
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t(.settingsCLICommandHint))
                if selectedProvider.verification == .genericUnverified {
                    Text(l10n.t(.settingsCLIProtocolHint))
                    Text(l10n.t(.settingsRouteUnverified))
                }
            }
            .font(.caption)
            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func cliStatusSection(_ l10n: L10n) -> some View {
        Section {
            if isProbingCLI && cliProbe == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(l10n.t(.settingsTestingConnection))
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
            } else if let probe = cliProbe {
                LabeledContent(l10n.t(.settingsCLIExecutable)) {
                    Text(probe.installed ? l10n.t(.settingsCLIInstalled) : l10n.t(.settingsCLINotInstalled))
                        .foregroundStyle(probe.installed ? DesignTokens.Palette.success : DesignTokens.Palette.danger)
                }
                if let version = probe.version {
                    LabeledContent(l10n.t(.settingsCLIVersion)) {
                        Text(version).foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    }
                }
                LabeledContent(l10n.t(.settingsCLISignIn)) {
                    Text(signInText(probe.signIn, l10n))
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                if !probe.installed {
                    Text(l10n.t(.settingsCLINotInstalledHint))
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(l10n.t(.settingsProviderFooter))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
        } header: {
            Text(l10n.t(.settingsCLIStatus))
        }
    }

    private func modelSection(_ l10n: L10n, showsLocalNote: Bool) -> some View {
        Section {
            TextField(
                l10n.t(.settingsModel),
                text: $store.model,
                prompt: Text(selectedProvider.modelPlaceholder)
            )
            modelSuggestionsView(l10n)
            if showsLocalNote {
                Text(l10n.t(.settingsCLIModelNote))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
        } header: {
            Text(l10n.t(.settingsModel))
        } footer: {
            Text(l10n.t(.settingsCLIModelNote))
        }
    }

    // MARK: Shared sections

    private func routeStatusSection(_ l10n: L10n) -> some View {
        Group {
            if let key = routeReasonKey() {
                Section {
                    Label(l10n.t(key), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DesignTokens.Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text(l10n.t(.settingsRouteStatus))
                }
            }
        }
    }

    private func capabilitiesSection(_ l10n: L10n) -> some View {
        let capabilities = selectedProvider.capabilities
        return Section {
            LabeledContent(l10n.t(.settingsCapabilityImages)) {
                Text(l10n.t(capabilities.images ? .settingsCapabilityYes : .settingsCapabilityNo))
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            LabeledContent(l10n.t(.settingsCapabilityTools)) {
                Text(l10n.t(capabilities.tools ? .settingsCapabilityYes : .settingsCapabilityNo))
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            LabeledContent(l10n.t(.settingsCapabilityDesktop)) {
                Text(l10n.t(capabilities.desktopTools == .full ? .settingsCapabilityDesktopFull : .settingsCapabilityDesktopTextOnly))
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
        } header: {
            Text(l10n.t(.settingsCapabilities))
        }
    }

    @ViewBuilder
    private func fallbackSection(_ l10n: L10n) -> some View {
        Section {
            Picker(l10n.t(.settingsFallbackProvider), selection: $store.fallbackProvider) {
                Text(l10n.t(.settingsFallbackNone)).tag("")
                ForEach(SettingsStore.Provider.allCases.filter { $0 != .mock }) { provider in
                    Text(l10n.t(provider.titleKey)).tag(provider.rawValue)
                }
            }
            .pickerStyle(.menu)
            if !store.fallbackProvider.isEmpty {
                let fallback = SettingsStore.Provider(rawValue: store.fallbackProvider)
                TextField(
                    l10n.t(.settingsFallbackModel),
                    text: $store.fallbackModel,
                    prompt: Text(fallback?.modelPlaceholder ?? "")
                )
            }
        } header: {
            Text(l10n.t(.settingsFallbackSection))
        } footer: {
            Text(l10n.t(.settingsFallbackFooter))
        }
    }

    @ViewBuilder
    private func testConnectionSection(_ l10n: L10n) -> some View {
        Section {
            HStack {
                Button(l10n.t(.settingsTestConnection)) {
                    Task { await runTestConnection() }
                }
                .disabled(isTesting || isProbingCLI)
                Spacer()
                if isTesting {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(l10n.t(.settingsTestingConnection))
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    }
                }
            }
            if let result = probeResult {
                Text(probeText(result, l10n))
                    .font(.caption)
                    .foregroundStyle(probeColor(result.outcome))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let cliTestKey {
                Text(l10n.t(cliTestKey))
                    .font(.caption)
                    .foregroundStyle(cliTestKey == .settingsTestCLIInstalled ? DesignTokens.Palette.success : DesignTokens.Palette.danger)
            }
        } header: {
            Text(l10n.t(.settingsCapabilities))
                .hidden()
        }
    }

    private func modelSuggestionsView(_ l10n: L10n) -> some View {
        let suggestions = store.modelSuggestions(for: store.provider)
        return Group {
            if !suggestions.isEmpty {
                Menu {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button(suggestion) {
                            store.model = suggestion
                        }
                    }
                } label: {
                    Label(l10n.t(.settingsModelSuggestions), systemImage: "clock.arrow.circlepath")
                }
                .menuStyle(.borderlessButton)
            }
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

    // MARK: Actions and presentation

    private func refreshCLIProbe(refresh: Bool) async {
        guard selectedProvider.isCLI else {
            cliProbe = nil
            return
        }
        let routeID = selectedProvider.rawValue
        let command = store.cliCommand
        if !refresh, let cached = CLIProbeCache.shared.cached(routeID: routeID, command: command) {
            cliProbe = cached
            return
        }
        isProbingCLI = true
        let result = await CLIProbeCache.shared.probe(routeID: routeID, command: command, refresh: refresh)
        // Ignore a late result if the selection changed while probing.
        guard store.provider == routeID else { return }
        cliProbe = result
        isProbingCLI = false
    }

    private func runTestConnection() async {
        guard selectedProvider.isCLI else {
            guard selectedProvider != .mock else {
                probeResult = ProviderProbeResult(outcome: .mockReady)
                return
            }
            isTesting = true
            probeResult = nil
            let providerID = store.provider
            let result = await ProviderProbe.testConnection(
                provider: selectedProvider,
                baseURL: store.baseURL,
                model: store.model,
                apiKey: store.apiKey
            )
            guard store.provider == providerID else {
                isTesting = false
                return
            }
            if case .ok = result.outcome, !result.models.isEmpty {
                store.setDiscoveredModels(result.models, for: providerID)
            }
            probeResult = result
            isTesting = false
            return
        }
        isProbingCLI = true
        probeResult = nil
        let routeID = selectedProvider.rawValue
        let result = await CLIProbeCache.shared.probe(routeID: routeID, command: store.cliCommand, refresh: true)
        guard store.provider == routeID else {
            isProbingCLI = false
            return
        }
        cliProbe = result
        cliTestKey = result.installed ? .settingsTestCLIInstalled : .settingsTestCLINotInstalled
        isProbingCLI = false
    }

    private func routeReasonKey() -> L10nKey? {
        guard selectedProvider.needsKey else { return nil }
        if !ProviderURLValidator.validate(store.baseURL) { return .settingsRouteReasonInvalidURL }
        if store.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .settingsRouteReasonMissingKey }
        if store.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .settingsRouteReasonMissingModel }
        return nil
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

    private func signInText(_ status: CLISignInStatus, _ l10n: L10n) -> String {
        switch status {
        case .unknown:
            return l10n.t(.settingsCLISignInUnknown)
        case .signedIn(let label):
            if let label, !label.isEmpty {
                return l10n.t(.settingsCLISignedIn) + " — " + label
            }
            return l10n.t(.settingsCLISignedIn)
        case .signedOut:
            return l10n.t(.settingsCLISignedOut)
        }
    }

    private func probeText(_ result: ProviderProbeResult, _ l10n: L10n) -> String {
        switch result.outcome {
        case .ok(let count):
            if selectedProvider.isCLI { return l10n.t(.settingsTestCLIInstalled) }
            if count > 0 {
                return l10n.t(.settingsTestOKModels, count)
            }
            return l10n.t(.settingsTestOKNoModels)
        case .mockReady:
            return l10n.t(.settingsTestMock)
        case .missingKey:
            return l10n.t(.settingsTestMissingKey)
        case .missingModel:
            return l10n.t(.settingsTestMissingModel)
        case .invalidURL:
            return l10n.t(.settingsTestInvalidURL)
        case .unauthorized:
            return l10n.t(.settingsTestUnauthorized)
        case .rateLimited:
            return l10n.t(.settingsTestRateLimited)
        case .badRequest:
            return l10n.t(.settingsTestBadRequest)
        case .serverError:
            return l10n.t(.settingsTestServerError)
        case .unreachable:
            return l10n.t(.settingsTestUnreachable)
        case .timeout:
            return l10n.t(.settingsTestTimeout)
        }
    }

    private func probeColor(_ outcome: ProviderProbeOutcome) -> Color {
        switch outcome {
        case .ok, .mockReady:
            return DesignTokens.Palette.success
        case .missingKey, .missingModel, .invalidURL:
            return DesignTokens.Palette.danger
        default:
            return DesignTokens.Palette.secondaryLabel
        }
    }
}
