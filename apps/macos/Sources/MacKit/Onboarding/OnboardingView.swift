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
    @State private var keyError: String?
    @State private var savedNotice = false

    init(store: SettingsStore = .shared, onFinish: @escaping () -> Void) {
        self.store = store
        self.onFinish = onFinish
    }

    var body: some View {
        VStack(spacing: 0) {
            progressDots
                .padding(.top, DesignTokens.Spacing.lg)
                .padding(.bottom, DesignTokens.Spacing.sm)

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.horizontal, DesignTokens.Spacing.xl)
                .padding(.vertical, DesignTokens.Spacing.md)

            Divider()

            footer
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

    private var progressDots: some View {
        HStack(spacing: 6) {
            ForEach(Step.allCases) { item in
                Capsule()
                    .fill(item.rawValue <= step.rawValue ? DesignTokens.Palette.accent : DesignTokens.Palette.tertiaryLabel.opacity(0.35))
                    .frame(width: item == step ? 18 : 6, height: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count)")
    }

    private var footer: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            if step != .welcome {
                Button("Back") {
                    goBack()
                }
            }
            Spacer()
            Text("Step \(step.rawValue + 1) of \(Step.allCases.count)")
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .monospacedDigit()
            Spacer()
            Button(primaryButtonTitle) {
                advance()
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private var primaryButtonTitle: String {
        switch step {
        case .welcome: "Continue"
        case .permissions: "Continue"
        case .brain: "Continue"
        case .done: "Start using Mac"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome:
            welcomeStep
        case .permissions:
            ScrollView {
                permissionsStep
            }
        case .brain:
            ScrollView {
                brainStep
            }
        case .done:
            doneStep
        }
    }

    // MARK: Step 1 — Welcome

    private var welcomeStep: some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            Spacer(minLength: 0)
            SymbolTile(systemName: "sparkles", tint: .blue, size: 72)
            VStack(spacing: DesignTokens.Spacing.sm) {
                Text("Mac")
                    .font(DesignTokens.Typography.title.weight(.semibold))
                Text("A quiet assistant that uses your Mac for you.")
                    .font(.title3)
                    .multilineTextAlignment(.center)
                Text("Ask once. Mac reads the screen, clicks, types and opens apps — then gets out of the way. It works silently unless you ask it to speak.")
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

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Let Mac use your Mac")
                    .font(.title2.weight(.semibold))
                Text("Mac needs these to see the screen and hear you. You can grant them now or later in Settings › Permissions.")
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
                Text("Not required to continue — you can grant each permission later.")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                Spacer()
                Button {
                    Task {
                        await refreshPermissions()
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, DesignTokens.Spacing.sm)
    }

    // MARK: Step 3 — Brain

    private var brainStep: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Choose a brain")
                    .font(.title2.weight(.semibold))
                Text("Mac sends your request to this provider. Keys stay in your Keychain. Pick Mock to try Mac with no account or network.")
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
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

                if SettingsStore.Provider(rawValue: store.provider) == .mock {
                    Label("Local test route — no key or network needed", systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                } else {
                    TextField(
                        "Base URL",
                        text: $store.baseURL,
                        prompt: Text(SettingsStore.defaultBaseURL(for: store.provider))
                    )
                    TextField(
                        "Model",
                        text: $store.model,
                        prompt: Text(SettingsStore.Provider(rawValue: store.provider)?.modelPlaceholder ?? "Model id")
                    )
                    SecureField("API key", text: $store.apiKey, prompt: Text("Paste API key"))
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Button("Save Key") {
                            if store.saveKey(store.apiKey) {
                                keyError = nil
                                savedNotice = false
                            } else {
                                keyError = "Could not save the key to the Keychain."
                            }
                        }
                        Text(keyStatusText)
                            .font(.caption)
                            .foregroundStyle(keyStatusColor)
                        Spacer()
                        if savedNotice {
                            Label("Saved", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                        }
                        Button("Save") {
                            store.save()
                            keyError = nil
                            savedNotice = true
                        }
                    }
                    Text("Stored in your Keychain and sent only to the configured provider.")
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

    private var doneStep: some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            Spacer(minLength: 0)
            SymbolTile(systemName: "checkmark", tint: .green, size: 72)
            VStack(spacing: DesignTokens.Spacing.sm) {
                Text("Mac is ready")
                    .font(DesignTokens.Typography.title.weight(.semibold))
                Text("Press ⌃⌥Space to start or stop a session.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                Text("You can change the provider, voice and permissions any time in Settings.")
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

    private func goBack() {
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        step = previous
        keyError = nil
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
