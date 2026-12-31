import AppKit
import Combine
import SwiftUI

@MainActor
struct OnboardingView: View {
    enum Step: Int, CaseIterable, Identifiable {
        case welcome
        case permissions
        case brain
        case done

        var id: Int { rawValue }
    }

    @Bindable private var store: SettingsStore
    private let onFinish: () -> Void

    @State private var step: Step = .welcome
    @State private var permissionStates: [PermissionsCenter.PermissionKind: PermissionsCenter.PermissionState] = [:]
    @State private var requestingKind: PermissionsCenter.PermissionKind?
    @State private var keyErrorKey: L10nKey?
    @State private var savedNotice = false

    init(store: SettingsStore = .shared, onFinish: @escaping () -> Void) {
        self.store = store
        self.onFinish = onFinish
    }

    var body: some View {
        @Bindable var l10n = L10n.shared

        VStack(spacing: 0) {
            progressDots(l10n)
                .padding(.top, DesignTokens.Spacing.lg)
                .padding(.bottom, DesignTokens.Spacing.sm)

            content(l10n)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.horizontal, DesignTokens.Spacing.xl)
                .padding(.vertical, DesignTokens.Spacing.md)

            Divider()

            footer(l10n)
                .padding(.horizontal, DesignTokens.Spacing.xl)
                .padding(.vertical, DesignTokens.Spacing.md)
        }
        .frame(minWidth: 520, minHeight: 420)
        .task(id: step) {
            if step == .permissions {
                await refreshPermissions()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if step == .permissions {
                Task {
                    await refreshPermissions()
                }
            }
        }
    }

    // MARK: Chrome

