import Foundation

/// Clamp rules for the `wait` tool, kept pure so they can be tested without
/// sleeping or touching the screen.
public enum WaitLimits {
    public static let maxInitialMs = 10_000
    public static let defaultPollMs = 3_000
    public static let maxPollMs = 15_000
    public static let pollIntervalMs = 200

    public static func clampInitialMs(_ ms: Double) -> Int {
        guard ms.isFinite else { return 0 }
        return Int(min(max(ms, 0), Double(maxInitialMs)).rounded())
    }

    public static func clampTimeoutMs(_ ms: Double?) -> Int {
        guard let ms, ms.isFinite else { return defaultPollMs }
        return Int(min(max(ms, 0), Double(maxPollMs)).rounded())
    }

    public static func totalWaited(initialMs: Int, pollMs: Int) -> Int {
        max(0, initialMs) + max(0, pollMs)
    }
}

/// Sleeps, then optionally polls screen text until `expect_text` shows up.
@MainActor
public enum WaitTool {
    public static func run(
        args: ToolArguments,
        textProvider: @escaping @MainActor () async -> String
    ) async -> ToolResult {
        do {
            let requestedMs = try args.requiredNumber("ms")
            let expectText: String?
            if args.has("expect_text") {
                guard let value = args.string("expect_text") else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'expect_text' must be a string.")
                }
                expectText = value.isEmpty ? nil : value
            } else {
                expectText = nil
            }
            let timeoutMs: Int
            if args.has("timeout_ms") {
                guard let value = args.number("timeout_ms") else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'timeout_ms' must be a number.")
                }
                timeoutMs = WaitLimits.clampTimeoutMs(value)
            } else {
                timeoutMs = WaitLimits.clampTimeoutMs(nil)
            }

            let initialMs = WaitLimits.clampInitialMs(requestedMs)
            var waited = 0
            if initialMs > 0 {
                waited += await sleep(ms: initialMs)
            }

            guard let expectText else {
                return ToolResults.success(["waited_ms": waited])
            }

            var matched = false
            var polled = 0
            while true {
                let text = await textProvider()
                if text.range(of: expectText, options: [.caseInsensitive]) != nil {
                    matched = true
                    break
                }
                if polled >= timeoutMs { break }
                let step = min(WaitLimits.pollIntervalMs, timeoutMs - polled)
                let slept = await sleep(ms: step)
                waited += slept
                polled += step
                if slept < step { break }
            }
            return ToolResults.success(["waited_ms": waited, "matched": matched])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The wait failed.")
        }
    }

    private static func sleep(ms: Int) async -> Int {
        guard ms > 0 else { return 0 }
        do {
            try await Task.sleep(for: .milliseconds(ms))
            return ms
        } catch {
            return 0
        }
    }
}
