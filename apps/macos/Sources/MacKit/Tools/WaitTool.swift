import CoreGraphics
import Foundation

/// Clamp rules for the `wait` tool, kept pure so they can be tested without
/// sleeping or touching the screen.
public enum WaitLimits {
    public static let maxInitialMs = 10_000
    public static let defaultPollMs = 3_000
    public static let maxPollMs = 15_000
    public static let pollIntervalMs = 200
    public static let defaultConditionPollMs = 200
    public static let minConditionPollMs = 50
    public static let maxConditionPollMs = 2_000
    public static let debounceMs = 60
    public static let minStableMs = 100
    public static let maxStableMs = 10_000

    public static func clampInitialMs(_ ms: Double) -> Int {
        guard ms.isFinite else { return 0 }
        return Int(min(max(ms, 0), Double(maxInitialMs)).rounded())
    }

    public static func clampTimeoutMs(_ ms: Double?) -> Int {
        guard let ms, ms.isFinite else { return defaultPollMs }
        return Int(min(max(ms, 0), Double(maxPollMs)).rounded())
    }

    public static func clampPollMs(_ ms: Double?) -> Int {
        guard let ms, ms.isFinite else { return defaultConditionPollMs }
        return Int(min(max(ms, Double(minConditionPollMs)), Double(maxConditionPollMs)).rounded())
    }

    public static func clampStableMs(_ ms: Double) -> Int {
        guard ms.isFinite else { return minStableMs }
        return Int(min(max(ms, Double(minStableMs)), Double(maxStableMs)).rounded())
    }

    public static func totalWaited(initialMs: Int, pollMs: Int) -> Int {
        max(0, initialMs) + max(0, pollMs)
    }
}

/// Focused element metadata for `expect_role` / `expect_title` / `expect_focus`.
public struct WaitFocusedObservation: Equatable, Sendable {
    public let role: String
    public let shortRole: String
    public let title: String
    public let identifier: String
    public let windowTitle: String
    public let pid: pid_t

    public init(
        role: String,
        shortRole: String,
        title: String,
        identifier: String,
        windowTitle: String,
        pid: pid_t
    ) {
        self.role = role
        self.shortRole = shortRole
        self.title = title
        self.identifier = identifier
        self.windowTitle = windowTitle
        self.pid = pid
    }
}

/// A window returned by the `new_window` probe.
public struct WaitWindow: Equatable, Sendable {
    public let id: Int
    public let app: String
    public let title: String

    public init(id: Int, app: String, title: String) {
        self.id = id
        self.app = app
        self.title = title
    }
}

public enum WaitStatus: String, Sendable, Equatable {
    case satisfied
    case timedOut = "timed_out"
    case targetChanged = "target_changed"
    case cancelled
    case unavailable
}

public enum WaitCondition: Equatable, Sendable {
    case fixed
    case textPresent(String)
    case textGone(String)
    case focused(role: String?, title: String?, focus: String?)
    case fieldState(target: String, expected: String?)
    case newWindow(title: String?, app: String?)
    case stableRegion(stableMs: Int, region: CGRect?)

    public var isTextCondition: Bool {
        switch self {
        case .textPresent, .textGone: return true
        default: return false
        }
    }

    public var requiresMatchedFlag: Bool {
        if case .fixed = self { return false }
        return true
    }
}

public struct WaitRequest: Equatable, Sendable {
    public let condition: WaitCondition
    public let initialMs: Int
    public let timeoutMs: Int
    public let pollMs: Int
    public let debounceMs: Int

    public init(
        condition: WaitCondition,
        initialMs: Int,
        timeoutMs: Int,
        pollMs: Int,
        debounceMs: Int = WaitLimits.debounceMs
    ) {
        self.condition = condition
        self.initialMs = initialMs
        self.timeoutMs = timeoutMs
        self.pollMs = pollMs
        self.debounceMs = debounceMs
    }
}

public struct WaitOutcome: Equatable, Sendable {
    public let status: WaitStatus
    public let waitedMs: Int
    public let matched: Bool?

