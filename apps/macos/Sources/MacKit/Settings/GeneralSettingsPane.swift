import ServiceManagement
import SwiftUI

@MainActor
struct GeneralSettingsPane: View {
    @Bindable private var store: SettingsStore
    @AppStorage(SettingsDefaultsKey.showNotchWhenIdle) private var showNotchWhenIdle = true

    @State private var launchAtLogin = false
    @State private var loginUpdateFailed = false
    @State private var isChangingLoginItem = false
    @State private var browserHandlers: [BrowserHandler] = []

    init(store: SettingsStore = .shared) {
        self.store = store
    }

    var body: some View {
        @Bindable var l10n = L10n.shared
        @Bindable var activity = ToolTraceRecorder.shared

        Form {
            Section(l10n.t(.settingsTabGeneral)) {
                Toggle(l10n.t(.settingsShowNotch), isOn: $showNotchWhenIdle)
                    .toggleStyle(.switch)
                Toggle(l10n.t(.settingsStartAtLogin), isOn: loginBinding)
                    .toggleStyle(.switch)
                    .disabled(isChangingLoginItem)
                if let loginStatusKey {
                    Text(l10n.t(loginStatusKey))
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                if loginUpdateFailed {
                    Text(l10n.t(.settingsLoginUpdateFailed))
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.danger)
                }
            }

            Section(l10n.t(.settingsLanguage)) {
                Picker(l10n.t(.settingsInterfaceLanguage), selection: interfaceLanguageBinding) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                .pickerStyle(.menu)

                LanguagePicker(language: replyLanguageBinding, title: l10n.t(.settingsReplyLanguage))
            }

            Section {
                Picker(l10n.t(.settingsPreferredBrowser), selection: preferredBrowserBinding) {
                    Text(l10n.t(.settingsPreferredBrowserSystem)).tag("")
                    ForEach(browserHandlers) { handler in
                        Text(handler.name).tag(handler.identifier)
                    }
                }
                .pickerStyle(.menu)
                Text(l10n.t(.settingsPreferredBrowserNote))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(l10n.t(.settingsBrowsing))
            }

            Section(l10n.t(.settingsShortcut)) {
                LabeledContent(l10n.t(.settingsSessionShortcut)) {
                    Text(l10n.t(.settingsSessionShortcutKeys))
                        .font(.body.monospaced())
                }
            }

            Section(l10n.t(.settingsToolActivity)) {
                Toggle(isOn: $activity.isEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n.t(.settingsRecordToolActivity))
                        Text(l10n.t(.settingsToolActivityRetention))
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    }
                }
                .toggleStyle(.switch)

                ForEach(activity.recentActivity()) { entry in
                    LabeledContent {
                        Text(entry.date, style: .time)
                    } label: {
                        Text(entry.text)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            refreshLoginItem()
            browserHandlers = BrowserCatalog.available()
            L10n.shared.adoptLanguageIfUnset(fromReplyLanguage: store.language)
        }
    }

    private var preferredBrowserBinding: Binding<String> {
        Binding(
            get: {
                let stored = BrowserCatalog.normalize(store.preferredBrowser)
                guard !stored.isEmpty,
                      browserHandlers.contains(where: { $0.identifier == stored })
                else {
                    return ""
                }
                return stored
            },
            set: { newValue in
                store.preferredBrowser = newValue
                store.save()
            }
        )
    }

    private var interfaceLanguageBinding: Binding<AppLanguage> {
        Binding(
            get: { L10n.shared.language },
            set: { newValue in
                let matched = AppLanguage.matching(localeIdentifier: newValue.rawValue)
                L10n.shared.setLanguage(matched)
                store.language = matched.rawValue
                store.save()
            }
        )
    }

    private var replyLanguageBinding: Binding<String> {
        Binding(
            get: { store.language },
            set: { newValue in
                store.language = newValue
                L10n.shared.setLanguage(AppLanguage.matching(localeIdentifier: newValue))
                store.save()
            }
        )
    }

    private var loginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin },
            set: { newValue in
                setLaunchAtLogin(newValue)
            }
        )
    }

    private var loginStatusKey: L10nKey? {
        switch SMAppService.mainApp.status {
        case .enabled:
            .settingsLoginEnabled
        case .requiresApproval:
            .settingsLoginNeedsApproval
        case .notRegistered:
            .settingsLoginDisabled
        case .notFound:
            .settingsLoginUnavailable
        @unknown default:
            nil
        }
    }

    private func refreshLoginItem() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        isChangingLoginItem = true
        defer {
            isChangingLoginItem = false
            refreshLoginItem()
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginUpdateFailed = false
        } catch {
            loginUpdateFailed = true
        }
    }
}
