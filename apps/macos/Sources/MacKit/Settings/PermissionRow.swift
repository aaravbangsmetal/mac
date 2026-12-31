import SwiftUI

extension PermissionsCenter.PermissionState {
    var statusColor: Color {
        switch self {
        case .granted: DesignTokens.Palette.success
        case .denied: DesignTokens.Palette.danger
        case .notDetermined: DesignTokens.Palette.warning
        case .unavailable: DesignTokens.Palette.tertiaryLabel
        }
    }

    var titleKey: L10nKey {
        switch self {
        case .granted: .permissionGranted
        case .denied: .permissionDenied
        case .notDetermined: .permissionNotGranted
        case .unavailable: .permissionUnavailable
        }
    }
}

extension PermissionsCenter.PermissionKind {
    var tint: Color {
        switch self {
        case .accessibility: .blue
        case .screenRecording: .purple
        case .microphone: .orange
        case .speechRecognition: .teal
        }
    }

    var titleKey: L10nKey {
        switch self {
        case .accessibility: .permissionAccessibility
        case .screenRecording: .permissionScreenRecording
        case .microphone: .permissionMicrophone
        case .speechRecognition: .permissionSpeechRecognition
        }
    }

    var summaryKey: L10nKey {
        switch self {
        case .accessibility: .permissionAccessibilitySummary
        case .screenRecording: .permissionScreenRecordingSummary
        case .microphone: .permissionMicrophoneSummary
        case .speechRecognition: .permissionSpeechRecognitionSummary
        }
    }
}

struct PermissionStatusBadge: View {
    let state: PermissionsCenter.PermissionState

    var body: some View {
        let l10n = L10n.shared
        let title = l10n.t(state.titleKey)
        HStack(spacing: 6) {
            Circle()
                .fill(state.statusColor)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.callout)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(l10n.t(.permissionStatusAccessibility, title))
    }
}

/// One permission in Settings › Permissions, Voice and Onboarding: icon,
/// explanation, live status and a request or open-Settings action.
@MainActor
struct PermissionRow: View {
    let kind: PermissionsCenter.PermissionKind
    let state: PermissionsCenter.PermissionState
    var isBusy: Bool = false
    let onRequest: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        let l10n = L10n.shared
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            SymbolTile(systemName: kind.systemImage, tint: kind.tint, size: 26)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(l10n.t(kind.titleKey))
                    .font(.body.weight(.medium))
                Text(l10n.t(kind.summaryKey))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DesignTokens.Spacing.sm)
            VStack(alignment: .trailing, spacing: DesignTokens.Spacing.sm) {
                PermissionStatusBadge(state: state)
                actionControl(l10n)
            }
        }
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    @ViewBuilder
    private func actionControl(_ l10n: L10n) -> some View {
        switch state {
        case .notDetermined:
            HStack(spacing: DesignTokens.Spacing.sm) {
                Button(l10n.t(.actionOpenSettings)) {
                    onOpenSettings()
                }
                .buttonStyle(.link)

                Button(l10n.t(.actionAllow)) {
                    onRequest()
                }
                .disabled(isBusy)
            }
        case .granted, .denied, .unavailable:
            Button(l10n.t(.actionOpenSettings)) {
                onOpenSettings()
            }
        }
    }
}
