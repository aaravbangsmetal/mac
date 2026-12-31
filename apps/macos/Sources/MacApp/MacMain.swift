import AppKit

@main
struct MacMain {
    /// Keeps the app delegate alive for the whole process lifetime.
    @MainActor private static var retainedDelegate: AppDelegate?

    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.run()
    }
}