    public init(status: WaitStatus, waitedMs: Int, matched: Bool?) {
        self.status = status
        self.waitedMs = waitedMs
        self.matched = matched
    }
}

/// Parses `wait` arguments into a bounded request. Exactly one condition is
/// selected, in a fixed priority order: text present, text gone, focused,
/// field state, new window, stable region. Without a condition `ms` is a
/// fixed delay.
public enum WaitParser {
    public static func parse(_ args: ToolArguments) throws -> WaitRequest {
        func number(_ key: String) throws -> Double? {
            guard args.has(key) else { return nil }
            guard let value = args.number(key) else {
                throw ToolFailure(ToolErrorCode.badArguments, "'\(key)' must be a number.")
            }
            return value
        }
        func string(_ key: String) throws -> String? {
            guard args.has(key) else { return nil }
            guard let value = args.string(key) else {
                throw ToolFailure(ToolErrorCode.badArguments, "'\(key)' must be a string.")
            }
            return value
        }
        func nonBlank(_ value: String?) -> String? {
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : value
        }

        let ms = try number("ms")
        let timeoutMsArg = try number("timeout_ms")
        let pollMsArg = try number("poll_ms")
        let expectText = nonBlank(try string("expect_text"))
        let goneText = nonBlank(try string("gone_text"))
        let expectRole = nonBlank(try string("expect_role"))
        let expectTitle = nonBlank(try string("expect_title"))
        let expectFocus = nonBlank(try string("expect_focus"))
        let field = nonBlank(try string("field"))
        let expectValue: String?
        if args.has("value") {
            guard let value = args.string("value") else {
                throw ToolFailure(ToolErrorCode.badArguments, "'value' must be a string.")
            }
            expectValue = value
        } else if args.has("expect_value") {
            guard let value = args.string("expect_value") else {
                throw ToolFailure(ToolErrorCode.badArguments, "'expect_value' must be a string.")
            }
            expectValue = value
        } else {
            expectValue = nil
        }
        let expectWindow = nonBlank(try string("expect_window"))
        let expectApp = nonBlank(try string("expect_app"))
        let stableMsArg = try number("stable_ms")

        var region: CGRect?
        if args.has("region") {
            guard let dictionary = args.dictionary("region") else {
                throw ToolFailure(ToolErrorCode.badArguments, "'region' must be an object with x, y, w and h.")
            }
            let regionArgs = ToolArguments(dictionary)
            guard let x = regionArgs.number("x"),
                  let y = regionArgs.number("y"),
                  let w = regionArgs.number("w"),
                  let h = regionArgs.number("h"),
                  w > 0, h > 0, w <= 20_000, h <= 20_000,
                  abs(x) <= 1_000_000, abs(y) <= 1_000_000 else {
                throw ToolFailure(ToolErrorCode.badArguments, "'region' needs positive x, y, w and h numbers.")
            }
            region = CGRect(x: x, y: y, width: w, height: h)
        }

        let condition: WaitCondition?
        if let expectText {
            condition = .textPresent(expectText)
        } else if let goneText {
            condition = .textGone(goneText)
        } else if expectRole != nil || expectTitle != nil || expectFocus != nil {
            condition = .focused(role: expectRole, title: expectTitle, focus: expectFocus)
        } else if let field {
            condition = .fieldState(target: field, expected: expectValue)
        } else if expectWindow != nil || expectApp != nil {
            condition = .newWindow(title: expectWindow, app: expectApp)
        } else if let stableMsArg {
            guard stableMsArg.isFinite, stableMsArg > 0 else {
                throw ToolFailure(ToolErrorCode.badArguments, "'stable_ms' must be a positive number.")
            }
            condition = .stableRegion(stableMs: WaitLimits.clampStableMs(stableMsArg), region: region)
        } else if region != nil {
            throw ToolFailure(ToolErrorCode.badArguments, "'region' requires 'stable_ms'.")
        } else if args.has("field") {
            throw ToolFailure(ToolErrorCode.badArguments, "'field' must be a non-empty target reference.")
        } else if ms != nil {
            condition = .fixed
        } else {
            condition = nil
        }

        guard let condition else {
            throw ToolFailure(
                ToolErrorCode.badArguments,
                "Provide 'ms' or a wait condition such as 'expect_text'."
            )
        }
        let initialMs = ms.map(WaitLimits.clampInitialMs) ?? 0
        let pollMs = WaitLimits.clampPollMs(pollMsArg)
        let timeoutMs: Int
        if case .fixed = condition {
            timeoutMs = 0
        } else if let timeoutMsArg {
            timeoutMs = WaitLimits.clampTimeoutMs(timeoutMsArg)
        } else {
            timeoutMs = WaitLimits.clampTimeoutMs(nil)
        }
        return WaitRequest(
            condition: condition,
            initialMs: initialMs,
            timeoutMs: timeoutMs,
            pollMs: pollMs
        )
    }
}

