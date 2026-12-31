import AppKit
import Darwin
import Dispatch
import Foundation
import MacKit

@main
struct MacMain {
    /// Keeps the app delegate alive for the whole process lifetime.
    @MainActor private static var retainedDelegate: AppDelegate?
    /// Keeps the socket transport alive for the whole process lifetime.
    @MainActor private static var retainedTransport: BrowserSocketTransport?

    @MainActor
    static func main() async {
        // Browser native-messaging launches talk to the extension over stdio
        // and expose the app socket. Handle them before NSApplication starts
        // so no windows, menus or activation policy exist and the
        // single-instance guard never runs.
        if NativeMessagingHost.isNativeMessagingInvocation(CommandLine.arguments) {
            signal(SIGPIPE, SIG_IGN)
            let relay = BrowserHostRelay()
            let signalQueue = DispatchQueue(label: "io.github.aaravbangsmetal.mac.bridge.signals")
            var signalSources: [DispatchSourceSignal] = []
            for sig in [SIGTERM, SIGINT] {
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
                source.setEventHandler {
                    relay.stop()
                }
                source.resume()
                signalSources.append(source)
            }
            await relay.runAsync()
            withExtendedLifetime(signalSources) {}
            exit(0)
        }

        // The main app reaches the browser-launched host relay through the
        // user-only Unix socket. Without a running host the transport reports
        // bridge unavailability on each browser tool call.
        let transport = BrowserSocketTransport()
        retainedTransport = transport
        BrowserBridgeService.shared.configure(transport: transport.transport)

        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.run()
    }
}
