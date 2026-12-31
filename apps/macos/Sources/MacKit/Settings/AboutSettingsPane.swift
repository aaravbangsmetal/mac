import Foundation
import SwiftUI

@MainActor
struct AboutSettingsPane: View {
    private static let repositoryURLString = "https://github.com/aaravbangsmetal/mac"
    private static let licenseURLString = "https://github.com/aaravbangsmetal/mac/blob/main/LICENSE"

    var body: some View {
        Form {
            Section {
                HStack(spacing: DesignTokens.Spacing.lg) {
                    SymbolTile(systemName: "sparkles", tint: .blue, size: 56)
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Text("Mac")
                            .font(DesignTokens.Typography.title2.weight(.semibold))
                        Text("Version \(appVersion)")
                            .font(.callout)
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    }
                }
                .padding(.vertical, DesignTokens.Spacing.xs)
                Text("A quiet, native assistant that uses your Mac for you.")
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Privacy") {
                Label("API keys live in the Keychain and are sent only to the provider you choose.", systemImage: "key")
                Label("Screen contents, speech and replies are never logged.", systemImage: "eye.slash")
                Label("The engine never touches your screen, microphone or keyboard.", systemImage: "lock.shield")
            }

            Section("Links") {
                if let repositoryURL = URL(string: Self.repositoryURLString) {
                    Link("GitHub repository", destination: repositoryURL)
                }
                if let licenseURL = URL(string: Self.licenseURLString) {
                    Link("MIT License", destination: licenseURL)
                }
            }

            Section {
                Text("Open source under the MIT License.")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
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
