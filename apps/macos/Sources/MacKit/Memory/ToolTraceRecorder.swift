import Foundation
import Observation

/// Projects a tool execution onto the in-memory trace and timeline. Each pair
/// shares a locally generated ID because protocol IDs can come from providers.
@MainActor
@Observable
public final class ToolTraceRecorder {
    public static let shared = ToolTraceRecorder(trace: TraceStore(), timeline: TimelineStore())

    private let trace: TraceStore
    private let timeline: TimelineStore
    private let now: () -> ContinuousClock.Instant
    private var recordingSession: UUID?

    public init(
        trace: TraceStore,
        timeline: TimelineStore,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.trace = trace
        self.timeline = timeline
        self.now = now
    }

    /// Defaults to off. Revoking consent invalidates in-flight recordings,
    /// even if recording is enabled again before those calls return.
    public var isEnabled: Bool {
        get { recordingSession != nil }
        set {
            guard newValue != isEnabled else { return }
            recordingSession = newValue ? UUID() : nil
            if !newValue {
                trace.clear()
                timeline.clear()
            }
        }
    }

    public func recentActivity() -> [TimelineEntry] {
        Array(timeline.recent(limit: 8).reversed())
    }

    /// Executes the operation once and returns its original result.
    public func record(_ execute: @MainActor () async -> ToolResult) async -> ToolResult {
        guard let session = recordingSession else { return await execute() }

        let id = UUID().uuidString
        trace.append(kind: "tool.call", name: id)
        timeline.add(kind: .step, text: "tool.call \(id)")
        let start = now()
        let result = await execute()
        guard recordingSession == session else { return result }

        let elapsed = start.duration(to: now()).components
        let milliseconds = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
        let code = result.ok ? nil : Self.errorCode(result.error)
        trace.append(kind: "tool.result", name: id, durationMs: milliseconds, code: code)

        let error = code.map { " \($0)" } ?? ""
        timeline.add(kind: .step, text: "tool.result \(id) \(milliseconds) ms\(error)")
        return result
    }

    private static func errorCode(_ code: String?) -> String {
        guard let code else { return ToolErrorCode.failed }
        switch code {
        case ToolErrorCode.accessibilityDenied, ToolErrorCode.screenRecordingDenied,
             ToolErrorCode.secureField, ToolErrorCode.targetNotFound, ToolErrorCode.targetNotFocused,
             ToolErrorCode.badArguments, ToolErrorCode.unsupported, ToolErrorCode.unknownTool:
            return code
        default:
            return ToolErrorCode.failed
        }
    }
}
