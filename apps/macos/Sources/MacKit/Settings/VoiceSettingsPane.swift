import AppKit
import Combine
import SwiftUI

@MainActor
struct VoiceSettingsPane: View {
    @Bindable private var store: SettingsStore
    private let speechInstaller: SpeechModelInstaller

    @State private var microphoneState: PermissionsCenter.PermissionState = .notDetermined
    @State private var speechState: PermissionsCenter.PermissionState = .notDetermined
    @State private var languageSupported = true
    @State private var isRequesting = false

    @State private var installedPacks: [SpeechModelPack] = []
    @State private var totalSpeechBytes: Int64 = 0
    @State private var manifestURLText = ""
    @State private var manifestPacks: [SpeechModelPack] = []
    @State private var selectedPackID: String?
    @State private var isFetchingManifest = false
    @State private var isInstallingPack = false
    @State private var installProgress = 0.0
    @State private var speechNoticeKey: L10nKey?
    @State private var speechNoticeIsError = false

    @AppStorage(VoicePreferenceKey.requireWakePhrase) private var requireWakePhrase = false
    @AppStorage(VoicePreferenceKey.ignoreSideConversation) private var ignoreSideConversation = false
    @AppStorage(VoicePreferenceKey.inputDeviceUID) private var inputDeviceUID = ""
    @AppStorage(VoicePreferenceKey.actionFeedback) private var actionFeedback = false
    @AppStorage(VoicePreferenceKey.speechEngine) private var speechEnginePreference = SpeechBackendPreference.automatic.rawValue
    @AppStorage(VoicePreferenceKey.speakerFilter) private var speakerFilterEnabled = false
    @State private var inputDevices: [AudioInputDevices.Device] = []
    @State private var backendStatus = SpeechBackendStatus()
    @State private var enroller = VoiceProfileEnroller()

    init(store: SettingsStore = .shared) {
        self.store = store
        self.speechInstaller = SpeechModelInstaller()
    }

