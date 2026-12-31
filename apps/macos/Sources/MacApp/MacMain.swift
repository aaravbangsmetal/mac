import AppKit
import Foundation
import MacKit

@main
struct MacMain {
    /// Keeps the app delegate alive for the whole process lifetime.
    @MainActor private static var retainedDelegate: AppDelegate?

    @MainActor
    static func main() async {
        // Browser native-messaging launches talk over stdio only. Handle them
        // before NSApplication starts so no windows, menus or activation policy
        // exist and the single-instance guard never runs.
        if NativeMessagingHost.isNativeMessagingInvocation(CommandLine.arguments) {
            let handler = BrowserBridgeService.shared.makeHostHandler()
            await NativeMessagingHost.run(handler: handler)
            exit(0)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.run()
    }
}
