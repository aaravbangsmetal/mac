import ServiceManagement
import SwiftUI

@MainActor
struct GeneralSettingsPane: View {
    @Bindable private var store: SettingsStore
    @AppStorage(SettingsDefaultsKey.showNotchWhenIdle) private var showNotchWhenIdle = true

    @State private var launchAtLogin = false
    @State private var launchError: String?
    @State private var isChangingLoginItem = false

    init(store: SettingsStore = .shared) {
        self.store = store
    }

    var body: some View {
        Form {
            Section {
                Toggle("Show notch while idle", isOn: $showNotchWhenIdle)
                    .toggleStyle(.switch)
                Toggle("Start at login", isOn: loginBinding)
                    .toggleStyle(.switch)
                    .disabled(isChangingLoginItem)
                if let statusText = loginStatusText {
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                if let launchError {
                    Text(launchError)
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.danger)
                }
            } header: {
                Text("General")
            } footer: {
                Text("The notch stays out of the way while Mac is idle.")
            }

            Section("Language") {
                LanguagePicker(language: $store.language)
                    .onChange(of: store.language) { _, _ in
                        store.save()
                    }
                Text("Mac replies in this language.")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }

            Section("Shortcut") {
                LabeledContent("Start or stop a session") {
                    Text("⌃⌥Space")
                        .font(.body.monospaced())
                }
                Text("Press ⌃⌥Space to start or stop a session")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            refreshLoginItem()
        }
    }

    private var loginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin },
            set: { newValue in
                setLaunchAtLogin(newValue)
            }
        )
    }

    private var loginStatusText: String? {
        switch SMAppService.mainApp.status {
        case .enabled:
            "Mac opens at login."
        case .requiresApproval:
            "Allow Mac in System Settings › General › Login Items."
        case .notRegistered:
            "Mac does not open at login."
        case .notFound:
            "Login item is unavailable for this build."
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
            launchError = nil
        } catch {
            launchError = "Could not update the login item. You can change it in System Settings › General › Login Items."
        }
    }
}