    private func progressDots(_ l10n: L10n) -> some View {
        HStack(spacing: 6) {
            ForEach(Step.allCases) { item in
                Capsule()
                    .fill(item.rawValue <= step.rawValue ? DesignTokens.Palette.accent : DesignTokens.Palette.tertiaryLabel.opacity(0.35))
                    .frame(width: item == step ? 18 : 6, height: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l10n.t(.onboardingStepOf, step.rawValue + 1, Step.allCases.count))
    }

    private func footer(_ l10n: L10n) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            if step != .welcome {
                Button(l10n.t(.actionBack)) {
                    goBack()
                }
            }
            Spacer()
            Text(l10n.t(.onboardingStepOf, step.rawValue + 1, Step.allCases.count))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .monospacedDigit()
            Spacer()
            Button(primaryButtonTitle(l10n)) {
                advance()
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private func primaryButtonTitle(_ l10n: L10n) -> String {
        switch step {
        case .welcome, .permissions, .brain: l10n.t(.actionContinue)
        case .done: l10n.t(.onboardingStart)
        }
    }

    @ViewBuilder
    private func content(_ l10n: L10n) -> some View {
        switch step {
        case .welcome:
            welcomeStep(l10n)
        case .permissions:
            ScrollView {
                permissionsStep(l10n)
            }
        case .brain:
            ScrollView {
                brainStep(l10n)
            }
        case .done:
            doneStep(l10n)
        }
    }

    // MARK: Step 1 — Welcome

    private func welcomeStep(_ l10n: L10n) -> some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            Spacer(minLength: 0)
            SymbolTile(systemName: "sparkles", tint: .blue, size: 72)
            VStack(spacing: DesignTokens.Spacing.sm) {
                Text(l10n.t(.appName))
                    .font(DesignTokens.Typography.title.weight(.semibold))
                Text(l10n.t(.appTagline))
                    .font(.title3)
                    .multilineTextAlignment(.center)
                Text(l10n.t(.onboardingWelcomeDetail))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Step 2 — Permissions

    private func permissionsStep(_ l10n: L10n) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(l10n.t(.onboardingPermissionsHeading))
                    .font(.title2.weight(.semibold))
                Text(l10n.t(.onboardingPermissionsBody))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                ForEach(PermissionsCenter.PermissionKind.allCases) { kind in
                    PermissionRow(
                        kind: kind,
                        state: permissionStates[kind] ?? .notDetermined,
                        isBusy: requestingKind == kind,
                        onRequest: { requestPermission(kind) },
                        onOpenSettings: { PermissionsCenter.openSettings(kind) }
                    )
                }
            }
            .padding(DesignTokens.Spacing.lg)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(DesignTokens.Palette.separator, lineWidth: 0.5)
            }

            HStack {
                Text(l10n.t(.onboardingPermissionsOptional))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                Spacer()
                Button {
                    Task {
                        await refreshPermissions()
                    }
                } label: {
                    Label(l10n.t(.actionRefresh), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, DesignTokens.Spacing.sm)
    }

    // MARK: Step 3 — Brain

    private func brainStep(_ l10n: L10n) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(l10n.t(.onboardingBrainTitle))
                    .font(.title2.weight(.semibold))
                Text(l10n.t(.onboardingBrainBody))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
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

                if SettingsStore.Provider(rawValue: store.provider) == .mock {
                    Label(l10n.t(.settingsMockRoute), systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                } else {
                    TextField(
                        l10n.t(.settingsBaseURL),
                        text: $store.baseURL,
                        prompt: Text(SettingsStore.defaultBaseURL(for: store.provider))
                    )
                    TextField(
                        l10n.t(.settingsModel),
                        text: $store.model,
                        prompt: Text(SettingsStore.Provider(rawValue: store.provider)?.modelPlaceholder ?? "")
                    )
                    SecureField(
                        l10n.t(.settingsAPIKey),
                        text: $store.apiKey,
                        prompt: Text(l10n.t(.settingsAPIKeyPrompt))
                    )
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Button(l10n.t(.settingsSaveKey)) {
                            if store.saveKey(store.apiKey) {
                                keyErrorKey = nil
                                savedNotice = false
                            } else {
                                keyErrorKey = .settingsKeySaveFailed
                            }
                        }
                        Text(keyStatusText(l10n))
                            .font(.caption)
                            .foregroundStyle(keyStatusColor)
                        Spacer()
                        if savedNotice {
                            Label(l10n.t(.settingsSaved), systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                        }
                        Button(l10n.t(.actionSave)) {
                            store.save()
                            keyErrorKey = nil
                            savedNotice = true
                        }
                    }
                    Text(l10n.t(.settingsKeyFooter))
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
            }
            .padding(DesignTokens.Spacing.lg)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(DesignTokens.Palette.separator, lineWidth: 0.5)
            }
        }
        .padding(.vertical, DesignTokens.Spacing.sm)
    }

    // MARK: Step 4 — Done

    private func doneStep(_ l10n: L10n) -> some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            Spacer(minLength: 0)
            SymbolTile(systemName: "checkmark", tint: .green, size: 72)
            VStack(spacing: DesignTokens.Spacing.sm) {
                Text(l10n.t(.onboardingReadyTitle))
                    .font(DesignTokens.Typography.title.weight(.semibold))
                Text(l10n.t(.onboardingReadyBody))
                    .font(.callout)
                    .multilineTextAlignment(.center)
                Text(l10n.t(.onboardingReadySettings))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Actions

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

    private func goBack() {
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        step = previous
        keyErrorKey = nil
        savedNotice = false
    }

    private func advance() {
        switch step {
        case .welcome:
            step = .permissions
        case .permissions:
            step = .brain
        case .brain:
            store.save()
            step = .done
        case .done:
            onFinish()
        }
    }

    private func refreshPermissions() async {
        var updated: [PermissionsCenter.PermissionKind: PermissionsCenter.PermissionState] = [:]
        for kind in PermissionsCenter.PermissionKind.allCases {
            updated[kind] = await PermissionsCenter.state(for: kind)
        }
        permissionStates = updated
    }

    private func requestPermission(_ kind: PermissionsCenter.PermissionKind) {
        requestingKind = kind
        Task {
            _ = await PermissionsCenter.request(kind)
            await refreshPermissions()
            requestingKind = nil
        }
    }
}
