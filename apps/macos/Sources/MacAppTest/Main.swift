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
            LocalizationChecks.register()
            UpdatesChecks.register()
            ShellChecks.register()
            MemoryChecks.register()
            LocalSpeechChecks.register()
            VoiceFlowChecks.register()
            ScreenMemoryChecks.register()
            BrowserBridgeChecks.register()
            AppWiringChecks.register()
            FinishChecks.register()
        }
        let code = await CheckRunner.shared.runAll()
        exit(code)
    }
}
