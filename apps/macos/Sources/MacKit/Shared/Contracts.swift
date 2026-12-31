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

/// Effect class of a requested action (docs/protocol.md).
public enum EffectClass: String, Codable, Sendable {
    case read
    case reversibleChange = "reversible_change"
    case consequentialChange = "consequential_change"
    case prohibitedInteraction = "prohibited_interaction"
}

/// Whether a tool call was dispatched, separate from whether it took effect.
public enum DispatchStatus: String, Codable, Sendable {
    case notSent = "not_sent"
    case sent
    case uncertain
}

/// Observed effect of an action, kept separate from dispatch.
public enum EffectStatus: String, Codable, Sendable {
    case none
    case verified
    case contradicted
    case unknown
}

/// Where an effect judgement came from, strongest evidence first.
public enum EffectEvidence: String, Codable, Sendable {
    case none
    case axValue = "ax_value"
    case selection
    case window
    case visual
}

/// Optional structured `effect` object attached to a `tool.result`.
public struct EffectRecord: Codable, Sendable, Equatable {
    public var dispatch: DispatchStatus?
    public var status: EffectStatus?
    public var evidence: EffectEvidence?
    public var changed: Bool?

    public init(
        dispatch: DispatchStatus? = nil,
        status: EffectStatus? = nil,
        evidence: EffectEvidence? = nil,
        changed: Bool? = nil
    ) {
        self.dispatch = dispatch
        self.status = status
        self.evidence = evidence
        self.changed = changed
    }

    public var dictionary: [String: Any] {
        var result: [String: Any] = [:]
        if let dispatch { result["dispatch"] = dispatch.rawValue }
        if let status { result["status"] = status.rawValue }
        if let evidence { result["evidence"] = evidence.rawValue }
        if let changed { result["changed"] = changed }
        return result
    }
}

/// Short-lived opaque target token bound to a process, window and
/// observation. Browser targets may additionally carry tab, document and
/// snapshot identities.
public struct TargetToken: Codable, Sendable, Equatable {
    public var token: String
    public var processID: Int?
    public var windowID: Int?
    public var observationID: String?
    public var app: String?
    public var title: String?
    public var tabID: String?
    public var documentID: String?
    public var snapshotID: String?

    public init(
        token: String,
        processID: Int? = nil,
        windowID: Int? = nil,
        observationID: String? = nil,
        app: String? = nil,
        title: String? = nil,
        tabID: String? = nil,
        documentID: String? = nil,
        snapshotID: String? = nil
    ) {
        self.token = token
        self.processID = processID
        self.windowID = windowID
        self.observationID = observationID
        self.app = app
        self.title = title
        self.tabID = tabID
        self.documentID = documentID
        self.snapshotID = snapshotID
    }

    public var dictionary: [String: Any] {
        var result: [String: Any] = ["token": token]
        if let processID { result["process_id"] = processID }
        if let windowID { result["window_id"] = windowID }
        if let observationID { result["observation_id"] = observationID }
        if let app { result["app"] = app }
        if let title { result["title"] = title }
        if let tabID { result["tab_id"] = tabID }
        if let documentID { result["document_id"] = documentID }
        if let snapshotID { result["snapshot_id"] = snapshotID }
        return result
    }
}

/// Correlation fields shared by session, turn, utterance, action,
/// observation and confirmation records. All fields are additive.
public struct CorrelationRecord: Codable, Sendable, Equatable {
    public var sessionID: String?
    public var turn: Int?
    public var utteranceRevision: Int?
    public var actionID: String?
    public var observationID: String?
    public var confirmationID: String?
    public var targetToken: String?

    public init(
        sessionID: String? = nil,
        turn: Int? = nil,
        utteranceRevision: Int? = nil,
        actionID: String? = nil,
        observationID: String? = nil,
        confirmationID: String? = nil,
        targetToken: String? = nil
    ) {
        self.sessionID = sessionID
        self.turn = turn
        self.utteranceRevision = utteranceRevision
        self.actionID = actionID
        self.observationID = observationID
        self.confirmationID = confirmationID
        self.targetToken = targetToken
    }

    public var dictionary: [String: Any] {
        var result: [String: Any] = [:]
        if let sessionID { result["session_id"] = sessionID }
        if let turn { result["turn"] = turn }
        if let utteranceRevision { result["utterance_revision"] = utteranceRevision }
        if let actionID { result["action_id"] = actionID }
        if let observationID { result["observation_id"] = observationID }
        if let confirmationID { result["confirmation_id"] = confirmationID }
        if let targetToken { result["target_token"] = targetToken }
        return result
    }
}

/// The outcome of one tool call executed by the Mac app.
public struct ToolResult: @unchecked Sendable {
    public var ok: Bool
    public var output: [String: Any]
    public var error: String?
<<<<<<< HEAD
    public var effect: EffectRecord?

    public init(ok: Bool, output: [String: Any] = [:], error: String? = nil, effect: EffectRecord? = nil) {
=======
    /// Structured evidence about the effect of a mutating tool, when one was
    /// observed. Never holds screen content or typed text.
    public var effect: [String: Any]?

    public init(
        ok: Bool,
        output: [String: Any] = [:],
        error: String? = nil,
        effect: [String: Any]? = nil
    ) {
>>>>>>> 36668d5d9a0cb01d4b48c52228d7a2421de0dcb4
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
<<<<<<< HEAD
            result["effect"] = effect.dictionary
=======
            result["effect"] = effect
>>>>>>> 36668d5d9a0cb01d4b48c52228d7a2421de0dcb4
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
