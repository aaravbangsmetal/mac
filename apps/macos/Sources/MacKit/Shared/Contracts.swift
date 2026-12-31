import Foundation

/// A JSON object crossing the engine boundary.
public struct RawMessage: @unchecked Sendable {
    public let dictionary: [String: Any]

    public init(_ dictionary: [String: Any]) {
        self.dictionary = dictionary
    }

    public var type: String {
        dictionary["type"] as? String ?? ""
    }
}

/// The outcome of one tool call executed by the Mac app.
public struct ToolResult: @unchecked Sendable {
    public var ok: Bool
    public var output: [String: Any]
    public var error: String?
    /// Structured evidence about the effect of a mutating tool, when one was
    /// observed. Never holds screen content or typed text.
    public var effect: [String: Any]?

    public init(
        ok: Bool,
        output: [String: Any] = [:],
        error: String? = nil,
        effect: [String: Any]? = nil
    ) {
        self.ok = ok
        self.output = output
        self.error = error
        self.effect = effect
    }

    public var dictionary: [String: Any] {
        var result: [String: Any] = ["ok": ok, "output": output]
        if let error {
            result["error"] = error
        }
        if let effect {
            result["effect"] = effect
        }
        return result
    }
}

/// Executes engine-requested tools on the Mac.
@MainActor
public protocol ToolExecuting: AnyObject {
    func execute(name: String, arguments: [String: Any]) async -> ToolResult
}

/// A gate request waiting for the user's Allow/Deny in the notch.
public struct ConfirmationRequest: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let reason: String
    public let argumentsText: String

    public init(id: String, name: String, reason: String, argumentsText: String) {
        self.id = id
        self.name = name
        self.reason = reason
        self.argumentsText = argumentsText
    }
}

/// The five visible states of the notch plus failure.
public enum NotchPhase: String, Sendable, Equatable {
    case idle
    case listening
    case thinking
    case acting
    case speaking
    case failed
}

/// Non-secret provider settings shared by settings UI and the engine bridge.
public struct ProviderSettings: Equatable, Sendable {
    public var provider: String
    public var baseURL: String
    public var model: String
    public var language: String
    public var speakAnswers: Bool

    public init(
        provider: String = "openai",
        baseURL: String = "https://api.openai.com/v1",
        model: String = "",
        language: String = "en",
        speakAnswers: Bool = false
    ) {
        self.provider = provider
        self.baseURL = baseURL
        self.model = model
        self.language = language
        self.speakAnswers = speakAnswers
    }
}

/// Presentation bridge from tool calls (`cursor_point`, `draw_text`, `draw_mark`)
/// to the overlay controller owned by the native shell.
@MainActor
public final class OverlayBridge {
    public static let shared = OverlayBridge()

    public var pointHandler: ((_ x: Double, _ y: Double, _ label: String?) -> Void)?
    public var textHandler: ((_ text: String, _ x: Double?, _ y: Double?) -> Void)?
    public var markHandler: ((_ arguments: [String: Any]) -> Void)?
    public var numberedTargetsHandler: ((_ targets: [[String: Any]]) -> Void)?
    public var clearMarksHandler: (() -> Void)?
    public var selectRegionHandler: ((_ timeoutMs: Int) async -> [String: Any]?)?

    private init() {}
}
