import Foundation

/// Collects reusable steps during an explicitly enabled recording session.
/// The coordinator supplies provenance from the engine dispatch lifecycle.
@MainActor
public final class SkillRecorder {
    public enum Classification: Equatable, Sendable {
        case providerAllowed
        case providerConfirmed
        case other
    }

    public static let maxSteps = SkillStore.maxSteps
    public static let truncatedMarker = " (truncated)"

    public private(set) var activeSession: UUID?
    private var steps: [SkillStep] = []
    private var truncated = false

    public init() {}

    /// Call from the user's recording control. Starting again discards the draft.
    @discardableResult
    public func beginRecording() -> UUID {
        let session = UUID()
        steps = []
        truncated = false
        activeSession = session
        return session
    }

    public func cancelRecording() {
        activeSession = nil
        steps = []
        truncated = false
    }

    /// Returns the draft for review and explicit saving through SkillStore.
    /// A stale recording control cannot finish a newer session.
    public func finishRecording(session: UUID) -> [SkillStep]? {
        guard activeSession == session else { return nil }
        let draft = steps
        cancelRecording()
        return draft
    }

    /// Call once for a matched completion in the current turn. Capture the
    /// recording session at dispatch so a late completion cannot enter a new draft.
    /// Returns true when a step is appended.
    @discardableResult
    public func recordCompletedTool(
        _ request: ToolCallRequest,
        result: ToolResult,
        classification: Classification,
        session: UUID
    ) -> Bool {
        guard activeSession == session, classification == .providerAllowed,
              !request.id.isEmpty, result.ok, result.error == nil, !truncated,
              let step = Self.makeStep(from: request, number: steps.count + 1) else {
            return false
        }

        if steps.count == Self.maxSteps {
            steps[steps.count - 1].label += Self.truncatedMarker
            truncated = true
            return false
        }

        steps.append(step)
        return true
    }

    /// Only catalog enums, bounded numbers and generated parameters survive.
    /// Screen-local targets cannot identify the same control on a later run.
    private static func makeStep(from request: ToolCallRequest, number: Int) -> SkillStep? {
        let args = ToolArguments(request.arguments)
        var arguments: [String: String] = [:]
        let label: String

        switch request.name {
        case "app_open":
            guard let name = args.string("name"), !AppResolver.normalizeAppName(name).isEmpty else { return nil }
            arguments["name"] = "{{app_\(number)}}"
            label = "Open app"
        case "window_focus", "window_arrange":
            if args.has("app") {
                guard let app = args.string("app") else { return nil }
                if !app.isEmpty {
                    arguments["app"] = "{{app_\(number)}}"
                }
            }
            if args.has("title") {
                guard let title = args.string("title") else { return nil }
                if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    arguments["title"] = "{{window_\(number)}}"
                }
            }
            if request.name == "window_arrange" {
                guard let raw = args.string("position"),
                      let position = WindowPosition(rawValue: raw.lowercased()) else { return nil }
                arguments["position"] = position.rawValue
                label = "Arrange window \(position.rawValue)"
            } else {
                label = "Focus window"
            }
        case "ui_scroll":
            guard let raw = args.string("direction"),
                  let direction = ScrollDirection(rawValue: raw.lowercased()) else { return nil }
            arguments["direction"] = direction.rawValue
            if args.has("amount") {
                guard let amount = args.number("amount") else { return nil }
                // Match the tool's effective amount before serializing it.
                arguments["amount"] = String(Int(min(max(amount.rounded(), 1), 100)))
            }
            label = "Scroll \(direction.rawValue)"
        default:
            return nil
        }

        return SkillStep(op: request.name, label: label, arguments: arguments)
    }
}
