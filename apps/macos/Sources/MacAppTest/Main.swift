import Foundation
import MacKit

@main
struct MacAppTestMain {
    static func main() async {
        await MainActor.run {
            SettingsChecks.register()
            ProviderChecks.register()
            ToolsChecks.register()
            PerceptionChecks.register()
            NativeExecutionChecks.register()
            DiscoveryChecks.register()
            PreferenceChecks.register()
            OverlayInteractionChecks.register()
            LocalizationChecks.register()
            UpdatesChecks.register()
            ShellChecks.register()
            MemoryChecks.register()
            LocalSpeechChecks.register()
            SpeechBackendChecks.register()
            VoiceFlowChecks.register()
            VoiceListeningChecks.register()
            ScreenMemoryChecks.register()
            BrowserBridgeChecks.register()
            AppWiringChecks.register()
            FinishChecks.register()
            ScenarioChecks.register()
        }
        let code = await CheckRunner.shared.runAll()
        exit(code)
    }
}