    var body: some View {
        @Bindable var l10n = L10n.shared

        Form {
            Section {
                Toggle(l10n.t(.settingsSpeakAnswers), isOn: $store.speakAnswers)
                    .toggleStyle(.switch)
                    .onChange(of: store.speakAnswers) { _, _ in
                        store.save()
                    }
                Text(l10n.t(.settingsSpeakAnswersDescription))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(l10n.t(.voiceActionFeedback), isOn: $actionFeedback)
                    .toggleStyle(.switch)
                Text(l10n.t(.voiceActionFeedbackNote))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(l10n.t(.voiceSectionSpeech))
            }

            Section {
                LanguagePicker(language: languageBinding, title: l10n.t(.settingsReplyLanguage))
                if !languageSupported {
                    Text(l10n.t(.voiceLanguageUnsupported))
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(l10n.t(.settingsLanguage))
            } footer: {
                Text(l10n.t(.voiceLanguageFooter))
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
                Text(l10n.t(.voiceSectionInput))
            } footer: {
                Text(l10n.t(.voiceInputFooter))
            }

            Section {
                LabeledContent(l10n.t(.voiceSpokenReplies)) {
                    Text(l10n.t(store.speakAnswers ? .settingsStatusOn : .settingsStatusOff))
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                LabeledContent(l10n.t(.voiceInput)) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(voiceStatusColor)
                            .frame(width: 8, height: 8)
                        Text(voiceStatusText(l10n))
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(l10n.t(.voiceStatusAccessibility, voiceStatusText(l10n)))
                }
            } header: {
                Text(l10n.t(.voiceSectionStatus))
            }

            listeningSection(l10n)
            speechEngineSection(l10n)
            speechPacksSection(l10n)
            speechInstallSection(l10n)
            speakerFilterSection(l10n)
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
        .onChange(of: requireWakePhrase) { _, _ in
            VoiceController.shared.preferencesDidChange()
        }
        .onChange(of: ignoreSideConversation) { _, _ in
            VoiceController.shared.preferencesDidChange()
        }
        .onChange(of: inputDeviceUID) { _, _ in
            VoiceController.shared.preferencesDidChange()
        }
        .onChange(of: speechEnginePreference) { _, _ in
            refreshBackendStatus()
        }
    }

    // MARK: Listening, speech engine, packs and speaker filter

    private func listeningSection(_ l10n: L10n) -> some View {
        let voice = VoiceController.shared
        let knownUIDs = Set(inputDevices.map(\.uid))
        let extraDevice = !inputDeviceUID.isEmpty && !knownUIDs.contains(inputDeviceUID)
            ? AudioInputDevices.Device(uid: inputDeviceUID, name: inputDeviceUID, isDefault: false)
            : nil
        return Section {
            Toggle(l10n.t(.voiceRequireWakePhrase), isOn: $requireWakePhrase)
                .toggleStyle(.switch)
            Text(l10n.t(.voiceRequireWakePhraseNote))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(l10n.t(.voiceIgnoreSideConversation), isOn: $ignoreSideConversation)
                .toggleStyle(.switch)
            Text(l10n.t(.voiceIgnoreSideConversationNote))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
            Picker(l10n.t(.voiceMicrophone), selection: $inputDeviceUID) {
                Text(l10n.t(.voiceMicrophoneSystemDefault)).tag("")
                if let extraDevice {
                    Text(extraDevice.name).tag(extraDevice.uid)
                }
                ForEach(inputDevices) { device in
                    Text(deviceLabel(device, l10n: l10n)).tag(device.uid)
                }
            }
            .pickerStyle(.menu)
            if voice.audioDeviceFallback {
                Text(l10n.t(.voiceMicrophoneFallback))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(l10n.t(.voiceSectionListening))
        }
    }

    private func speechEngineSection(_ l10n: L10n) -> some View {
        let voice = VoiceController.shared
        let reason = (voice.isListening ? voice.lastBackendIssue : nil) ?? backendStatus.reason
        return Section {
            Picker(l10n.t(.voiceEngineLabel), selection: $speechEnginePreference) {
                Text(l10n.t(.voiceEngineAutomatic)).tag(SpeechBackendPreference.automatic.rawValue)
                Text(l10n.t(.voiceEngineAppleOnDevice)).tag(SpeechBackendPreference.appleOnDevice.rawValue)
                Text(l10n.t(.voiceEngineLocalPack)).tag(SpeechBackendPreference.modelPack.rawValue)
            }
            .pickerStyle(.menu)
            Text(l10n.t(.voiceEngineAutomaticNote))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
            LabeledContent(l10n.t(.voiceEngineStatusInstalled)) {
                Text("\(backendStatus.installedPackIDs.count)")
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            LabeledContent(l10n.t(.voiceEngineStatusCompatible)) {
                Text("\(backendStatus.compatiblePackIDs.count)")
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            LabeledContent(l10n.t(.voiceEngineStatusLoaded)) {
                Text(backendName(backendStatus.loadedBackend, l10n: l10n))
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            LabeledContent(l10n.t(.voiceEngineStatusActive)) {
                Text(backendName(voice.backendStatus.activeBackend ?? backendStatus.activeBackend, l10n: l10n))
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            if let reason {
                Text(l10n.t(reasonKey(reason)))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(l10n.t(.voiceSectionSpeechEngine))
        }
    }

    private func speakerFilterSection(_ l10n: L10n) -> some View {
        Section {
            Toggle(l10n.t(.voiceSpeakerFilterEnable), isOn: $speakerFilterEnabled)
                .toggleStyle(.switch)
            Text(l10n.t(.voiceSpeakerFilterNote))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: DesignTokens.Spacing.sm) {
                Button(l10n.t(enroller.isRecording ? .voiceSpeakerProfileRecording : .voiceSpeakerProfileRecord)) {
                    enroller.start()
                }
                .disabled(enroller.isRecording)
                if enroller.isRecording {
                    ProgressView(value: enroller.progress)
                        .frame(maxWidth: 140)
                }
                Button(l10n.t(.voiceSpeakerProfileForget), role: .destructive) {
                    enroller.forget()
                }
                .disabled(enroller.isRecording || !enroller.profileExists)
            }
            if enroller.savedProfile != nil {
                Text(l10n.t(.voiceSpeakerProfileSaved))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.success)
            } else if enroller.lastError != nil {
                Text(l10n.t(.voiceSpeakerProfileError))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.danger)
            } else if !enroller.profileExists {
                Text(l10n.t(.voiceSpeakerProfileNone))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            Text(l10n.t(.voiceSpeakerProfilePrivacy))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text(l10n.t(.voiceSectionSpeakerFilter))
        }
    }

    private func deviceLabel(_ device: AudioInputDevices.Device, l10n: L10n) -> String {
        device.isDefault ? "\(device.name) (\(l10n.t(.voiceMicrophoneSystemDefault)))" : device.name
    }

    private func backendName(_ kind: SpeechEngineKind?, l10n: L10n) -> String {
        switch kind {
        case .appleOnDevice, .appleNetwork:
            l10n.t(.voiceEngineAppleOnDevice)
        case .modelPack:
            l10n.t(.voiceEngineLocalPack)
        case nil:
            l10n.t(.voiceEngineStatusNone)
        }
    }

    private func reasonKey(_ reason: SpeechBackendReason) -> L10nKey {
        switch reason {
        case .appleOnDeviceUnavailable: .voiceEngineReasonAppleUnavailable
        case .noCompatiblePack: .voiceEngineReasonNoCompatiblePack
        case .packRuntimeMissing: .voiceEngineReasonPackRuntimeMissing
        case .packRuntimeNotExecutable: .voiceEngineReasonPackNotExecutable
        case .packUnsupportedProtocol, .packInvalidSampleRate: .voiceEngineReasonPackUnsupported
        case .unavailable: .voiceEngineReasonUnavailable
        }
    }

    private func speechPacksSection(_ l10n: L10n) -> some View {
        Section {
            if installedPacks.isEmpty {
                Text(l10n.t(.voiceNoPacksInstalled))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            } else {
                ForEach(installedPacks) { pack in
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pack.name)
                                .font(.body.weight(.medium))
                            Text(packDetail(pack, l10n: l10n))
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        Button(l10n.t(.actionRemove), role: .destructive) {
                            uninstall(pack)
                        }
                        .controlSize(.small)
                        .disabled(isInstallingPack)
                    }
                    .padding(.vertical, 2)
                }
                LabeledContent(l10n.t(.voiceDiskUsage)) {
                    Text(byteCountText(totalSpeechBytes))
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
            }
            Text(l10n.t(.voiceSpeechPacksNote))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text(l10n.t(.voiceSpeechModelPacks))
        }
    }

    private func speechInstallSection(_ l10n: L10n) -> some View {
        Section {
            TextField(
                l10n.t(.voiceManifestURL),
                text: $manifestURLText,
                prompt: Text("https://example.com/speech-packs.json")
            )
            HStack(spacing: DesignTokens.Spacing.sm) {
                Button(l10n.t(.voiceLoadManifest)) {
                    loadManifest()
                }
                .disabled(isFetchingManifest || isInstallingPack)
                if isFetchingManifest {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            if let speechNoticeKey {
                Text(l10n.t(speechNoticeKey))
                    .font(.caption)
                    .foregroundStyle(speechNoticeIsError ? DesignTokens.Palette.danger : DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !manifestPacks.isEmpty {
                Picker(l10n.t(.voicePackPicker), selection: $selectedPackID) {
                    ForEach(manifestPacks) { pack in
                        Text(packLabel(pack)).tag(Optional(pack.id))
                    }
                }
                .pickerStyle(.menu)
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button(l10n.t(.voiceInstallPack)) {
                        installSelectedPack()
                    }
                    .disabled(!canInstallSelectedPack)
                    if isInstallingPack {
                        ProgressView(value: installProgress)
                            .frame(maxWidth: 160)
                    }
                }
            }
        } header: {
            Text(l10n.t(.voiceInstallFromManifest))
        }
    }

    // MARK: Derived state

    private var languageBinding: Binding<String> {
        Binding(
            get: { store.language },
            set: { newValue in
                store.language = newValue
                L10n.shared.setLanguage(AppLanguage.matching(localeIdentifier: newValue))
                store.save()
                languageSupported = VoiceController.isLanguageSupported(newValue)
            }
        )
    }

    private var selectedPack: SpeechModelPack? {
        guard let selectedPackID else { return nil }
        return manifestPacks.first { $0.id == selectedPackID }
    }

    private var canInstallSelectedPack: Bool {
        guard !isInstallingPack, let pack = selectedPack else { return false }
        return !speechInstaller.isInstalled(id: pack.id)
    }

    private func packDetail(_ pack: SpeechModelPack, l10n: L10n) -> String {
        var parts = [l10n.t(.voicePackVersion, pack.version)]
        if let language = pack.language, !language.isEmpty {
            parts.append(language)
        }
        parts.append(byteCountText(pack.approxBytes))
        return parts.joined(separator: " · ")
    }

    private func packLabel(_ pack: SpeechModelPack) -> String {
        let size = byteCountText(pack.approxBytes)
        return "\(pack.name) (\(pack.version)) · \(size)"
    }

    private func byteCountText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: Actions

    private func refresh() async {
        microphoneState = await PermissionsCenter.state(for: .microphone)
        speechState = await PermissionsCenter.state(for: .speechRecognition)
        languageSupported = VoiceController.isLanguageSupported(store.language)
        inputDevices = AudioInputDevices.list()
        refreshSpeechPacks()
    }

    private func refreshSpeechPacks() {
        installedPacks = speechInstaller.installed()
        totalSpeechBytes = speechInstaller.totalBytesOnDisk()
        refreshBackendStatus()
    }

    private func refreshBackendStatus() {
        let language = store.language
        let localeID = VoiceController.recognizerLocale(for: language).identifier
        let appleAvailable = VoiceController.appleOnDeviceAvailable(language: language)
        let preference = SpeechBackendPreference(rawValue: speechEnginePreference) ?? .automatic
        let router = SpeechBackendRouter(
            installer: speechInstaller,
            preference: preference,
            locale: localeID,
            appleOnDeviceAvailable: appleAvailable
        )
        var status = router.status()
        status.activeBackend = VoiceController.shared.backendStatus.activeBackend
        backendStatus = status
    }

    private func requestPermission(_ kind: PermissionsCenter.PermissionKind) {
        isRequesting = true
        Task {
            _ = await PermissionsCenter.request(kind)
            await refresh()
            isRequesting = false
        }
    }

    private func loadManifest() {
        guard let url = SpeechManifestURLValidator.validate(manifestURLText) else {
            manifestPacks = []
            selectedPackID = nil
            speechNoticeKey = .voiceManifestURLInvalid
            speechNoticeIsError = true
            return
        }
        isFetchingManifest = true
        speechNoticeKey = nil
        manifestPacks = []
        selectedPackID = nil
        Task {
            do {
                let manifest = try await SpeechModelManifestLoader.load(from: url)
                manifestPacks = manifest.models
                selectedPackID = manifest.models.first?.id
                if manifest.models.isEmpty {
                    speechNoticeKey = .voiceManifestNoPacks
                    speechNoticeIsError = true
                } else {
                    speechNoticeKey = nil
                    speechNoticeIsError = false
                }
            } catch {
                manifestPacks = []
                selectedPackID = nil
                speechNoticeKey = .voiceManifestError
                speechNoticeIsError = true
            }
            isFetchingManifest = false
        }
    }

    private func installSelectedPack() {
        guard let pack = selectedPack else { return }
        isInstallingPack = true
        installProgress = 0
        speechNoticeKey = nil
        Task {
            do {
                try await speechInstaller.install(pack) { value in
                    installProgress = value
                }
                speechNoticeKey = .voicePackInstalled
                speechNoticeIsError = false
            } catch let error as SpeechModelError {
                speechNoticeKey = Self.speechErrorKey(error, installing: true)
                speechNoticeIsError = true
            } catch {
                speechNoticeKey = .voicePackErrorGeneric
                speechNoticeIsError = true
            }
            isInstallingPack = false
            refreshSpeechPacks()
        }
    }

    private func uninstall(_ pack: SpeechModelPack) {
        do {
            try speechInstaller.uninstall(id: pack.id)
            speechNoticeKey = nil
            speechNoticeIsError = false
        } catch let error as SpeechModelError {
            speechNoticeKey = Self.speechErrorKey(error, installing: false)
            speechNoticeIsError = true
        } catch {
            speechNoticeKey = .voicePackErrorUninstall
            speechNoticeIsError = true
        }
        refreshSpeechPacks()
    }

    private static func speechErrorKey(_ error: SpeechModelError, installing: Bool) -> L10nKey {
        switch error {
        case .invalidPack: .voicePackErrorInvalid
        case .alreadyInstalled: .voicePackErrorAlreadyInstalled
        case .downloadFailed: .voicePackErrorDownload
        case .checksumMismatch: .voicePackErrorChecksum
        case .insufficientSpace: .voicePackErrorSpace
        case .ioFailed: installing ? .voicePackErrorGeneric : .voicePackErrorUninstall
        case .notInstalled: .voicePackErrorUninstall
        }
    }

    private func voiceStatusText(_ l10n: L10n) -> String {
        switch (microphoneState, speechState) {
        case (.granted, .granted):
            l10n.t(.voiceStatusReady)
        case (.denied, _), (_, .denied), (.unavailable, _), (_, .unavailable):
            l10n.t(.voiceStatusPermissionNeeded)
        default:
            l10n.t(.voiceStatusNotSetup)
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