/// Side-effect probes used by the wait loop. Each closure returns nil when the
/// observation is unavailable (no permission, secure input, excluded app), so
/// an unreadable screen never looks like an empty one. Replaced in tests.
@MainActor
public struct WaitProviders {
    public var text: (@MainActor () async -> String?)?
    public var focused: (@MainActor () async -> WaitFocusedObservation?)?
    public var fieldValue: (@MainActor (String) async -> String?)?
    public var windows: (@MainActor () async -> [WaitWindow]?)?
    public var regionSignature: (@MainActor (CGRect?) async -> FrameSignature?)?
    public var generation: (@MainActor () -> UInt64)?
    public var targetAllowed: (@MainActor () -> Bool)?

    public init() {}

    public static func textOnly(_ provider: @escaping @MainActor () async -> String) -> WaitProviders {
        var providers = WaitProviders()
        providers.text = { await provider() }
        return providers
    }
}

/// Injectable monotonic clock and cancellable sleep. Live uses the system
/// uptime and Task.sleep; tests advance a fake clock without waiting.
public struct WaitClock: Sendable {
    public var now: @Sendable () -> Double
    public var sleep: @Sendable (_ ms: Int) async -> Bool

    public init(
        now: @escaping @Sendable () -> Double,
        sleep: @escaping @Sendable (_ ms: Int) async -> Bool
    ) {
        self.now = now
        self.sleep = sleep
    }

    public static let live = WaitClock(
        now: { ProcessInfo.processInfo.systemUptime },
        sleep: { ms in
            if Task.isCancelled { return false }
            guard ms > 0 else { return true }
            do {
                try await Task.sleep(for: .milliseconds(ms))
                return !Task.isCancelled
            } catch {
                return false
            }
        }
    )
}

/// Pure matching rules for wait conditions.
public enum WaitMatcher {
    public static func textContains(_ text: String, _ needle: String) -> Bool {
        text.range(of: needle, options: [.caseInsensitive]) != nil
    }

    public static func focusedMatches(
        _ observation: WaitFocusedObservation,
        role: String?,
        title: String?,
        focus: String?
    ) -> Bool {
        if let role, !role.isEmpty {
            let wanted = role.lowercased()
            let raw = observation.role.lowercased()
            let short = observation.shortRole.lowercased()
            let ok = raw == wanted || short == wanted || "ax" + wanted == raw
            if !ok { return false }
        }
        if let title, !title.isEmpty {
            if observation.title.range(of: title, options: [.caseInsensitive]) == nil { return false }
        }
        if let focus, !focus.isEmpty {
            // A focus hint matches any structural field of the focused element.
            let fields = [observation.role, observation.shortRole, observation.title, observation.identifier, observation.windowTitle]
            let hit = fields.contains { $0.range(of: focus, options: [.caseInsensitive]) != nil }
            if !hit { return false }
        }
        return true
    }

    public static func windowMatches(
        _ windows: [WaitWindow],
        title: String?,
        app: String?
    ) -> Bool {
        windows.contains { window in
            if let title, !title.isEmpty,
               window.title.range(of: title, options: [.caseInsensitive]) == nil {
                return false
            }
            if let app, !app.isEmpty,
               window.app.range(of: app, options: [.caseInsensitive]) == nil {
                return false
            }
            return true
        }
    }
}

