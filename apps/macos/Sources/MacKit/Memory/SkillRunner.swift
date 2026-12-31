import Foundation

/// Replays a saved skill step by step.
///
/// The runner only asks for tool calls. The caller routes `execute` through
/// the engine's safety gate, so replaying a skill never bypasses
/// confirmations or denies. Messages never contain tool output or typed text.
@MainActor
public final class SkillRunner {
    public struct Result: Equatable, Sendable {
        public var completed: Bool
        /// Steps invoked, including a step that failed or failed verification.
        public var stepsRun: Int
        /// Zero-based index of the step that stopped the run, if any.
        public var failedStep: Int?
        public var message: String

        public init(completed: Bool, stepsRun: Int, failedStep: Int? = nil, message: String) {
            self.completed = completed
            self.stepsRun = stepsRun
            self.failedStep = failedStep
            self.message = message
        }
    }

    public nonisolated static let maxSteps = 40
    public nonisolated static let numericKeys: Set<String> = ["x", "y", "amount", "ms", "timeout_ms"]
    public nonisolated static let booleanKeys: Set<String> = ["replace", "enter"]

    private let store: SkillStore

    public init(store: SkillStore) {
        self.store = store
    }

    public func run(
        skill: Skill,
        parameters: [String: String] = [:],
        execute: @escaping @MainActor (String, [String: Any]) async -> ToolResult,
        verify: @escaping @MainActor (String) async -> Bool = { _ in true }
    ) async -> Result {
        guard !skill.steps.isEmpty else {
            return Result(completed: false, stepsRun: 0, message: "emptySteps: skill has no steps.")
        }
        guard skill.steps.count <= Self.maxSteps else {
            return Result(completed: false, stepsRun: 0, message: "tooManySteps: skill has more than \(Self.maxSteps) steps.")
        }

        // Fill every placeholder up front so a missing parameter never leaves
        // the computer half-driven.
        var resolvedArguments: [[String: Any]] = []
        resolvedArguments.reserveCapacity(skill.steps.count)
        var missing: [String] = []
        for step in skill.steps {
            var arguments: [String: Any] = [:]
            for key in step.arguments.keys.sorted() {
                let template = step.arguments[key] ?? ""
                let substitution = Self.substitute(template, parameters: parameters)
                for name in substitution.missing where !missing.contains(name) {
                    missing.append(name)
                }
                arguments[key] = Self.jsonValue(forKey: key, raw: substitution.value)
            }
            resolvedArguments.append(arguments)
        }
        guard missing.isEmpty else {
            return Result(
                completed: false,
                stepsRun: 0,
                message: "invalidParameters: missing \(missing.joined(separator: ", "))."
            )
        }

        var stepsRun = 0
        for (index, step) in skill.steps.enumerated() {
            let arguments = resolvedArguments[index]
            stepsRun += 1
            let outcome = await execute(step.op, arguments)
            if !outcome.ok {
                return Result(
                    completed: false,
                    stepsRun: stepsRun,
                    failedStep: index,
                    message: "Step \(index + 1) failed."
                )
            }
            if let expectation = step.expect, !expectation.isEmpty {
                let verified = await verify(expectation)
                if !verified {
                    return Result(
                        completed: false,
                        stepsRun: stepsRun,
                        failedStep: index,
                        message: "Step \(index + 1) did not verify."
                    )
                }
            }
        }

        try? store.recordUse(id: skill.id)
        return Result(completed: true, stepsRun: stepsRun, message: "Completed \(stepsRun) steps.")
    }

    // MARK: - Placeholders

    struct Substitution {
        let value: String
        let missing: [String]
    }

    /// Replaces every `{{key}}` in `template` with `parameters[key]`.
    /// Placeholders without a parameter are kept in the output and listed
    /// in `missing` so the call can fail before anything runs.
    nonisolated static func substitute(_ template: String, parameters: [String: String]) -> Substitution {
        guard template.contains("{{") else {
            return Substitution(value: template, missing: [])
        }
        var output = ""
        var missing: [String] = []
        var index = template.startIndex
        while index < template.endIndex {
            guard let open = template.range(of: "{{", range: index..<template.endIndex) else {
                output += template[index..<template.endIndex]
                break
            }
            output += template[index..<open.lowerBound]
            guard let close = template.range(of: "}}", range: open.upperBound..<template.endIndex) else {
                output += template[open.lowerBound..<template.endIndex]
                break
            }
            let key = template[open.upperBound..<close.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty {
                output += template[open.lowerBound..<close.upperBound]
            } else if let value = parameters[key] {
                output += value
            } else {
                if !missing.contains(key) {
                    missing.append(key)
                }
                output += template[open.lowerBound..<close.upperBound]
            }
            index = close.upperBound
        }
        return Substitution(value: output, missing: missing)
    }

    // MARK: - Argument typing

    /// Converts a skill's string argument into the JSON-friendly type the
    /// engine tool catalog expects. Unrecognised values stay strings.
    nonisolated static func jsonValue(forKey key: String, raw: String) -> Any {
        if numericKeys.contains(key) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let integer = Int(trimmed) {
                return integer
            }
            if let double = Double(trimmed), double.isFinite {
                return double
            }
            return raw
        }
        if booleanKeys.contains(key) {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes", "on":
                return true
            case "false", "0", "no", "off":
                return false
            default:
                return raw
            }
        }
        return raw
    }
}
