import SwiftUI

/// Browser Bridge setup and configured MCP servers. The bridge section
/// validates the extension ID and installs or removes native messaging host
/// manifests. The MCP section lists servers from mcp.json and loads tools on
/// request; every tool call still asks for approval.
@MainActor
struct ConnectionsSettingsPane: View {
    @State private var extensionID = ""
    @State private var installedCount = 0
    @State private var isBusy = false
    @State private var noticeKey: L10nKey?
    @State private var noticeIsError = false
<<<<<<< HEAD
    @State private var mcpServers: [MCPServerSummary] = []
    @State private var mcpConfigError = false
    @State private var mcpTools: [String: [MCPTool]] = [:]
    @State private var mcpToolErrors: [String: L10nKey] = [:]
    @State private var mcpLoadingServer: String?
=======
    @State private var connectionStatus: BrowserConnectionStatus?
    @State private var isRefreshingStatus = false
>>>>>>> ec212301547464dd30fa769be07d7fac479fb625

    var body: some View {
        @Bindable var l10n = L10n.shared

        Form {
            Section {
                TextField(
                    l10n.t(.connectionsExtensionID),
                    text: $extensionID,
                    prompt: Text(l10n.t(.connectionsExtensionIDPrompt))
                )
                Text(l10n.t(validationKey))
                    .font(.caption)
                    .foregroundStyle(validationColor)
                    .fixedSize(horizontal: false, vertical: true)

                LabeledContent(l10n.t(.connectionsStatus)) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(installedCount > 0 ? DesignTokens.Palette.success : DesignTokens.Palette.tertiaryLabel)
                            .frame(width: 8, height: 8)
                        Text(installedCount > 0
                            ? l10n.t(.connectionsInstalledCount, installedCount)
                            : l10n.t(.connectionsNotInstalled))
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    }
                    .accessibilityElement(children: .combine)
                }

                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button(l10n.t(.connectionsInstall)) {
                        installBridge()
                    }
                    .disabled(isBusy || validationKey != .connectionsExtensionIDValid)
                    Button(l10n.t(.connectionsRemove)) {
                        removeBridge()
                    }
                    .disabled(isBusy || installedCount == 0)
                }

                if let noticeKey {
                    Text(l10n.t(noticeKey))
                        .font(.caption)
                        .foregroundStyle(noticeIsError ? DesignTokens.Palette.danger : DesignTokens.Palette.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(l10n.t(.connectionsBrowserSection))
            } footer: {
                Text(l10n.t(.connectionsBrowserDescription))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                LabeledContent(l10n.t(.connectionsHostProcess)) {
                    statusValue(
                        l10n.t(connectionStatus?.hostRunning == true ? .connectionsRunning : .connectionsNotRunning),
                        ok: connectionStatus?.hostRunning == true
                    )
                }
                LabeledContent(l10n.t(.connectionsExtension)) {
                    statusValue(
                        l10n.t(connectionStatus?.connected == true ? .connectionsConnected : .connectionsNotConnected),
                        ok: connectionStatus?.connected == true
                    )
                }
                LabeledContent(l10n.t(.connectionsActivePage)) {
                    statusValue(
                        l10n.t(connectionStatus?.activePage == true
                            ? .connectionsActivePageAvailable
                            : .connectionsActivePageUnavailable),
                        ok: connectionStatus?.activePage == true
                    )
                }
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button(l10n.t(.actionRefresh)) {
                        Task { await refreshStatus() }
                    }
                    .disabled(isRefreshingStatus)
                    if isRefreshingStatus || connectionStatus == nil {
                        Text(l10n.t(.connectionsChecking))
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    } else if let version = connectionStatus?.version, !version.isEmpty {
                        Text(version)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(DesignTokens.Palette.tertiaryLabel)
                    }
                }
            } header: {
                Text(l10n.t(.connectionsConnectionSection))
            }

            Section {
                Text(l10n.t(.connectionsLoadUnpacked))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(l10n.t(.connectionsUnpackedSection))
            }

