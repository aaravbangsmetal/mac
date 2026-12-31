import AppKit
import Combine
import SwiftUI

@MainActor
struct VoiceSettingsPane: View {
    @Bindable private var store: SettingsStore
    @State private var microphoneState: PermissionsCenter.PermissionState = .notDetermined
    @State private var speechState: PermissionsCenter.PermissionState = .notDetermined
    @State private var languageSupported = true
    @State private var isRequesting = false

    init(store: SettingsStore = .shared) {
        self.store = store
    }

    var body: some View {
        Form {
            Section {
                Toggle("Speak answers", isOn: $store.speakAnswers)
                    .toggleStyle(.switch)
                    .onChange(of: store.speakAnswers) { _, _ in
                        store.save()
                    }
                Text("Mac works silently. Turn this on to read the final reply aloud.")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Speech")
            }

            Section {
                LanguagePicker(language: $store.language)
                    .onChange(of: store.language) { _, newValue in
                        store.save()
                        languageSupported = VoiceController.isLanguageSupported(newValue)
                    }
                if !languageSupported {
                    Text("Speech recognition is not available for this language. Voice input falls back to English.")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Language")
            } footer: {
                Text("Used for spoken replies and voice input.")
            }

            Section {
                PermissionRow(
                    kind: .microphone,
                    state: microphoneState,
                    isBusy: isRequesting,
                    onRequest: { requestPermission(.microphone) },
                    onOpenSettings: { PermissionsCenter.openSettings(.microphone) }
                )
                PermissionRow(
                    kind: .speechRecognition,
                    state: speechState,
                    isBusy: isRequesting,
                    onRequest: { requestPermission(.speechRecognition) },
                    onOpenSettings: { PermissionsCenter.openSettings(.speechRecognition) }
                )
            } header: {
                Text("Voice Input")
            } footer: {
                Text("Voice input needs the microphone and speech recognition. You can change both in System Settings.")
            }

            Section {
                LabeledContent("Spoken replies") {
                    Text(store.speakAnswers ? "On" : "Off")
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                LabeledContent("Voice input") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(voiceStatusColor)
                            .frame(width: 8, height: 8)
                        Text(voiceStatusText)
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Voice input status: \(voiceStatusText)")
                }
            } header: {
                Text("Status")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            await refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                await refresh()
            }
        }
    }

    private func refresh() async {
        microphoneState = await PermissionsCenter.state(for: .microphone)
        speechState = await PermissionsCenter.state(for: .speechRecognition)
        languageSupported = VoiceController.isLanguageSupported(store.language)
    }

    private func requestPermission(_ kind: PermissionsCenter.PermissionKind) {
        isRequesting = true
        Task {
            _ = await PermissionsCenter.request(kind)
            await refresh()
            isRequesting = false
        }
    }

    private var voiceStatusText: String {
        switch (microphoneState, speechState) {
        case (.granted, .granted):
            "Ready for voice input"
        case (.denied, _), (_, .denied), (.unavailable, _), (_, .unavailable):
            "Permission needed"
        default:
            "Not set up yet"
        }
    }

    private var voiceStatusColor: Color {
        switch (microphoneState, speechState) {
        case (.granted, .granted):
            DesignTokens.Palette.success
        case (.denied, _), (_, .denied), (.unavailable, _), (_, .unavailable):
            DesignTokens.Palette.danger
        default:
            DesignTokens.Palette.warning
        }
    }
}
