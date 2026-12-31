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
}

struct PermissionStatusBadge: View {
    let state: PermissionsCenter.PermissionState

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(state.statusColor)
                .frame(width: 8, height: 8)
            Text(state.title)
                .font(.callout)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Permission status: \(state.title)")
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
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            SymbolTile(systemName: kind.systemImage, tint: kind.tint, size: 26)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(kind.title)
                    .font(.body.weight(.medium))
                Text(kind.summary)
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DesignTokens.Spacing.sm)
            VStack(alignment: .trailing, spacing: DesignTokens.Spacing.sm) {
                PermissionStatusBadge(state: state)
                actionControl
            }
        }
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    @ViewBuilder
    private var actionControl: some View {
        switch state {
        case .notDetermined:
            HStack(spacing: DesignTokens.Spacing.sm) {
                Button("Open Settings…") {
                    onOpenSettings()
                }
                .buttonStyle(.link)

                Button("Allow…") {
                    onRequest()
                }
                .disabled(isBusy)
            }
        case .granted, .denied, .unavailable:
            Button("Open Settings…") {
                onOpenSettings()
            }
        }
    }
}