            mcpSection(l10n)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            refreshManifests()
<<<<<<< HEAD
            reloadMCP()
        }
    }

    // MARK: - MCP

    @ViewBuilder
    private func mcpSection(_ l10n: L10n) -> some View {
        let registry = MCPStatusRegistry.shared
        Section {
            if mcpConfigError {
                Text(l10n.t(.connectionsMCPConfigError))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if mcpServers.isEmpty {
                Text(l10n.t(.connectionsMCPEmpty))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(mcpServers, id: \.name) { server in
                    mcpServerRow(l10n, server: server, status: registry.status(for: server.name))
                }
            }
        } header: {
            Text(l10n.t(.connectionsMCPSection))
        } footer: {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(l10n.t(.connectionsMCPDescription))
                Text(l10n.t(.connectionsMCPApprovalNote))
            }
            .font(.caption)
            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func mcpServerRow(_ l10n: L10n, server: MCPServerSummary, status: MCPServerRecordStatus) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(server.name)
                    .font(.body.weight(.medium))
                if server.disabled {
                    Text(l10n.t(.connectionsMCPDisabled))
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.warning)
                }
                Spacer()
                Text(l10n.t(.connectionsMCPTimeoutMs, server.timeoutMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            Text(server.commandName)
                .font(.caption.monospaced())
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            if !server.environmentKeys.isEmpty {
                Text(l10n.t(.connectionsMCPEnvKeys, server.environmentKeys.joined(separator: ", ")))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor(status.lastCall))
                    .frame(width: 8, height: 8)
                Text(l10n.t(statusKey(status.lastCall)))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            .accessibilityElement(children: .combine)

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button(l10n.t(.connectionsMCPLoadTools)) {
                    loadTools(server)
                }
                .controlSize(.small)
                .disabled(server.disabled || mcpLoadingServer == server.name)
                if mcpLoadingServer == server.name {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
            }
            if let tools = mcpTools[server.name] {
                if tools.isEmpty {
                    Text(l10n.t(.connectionsMCPNoTools))
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                } else {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        ForEach(tools, id: \.name) { tool in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tool.name)
                                    .font(.caption.weight(.semibold))
                                let description = MCPDiscovery.clean(tool.description, limit: MCPDiscovery.maxDescriptionLength)
                                if !description.isEmpty {
                                    Text(description)
                                        .font(.caption)
                                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    .padding(.leading, DesignTokens.Spacing.sm)
                }
            }
            if let errorKey = mcpToolErrors[server.name] {
                Text(l10n.t(errorKey))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private func statusKey(_ outcome: MCPLastCall) -> L10nKey {
        switch outcome {
        case .never: .connectionsMCPStatusNever
        case .ok: .connectionsMCPStatusOK
        case .failed: .connectionsMCPStatusFailed
        case .timeout: .connectionsMCPStatusTimeout
        case .cancelled: .connectionsMCPStatusCancelled
        }
    }

    private func statusColor(_ outcome: MCPLastCall) -> Color {
        switch outcome {
        case .never: DesignTokens.Palette.tertiaryLabel
        case .ok: DesignTokens.Palette.success
        case .timeout: DesignTokens.Palette.warning
        case .failed, .cancelled: DesignTokens.Palette.danger
        }
    }

    private func reloadMCP() {
        do {
            let configuration = try MCPConfiguration.load()
            mcpConfigError = false
            mcpServers = MCPDiscovery.summaries(
                configuration: configuration,
                statuses: MCPStatusRegistry.shared.all()
            )
        } catch {
            mcpConfigError = true
            mcpServers = []
        }
    }

    private func loadTools(_ server: MCPServerSummary) {
        guard mcpLoadingServer == nil else { return }
        mcpLoadingServer = server.name
        mcpToolErrors[server.name] = nil
        Task { @MainActor in
            do {
                let configuration = try MCPConfiguration.load()
                guard let config = configuration.server(named: server.name) else {
                    mcpToolErrors[server.name] = .connectionsMCPToolsFailed
                    mcpLoadingServer = nil
                    return
                }
                let tools = try await MCPDiscovery.listTools(server: config)
                mcpTools[server.name] = tools
            } catch is MCPConfigurationError {
                mcpToolErrors[server.name] = .connectionsMCPConfigError
            } catch let error as MCPError {
                mcpToolErrors[server.name] = error == .timeout
                    ? .connectionsMCPToolsTimeout
                    : .connectionsMCPToolsFailed
            } catch {
                mcpToolErrors[server.name] = .connectionsMCPToolsFailed
            }
            mcpLoadingServer = nil
=======
            await refreshStatus()
>>>>>>> ec212301547464dd30fa769be07d7fac479fb625
        }
    }

    @ViewBuilder
    private func statusValue(_ text: String, ok: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(ok ? DesignTokens.Palette.success : DesignTokens.Palette.tertiaryLabel)
                .frame(width: 8, height: 8)
            Text(text)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
        }
        .accessibilityElement(children: .combine)
    }

    private func refreshStatus() async {
        isRefreshingStatus = true
        let registered = installedCount > 0
        connectionStatus = await BrowserBridgeService.shared.status(hostRegistered: registered)
        isRefreshingStatus = false
    }

    private var validationKey: L10nKey {
        switch BrowserBridgeSetup.validation(for: extensionID) {
        case .empty: .connectionsExtensionIDHint
        case .invalid: .connectionsExtensionIDInvalid
        case .valid: .connectionsExtensionIDValid
        }
    }

    private var validationColor: Color {
        switch BrowserBridgeSetup.validation(for: extensionID) {
        case .empty: DesignTokens.Palette.secondaryLabel
        case .invalid: DesignTokens.Palette.danger
        case .valid: DesignTokens.Palette.success
        }
    }

    private func refreshManifests() {
        installedCount = BrowserBridgeInstaller.installedManifests().count
    }

    private func installBridge() {
        guard let validID = BrowserBridgeSetup.validExtensionID(from: extensionID) else {
            noticeKey = .connectionsExtensionIDInvalid
            noticeIsError = true
            return
        }
        guard let executable = Bundle.main.executableURL else {
            noticeKey = .connectionsErrorExecutable
            noticeIsError = true
            return
        }
        isBusy = true
        defer {
            isBusy = false
            refreshManifests()
        }
        do {
            try BrowserBridgeInstaller.install(extensionID: validID, executable: executable)
            noticeKey = .connectionsInstalledSuccess
            noticeIsError = false
        } catch let error as BrowserBridgeInstallerError {
            noticeKey = Self.key(for: error)
            noticeIsError = true
        } catch {
            noticeKey = .connectionsErrorGeneric
            noticeIsError = true
        }
        Task { await refreshStatus() }
    }

    private func removeBridge() {
        isBusy = true
        defer {
            isBusy = false
            refreshManifests()
        }
        BrowserBridgeInstaller.uninstall()
        noticeKey = .connectionsRemovedSuccess
        noticeIsError = false
        Task { await refreshStatus() }
    }

    private static func key(for error: BrowserBridgeInstallerError) -> L10nKey {
        switch error {
        case .invalidExtensionID: .connectionsExtensionIDInvalid
        case .invalidExecutable: .connectionsErrorExecutable
        case .noHostDirectories: .connectionsErrorNoHostDirectories
        case .invalidDestination: .connectionsErrorDestination
        }
    }
}