/// State-based waits: fixed delay, text present/gone, focused element, field
/// value, new window or a stable screen region. Reads once, rechecks after a
/// short debounce and then polls on a bounded interval against one monotonic
/// deadline. A timeout is reported as `timed_out`, never as a match.
@MainActor
public enum WaitTool {
    public static func run(
        args: ToolArguments,
        providers: WaitProviders,
        clock: WaitClock = .live
    ) async -> ToolResult {
        do {
            let request = try WaitParser.parse(args)
            let outcome = await evaluate(request, providers: providers, clock: clock)
            var output: [String: Any] = [
                "status": outcome.status.rawValue,
                "waited_ms": outcome.waitedMs,
            ]
            if let matched = outcome.matched {
                output["matched"] = matched
            }
            return ToolResults.success(output)
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The wait failed.")
        }
    }

    /// Convenience for raw JSON argument dictionaries.
    public static func run(
        args: [String: Any],
        providers: WaitProviders,
        clock: WaitClock = .live
    ) async -> ToolResult {
        await run(args: ToolArguments(args), providers: providers, clock: clock)
    }

    /// Legacy entry point used by older callers: text-only provider.
    public static func run(
        args: ToolArguments,
        textProvider: @escaping @MainActor () async -> String,
        clock: WaitClock = .live
    ) async -> ToolResult {
        await run(args: args, providers: WaitProviders.textOnly(textProvider), clock: clock)
    }

    private enum ProbeResult {
        case matched
        case pending
        case targetChanged
        case unavailable
        case cancelled
    }

