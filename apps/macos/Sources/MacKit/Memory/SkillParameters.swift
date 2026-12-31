import Foundation

/// One argument row shown in the skill preview sheet.
public struct SkillPreviewArgument: Equatable, Sendable {
    public let key: String
    public let template: String
    public let value: String

    public init(key: String, template: String, value: String) {
        self.key = key
        self.template = template
        self.value = value
    }
}

/// One step row shown in the skill preview sheet.
public struct SkillPreviewStep: Equatable, Identifiable, Sendable {
    /// One-based step number.
    public let number: Int
    public let op: String
    public let label: String
    public let arguments: [SkillPreviewArgument]
    public let expect: String?

    public var id: Int { number }

    public init(number: Int, op: String, label: String, arguments: [SkillPreviewArgument], expect: String?) {
        self.number = number
        self.op = op
        self.label = label
        self.arguments = arguments
        self.expect = expect
    }
}

/// Pure helpers for the `{{parameter}}` placeholders a recorded skill carries.
///
/// The same scanning rules as `SkillRunner.substitute` are used so the Run
/// form can never miss a placeholder the runner would refuse later.
public enum SkillParameters {
    /// Placeholder keys in first-appearance order. Steps are visited in order
    /// and argument keys alphabetically so previews and forms stay stable.
    public static func placeholders(in skill: Skill) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for step in skill.steps {
            for argument in step.arguments.keys.sorted() {
                guard let template = step.arguments[argument] else { continue }
                for key in keys(in: template) where !seen.contains(key) {
                    seen.insert(key)
                    result.append(key)
                }
            }
        }
        return result
    }

    /// Every key named by a `{{key}}` placeholder in `template`.
    public static func keys(in template: String) -> [String] {
        guard template.contains("{{") else { return [] }
        var result: [String] = []
        var index = template.startIndex
        while index < template.endIndex {
            guard let open = template.range(of: "{{", range: index..<template.endIndex) else { break }
            guard let close = template.range(of: "}}", range: open.upperBound..<template.endIndex) else { break }
            let key = template[open.upperBound..<close.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty, !result.contains(key) {
                result.append(key)
            }
            index = close.upperBound
        }
        return result
    }

    /// Placeholder keys with no non-blank value. A skill is only runnable when
    /// this list is empty, so a missing parameter causes zero actions.
    public static func missing(in skill: Skill, values: [String: String]) -> [String] {
        placeholders(in: skill).filter { key in
            let value = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty
        }
    }

    public static func isComplete(skill: Skill, values: [String: String]) -> Bool {
        missing(in: skill, values: values).isEmpty
    }

    /// `parameters` with blank entries removed, used for the wire message.
    public static func trimmed(_ values: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in values {
            let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                result[key] = cleaned
            }
        }
        return result
    }

    /// Builds the rows for the preview sheet. When parameters are supplied
    /// they are substituted into each argument; otherwise the template text is
    /// shown unchanged.
    public static func preview(skill: Skill, parameters: [String: String] = [:]) -> [SkillPreviewStep] {
        skill.steps.enumerated().map { index, step in
            let arguments = step.arguments.keys.sorted().map { key in
                let template = step.arguments[key] ?? ""
                let value = parameters.isEmpty
                    ? template
                    : SkillRunner.substitute(template, parameters: parameters).value
                return SkillPreviewArgument(key: key, template: template, value: value)
            }
            return SkillPreviewStep(
                number: index + 1,
                op: step.op,
                label: step.label,
                arguments: arguments,
                expect: step.expect
            )
        }
    }
}
