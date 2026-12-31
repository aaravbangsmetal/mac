import CoreFoundation
import Foundation

/// One tool call as observed while the engine was working, ready to be
/// turned into a reusable skill step.
public struct RecordedCall {
    public var name: String
    public var arguments: [String: Any]

    public init(name: String, arguments: [String: Any] = [:]) {
        self.name = name
        self.arguments = arguments
    }
}

/// Turns a sequence of engine tool calls into semantic skill steps.
///
/// Recording is pure and conservative: read-only tools are dropped, raw
/// coordinates are dropped whenever a semantic target exists, labels never
/// echo typed text or shell commands, and typing into password/secret
/// targets is never recorded.
public enum SkillRecorder {
    public static let maxSteps = 40
    public static let truncatedMarker = " (truncated)"

    /// Tools that only observe; replaying them adds nothing to a skill.
    private static let ignoredOps: Set<String> = [
        "screen_read", "screen_shot", "window_list", "clipboard_get", "wait", "cursor_point",
    ]

    /// Tools whose effects are worth replaying. Anything else is skipped.
    private static let recordedOps: Set<String> = [
        "ui_click", "ui_press", "ui_type", "ui_keys", "ui_focus", "ui_set_value",
        "ui_scroll", "ui_move", "app_open", "open_url", "window_focus",
        "window_arrange", "clipboard_set", "draw_text", "draw_mark", "shell_run",
    ]

    /// Argument names that carry semantic meaning across apps and displays.
    private static let semanticKeys: Set<String> = [
        "target", "text", "keys", "name", "url", "value", "direction",
        "command", "ms", "timeout_ms", "position", "app", "title", "shape",
        "replace", "enter", "amount", "label", "expect_text",
    ]

    /// Ops where raw coordinates are the only locator when no target exists.
    private static let coordinateOps: Set<String> = [
        "ui_click", "ui_move", "draw_text", "draw_mark",
    ]

    /// Words that mark a field as credential-like; `key` is matched whole so
    /// "monkey" does not trip it.
    private static let sensitiveSubstrings = ["password", "passcode", "secret", "token", "passwd"]
    private static let sensitiveWords: Set<String> = ["key"]

    public static func steps(from calls: [RecordedCall]) -> [SkillStep] {
        var recorded: [SkillStep] = []
        recorded.reserveCapacity(min(calls.count, maxSteps))
        for call in calls {
            guard recordedOps.contains(call.name) else { continue }
            guard let step = makeStep(from: call) else { continue }
            recorded.append(step)
        }
        guard recorded.count > maxSteps else {
            return recorded
        }
        var capped = Array(recorded.prefix(maxSteps))
        let last = capped[maxSteps - 1]
        capped[maxSteps - 1] = SkillStep(
            op: last.op,
            label: last.label + truncatedMarker,
            arguments: last.arguments,
            expect: last.expect
        )
        return capped
    }

    // MARK: - One call

    private static func makeStep(from call: RecordedCall) -> SkillStep? {
        let args = call.arguments
        if call.name == "ui_type" || call.name == "ui_set_value" {
            if targetsSensitiveField(args) {
                return nil
            }
        }

        let hasTarget = nonEmptyString(args["target"]) != nil
        var mapped: [String: String] = [:]
        for (key, value) in args {
            if key == "x" || key == "y" {
                guard !hasTarget, coordinateOps.contains(call.name) else { continue }
            } else if !semanticKeys.contains(key) {
                continue
            }
            if let string = stringValue(value) {
                mapped[key] = string
            }
        }
        if mapped["target"]?.isEmpty == true {
            mapped.removeValue(forKey: "target")
        }
        return SkillStep(
            op: call.name,
            label: label(for: call.name, arguments: mapped),
            arguments: mapped,
            expect: nil
        )
    }

    private static func targetsSensitiveField(_ args: [String: Any]) -> Bool {
        for key in ["target", "label"] {
            guard let value = nonEmptyString(args[key]) else { continue }
            if looksSensitive(value) { return true }
        }
        return false
    }

    public static func looksSensitive(_ text: String) -> Bool {
        let lower = text.lowercased()
        if sensitiveSubstrings.contains(where: { lower.contains($0) }) {
            return true
        }
        let words = lower.split { !$0.isLetter && !$0.isNumber }
        return words.contains(where: { sensitiveWords.contains(String($0)) })
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }

    /// Converts JSON-friendly scalars to the string form stored in skills.
    static func stringValue(_ value: Any) -> String? {
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            let double = number.doubleValue
            guard double.isFinite else { return nil }
            if double == double.rounded(), abs(double) <= 9_007_199_254_740_992 {
                return String(Int64(double))
            }
            return String(double)
        }
        return nil
    }

    // MARK: - Labels

    static func label(for op: String, arguments: [String: String]) -> String {
        let target = arguments["target"]
        switch op {
        case "ui_click":
            if let target { return "Click \(target)" }
            if let x = arguments["x"], let y = arguments["y"] { return "Click at \(x), \(y)" }
            return "Click"
        case "ui_press":
            if let target { return "Press \(target)" }
            return "Press"
        case "ui_type":
            if let target { return "Type into \(target)" }
            return "Type text"
        case "ui_keys":
            if let keys = arguments["keys"], !keys.isEmpty { return "Press keys \(keys)" }
            return "Press keys"
        case "ui_focus":
            if let target { return "Focus \(target)" }
            return "Focus"
        case "ui_set_value":
            if let target { return "Set value of \(target)" }
            return "Set value"
        case "ui_scroll":
            guard let direction = arguments["direction"], !direction.isEmpty else { return "Scroll" }
            if let amount = arguments["amount"], !amount.isEmpty { return "Scroll \(direction) \(amount)" }
            return "Scroll \(direction)"
        case "ui_move":
            if let x = arguments["x"], let y = arguments["y"] { return "Move pointer to \(x), \(y)" }
            return "Move pointer"
        case "app_open":
            if let name = arguments["name"], !name.isEmpty { return "Open \(name)" }
            return "Open app"
        case "open_url":
            return "Open link"
        case "window_focus":
            if let app = arguments["app"] ?? arguments["title"], !app.isEmpty { return "Focus window \(app)" }
            return "Focus window"
        case "window_arrange":
            if let position = arguments["position"], !position.isEmpty { return "Arrange window \(position)" }
            return "Arrange window"
        case "clipboard_set":
            return "Copy to clipboard"
        case "draw_text":
            return "Draw text"
        case "draw_mark":
            if let shape = arguments["shape"], !shape.isEmpty { return "Draw \(shape)" }
            return "Draw mark"
        case "shell_run":
            return "Run shell command"
        default:
            return op
        }
    }
}