    public static func evaluate(
        _ request: WaitRequest,
        providers: WaitProviders,
        clock: WaitClock
    ) async -> WaitOutcome {
        let start = clock.now()
        let matchedFlag: Bool? = request.condition.requiresMatchedFlag ? false : nil

        func waited() -> Int {
            let elapsed = (clock.now() - start) * 1000.0
            guard elapsed.isFinite, elapsed > 0 else { return 0 }
            let cap = max(request.initialMs + request.timeoutMs, request.initialMs)
            return max(0, min(Int(elapsed.rounded()), cap))
        }
        func finish(_ status: WaitStatus, matched: Bool? = nil) -> WaitOutcome {
            let flag: Bool?
            if let matched {
                flag = request.condition.requiresMatchedFlag ? matched : nil
            } else {
                flag = status == .satisfied ? (request.condition.requiresMatchedFlag ? true : nil) : matchedFlag
            }
            return WaitOutcome(status: status, waitedMs: waited(), matched: flag)
        }
        func sleep(_ ms: Int) async -> Bool {
            if Task.isCancelled { return false }
            guard ms > 0 else { return true }
            let ok = await clock.sleep(ms)
            return ok && !Task.isCancelled
        }

        if Task.isCancelled {
            return WaitOutcome(status: .cancelled, waitedMs: 0, matched: request.condition.isTextCondition ? false : nil)
        }

        if case .fixed = request.condition {
            if request.initialMs > 0 {
                guard await sleep(request.initialMs) else {
                    return WaitOutcome(status: .cancelled, waitedMs: waited(), matched: nil)
                }
            }
            if Task.isCancelled {
                return WaitOutcome(status: .cancelled, waitedMs: waited(), matched: nil)
            }
            return WaitOutcome(status: .satisfied, waitedMs: max(waited(), request.initialMs), matched: nil)
        }

        if request.initialMs > 0 {
            guard await sleep(request.initialMs) else {
                return finish(.cancelled, matched: false)
            }
        }

        func targetAllowed() -> Bool {
            guard let check = providers.targetAllowed else { return true }
            return check()
        }
        func generation() -> UInt64 {
            guard let read = providers.generation else { return 0 }
            return read()
        }
        func readText() async -> String? {
            guard let probe = providers.text else { return nil }
            return await probe()
        }

        let startGeneration = generation()
        let startAllowed = targetAllowed()
        if !startAllowed {
            return finish(.unavailable, matched: false)
        }
        let deadline = start + Double(request.initialMs + request.timeoutMs) / 1000.0

        var lastSignature: FrameSignature?
        var stableSince: Double?

        func probe() async -> ProbeResult {
            if Task.isCancelled { return .cancelled }
            if !targetAllowed() { return .unavailable }
            if generation() != startGeneration { return .targetChanged }
            switch request.condition {
            case .fixed:
                return .matched
            case .textPresent(let needle):
                guard let text = await readText() else { return .unavailable }
                return WaitMatcher.textContains(text, needle) ? .matched : .pending
            case .textGone(let needle):
                guard let text = await readText() else { return .unavailable }
                return WaitMatcher.textContains(text, needle) ? .pending : .matched
            case .focused(let role, let title, let focus):
                guard let probe = providers.focused, let observation = await probe() else { return .unavailable }
                return WaitMatcher.focusedMatches(observation, role: role, title: title, focus: focus)
                    ? .matched : .pending
            case .fieldState(let target, let expected):
                guard let probe = providers.fieldValue, let value = await probe(target) else { return .unavailable }
                if let expected {
                    return value == expected ? .matched : .pending
                }
                return .matched
            case .newWindow(let title, let app):
                guard let probe = providers.windows, let windows = await probe() else { return .unavailable }
                return WaitMatcher.windowMatches(windows, title: title, app: app) ? .matched : .pending
            case .stableRegion(let stableMs, let region):
                guard let probe = providers.regionSignature, let signature = await probe(region) else { return .unavailable }
                let now = clock.now()
                if let previous = lastSignature {
                    let delta = ScreenSignature.delta(previous, signature)
                    if delta <= ScreenSignature.noiseThreshold {
                        if stableSince == nil { stableSince = now }
                        let stableForMs = (now - (stableSince ?? now)) * 1000.0
                        lastSignature = signature
                        if stableForMs >= Double(stableMs) { return .matched }
                        return .pending
                    }
                    lastSignature = signature
                    stableSince = now
                    return .pending
                }
                lastSignature = signature
                stableSince = now
                return .pending
            }
        }

        func handle(_ result: ProbeResult) -> WaitOutcome? {
            switch result {
            case .matched:
                return finish(.satisfied, matched: true)
            case .unavailable:
                return finish(.unavailable, matched: false)
            case .targetChanged:
                return finish(.targetChanged, matched: false)
            case .cancelled:
                return finish(.cancelled, matched: false)
            case .pending:
                return nil
            }
        }

        // Read once. A single match is only a candidate; every condition
        // must survive the debounce recheck before it can satisfy the wait.
        let firstProbe = await probe()
        switch firstProbe {
        case .unavailable, .targetChanged, .cancelled:
            if let outcome = handle(firstProbe) { return outcome }
        default:
            break
        }

        let remainingBeforeDebounce = deadline - clock.now()
        if remainingBeforeDebounce <= 0 {
            return finish(.timedOut, matched: false)
        }
        let debounce = min(request.debounceMs, max(1, Int((remainingBeforeDebounce * 1000.0).rounded(.down))))
        guard await sleep(debounce) else {
            return finish(.cancelled, matched: false)
        }
        if Task.isCancelled {
            return finish(.cancelled, matched: false)
        }

        // Bounded polling against one monotonic deadline. The first loop
        // iteration is also the debounce confirmation.
        while true {
            if let outcome = handle(await probe()) {
                return outcome
            }
            let now = clock.now()
            let remaining = deadline - now
            if remaining <= 0 {
                return finish(.timedOut, matched: false)
            }
            let remainingMs = max(1, Int((remaining * 1000.0).rounded(.down)))
            let step = max(1, min(request.pollMs, remainingMs))
            guard await sleep(step) else {
                return finish(.cancelled, matched: false)
            }
            if Task.isCancelled {
                return finish(.cancelled, matched: false)
            }
        }
    }
}
