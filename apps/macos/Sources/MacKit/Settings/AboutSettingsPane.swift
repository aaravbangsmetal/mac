import Foundation
import SwiftUI

@MainActor
struct AboutSettingsPane: View {
    private static let repositoryURLString = "https://github.com/aaravbangsmetal/mac"
    private static let licenseURLString = "https://github.com/aaravbangsmetal/mac/blob/main/LICENSE"

    var body: some View {
        @Bindable var l10n = L10n.shared
        @Bindable var updater = UpdaterController.shared

        Form {
            Section {
                HStack(spacing: DesignTokens.Spacing.lg) {
                    SymbolTile(systemName: "sparkles", tint: .blue, size: 56)
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Text(l10n.t(.appName))
                            .font(DesignTokens.Typography.title2.weight(.semibold))
                        Text(l10n.t(.aboutVersion, appVersion))
                            .font(.callout)
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    }
                }
                .padding(.vertical, DesignTokens.Spacing.xs)
                Text(l10n.t(.aboutTagline))
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(l10n.t(.aboutUpdates)) {
                LabeledContent(l10n.t(.aboutUpdatesCurrentVersion)) {
                    Text(appVersion)
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button(l10n.t(.menuCheckForUpdates)) {
                        updater.checkForUpdates()
                    }
                    .disabled(!UpdatePresentation.canCheck(feedURL: updater.feedURL))
                }
                if let status = UpdatePresentation.status(
                    feedURL: updater.feedURL,
                    lastCheckedAt: updater.lastCheckedAt,
                    lastError: updater.lastError,
                    availableUpdateVersion: updater.availableUpdateVersion,
                    lastCheckBlocked: updater.lastCheckBlocked
                ) {
                    Text(statusText(status, l10n: l10n))
                        .font(.caption)
                        .foregroundStyle(status.key == .aboutUpdatesError
                            ? DesignTokens.Palette.danger
                            : DesignTokens.Palette.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section(l10n.t(.aboutPrivacyTitle)) {
                Label(l10n.t(.aboutPrivacyKeys), systemImage: "key")
                Label(l10n.t(.aboutPrivacyNeverLogged), systemImage: "eye.slash")
                Label(l10n.t(.aboutPrivacyEngine), systemImage: "lock.shield")
            }

            Section(l10n.t(.aboutLinks)) {
                if let repositoryURL = URL(string: Self.repositoryURLString) {
                    Link(l10n.t(.aboutGitHub), destination: repositoryURL)
                }
                if let licenseURL = URL(string: Self.licenseURLString) {
                    Link(l10n.t(.aboutLicense), destination: licenseURL)
                }
            }

            Section {
                Text(l10n.t(.aboutLicenseNote))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }

    private func statusText(_ status: UpdatePresentation.Status, l10n: L10n) -> String {
        if let argument = status.argument {
            return l10n.t(status.key, argument)
        }
        return l10n.t(status.key)
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let shortVersion = (info?["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let buildVersion = (info?["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (shortVersion, buildVersion) {
        case let (short?, build?):
            if !short.isEmpty, !build.isEmpty, short != build {
                return "\(short) (\(build))"
            }
            if !short.isEmpty { return short }
            if !build.isEmpty { return build }
            return "0.1.0"
        case let (short?, _):
            return short.isEmpty ? "0.1.0" : short
        case let (_, build?):
            return build.isEmpty ? "0.1.0" : build
        default:
            return "0.1.0"
        }
    }
}
