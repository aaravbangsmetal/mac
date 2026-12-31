import SwiftUI

/// Settings for opt-in local screen memory. Settings only edits the stored
/// preference; capturing and recall are triggered by the rest of the app.
@MainActor
struct MemorySettingsPane: View {
    @State private var settings = ScreenMemorySettings()
    @State private var isLoaded = false
    @State private var isBusy = false
    @State private var errorKey: L10nKey?
    @State private var isConfirmingForget = false

    var body: some View {
        @Bindable var l10n = L10n.shared

        Form {
            Section {
                Toggle(l10n.t(.memoryRememberText), isOn: enabledBinding)
                    .toggleStyle(.switch)
                    .disabled(!isLoaded || isBusy)
                Picker(l10n.t(.memoryKeepFor), selection: retentionBinding) {
                    ForEach(ScreenMemoryRetentionInterval.allCases) { option in
                        Text(l10n.t(option.titleKey)).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .disabled(!isLoaded || isBusy)
                LabeledContent(l10n.t(.memoryStatus)) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(settings.enabled ? DesignTokens.Palette.success : DesignTokens.Palette.tertiaryLabel)
                            .frame(width: 8, height: 8)
                        Text(l10n.t(settings.enabled ? .memoryStatusEnabled : .memoryStatusDisabled))
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    }
                    .accessibilityElement(children: .combine)
                }
                if let errorKey {
                    Text(l10n.t(errorKey))
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(l10n.t(.memoryScreenTitle))
            } footer: {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text(l10n.t(.memoryScreenDescription))
                    Text(l10n.t(.memoryMaxEntriesNote, settings.maxEntries))
                }
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                HStack {
                    Button(l10n.t(.memoryForgetEverything), role: .destructive) {
                        isConfirmingForget = true
                    }
                    .disabled(!isLoaded || isBusy || !settings.enabled)
                    Spacer()
                }
            } footer: {
                Text(l10n.t(.memoryForgetFooter))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            await reload()
        }
        .alert(l10n.t(.memoryForgetAlertTitle), isPresented: $isConfirmingForget) {
            Button(l10n.t(.memoryForgetConfirm), role: .destructive) {
                Task { await forgetAll() }
            }
            Button(l10n.t(.actionCancel), role: .cancel) {}
        } message: {
            Text(l10n.t(.memoryForgetAlertMessage))
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { settings.enabled },
            set: { newValue in
                settings.enabled = newValue
                Task { await setEnabled(newValue) }
            }
        )
    }

    private var retentionBinding: Binding<ScreenMemoryRetentionInterval> {
        Binding(
            get: { ScreenMemoryRetentionInterval.matching(minutes: settings.retentionMinutes) },
            set: { option in
                settings.retentionMinutes = option.minutes
                Task { await setRetention(option.minutes) }
            }
        )
    }

    private func reload() async {
        let current = await ScreenMemoryManager.shared.settings
        settings = current
        isLoaded = true
    }

    private func setEnabled(_ enabled: Bool) async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await ScreenMemoryManager.shared.setEnabled(enabled)
            errorKey = nil
        } catch {
            errorKey = .memoryUpdateFailed
        }
        await reload()
    }

    private func setRetention(_ minutes: Int) async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await ScreenMemoryManager.shared.setRetentionMinutes(minutes)
            errorKey = nil
        } catch {
            errorKey = .memoryRetentionFailed
        }
        await reload()
    }

    private func forgetAll() async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await ScreenMemoryManager.shared.clear()
            errorKey = nil
        } catch {
            errorKey = .memoryForgetFailed
        }
        await reload()
    }
}
