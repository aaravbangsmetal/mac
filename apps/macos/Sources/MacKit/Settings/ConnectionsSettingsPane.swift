import SwiftUI

/// Browser Bridge setup: validates the extension ID and installs or removes
/// the native messaging host manifests in the folders the browser already has.
@MainActor
struct ConnectionsSettingsPane: View {
    @State private var extensionID = ""
    @State private var installedCount = 0
    @State private var isBusy = false
    @State private var noticeKey: L10nKey?
    @State private var noticeIsError = false
    @State private var connectionStatus: BrowserConnectionStatus?
    @State private var isRefreshingStatus = false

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
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            refreshManifests()
            await refreshStatus()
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
