import Foundation
import MacKit

@main
struct MacAppTestMain {
    static func main() async {
        await MainActor.run {
            SettingsChecks.register()
            ToolsChecks.register()
            PerceptionChecks.register()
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
        }
        let code = await CheckRunner.shared.runAll()
        exit(code)
    }
}
