import Foundation

public enum BrowserBridgeError: Error, Equatable, Sendable, CustomStringConvertible {
    case transportUnavailable
    case encodingFailed
    case invalidResponse
    case decodingFailed
    case requestFailed(code: String, message: String)

    public var description: String {
        switch self {
        case .transportUnavailable:
            return "The browser bridge transport is not available."
        case .encodingFailed:
            return "The command could not be encoded."
        case .invalidResponse:
            return "The browser did not return a valid response."
        case .decodingFailed:
            return "The browser response could not be decoded."
        case .requestFailed(let code, let message):
            return "\(code): \(message)"
        }
    }
}

/// Guards a race between a command and its timeout so only the first result
/// resumes the continuation.
private final class BridgeTimeoutGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(
        _ continuation: CheckedContinuation<DOMResponse, Error>,
        with result: Result<DOMResponse, Error>
    ) {
        lock.lock()
        let shouldResume = !resumed
        resumed = true
        lock.unlock()
        guard shouldResume else { return }
        continuation.resume(with: result)
    }
}

/// Result of probing the extension for the active tab and its window focus.
public struct BrowserActiveTabProbe: Equatable, Sendable {
    public var tabId: Int
    public var title: String?
    public var windowId: Int?
    public var windowFocused: Bool?

    public init(tabId: Int, title: String? = nil, windowId: Int? = nil, windowFocused: Bool? = nil) {
        self.tabId = tabId
        self.title = title
        self.windowId = windowId
        self.windowFocused = windowFocused
    }
}

/// App-side client for the browser bridge.
///
/// A transport closure carries one JSON command object to the native host and
/// returns one JSON response object. The app process configures
/// `BrowserSocketTransport` at launch; tests inject in-memory closures.
@MainActor
public final class BrowserBridgeService {
    public typealias Transport = (Data) async throws -> Data

    public static let hostName = BrowserBridgeInstaller.hostName

    /// Shared instance for the app process. The app entry point configures
    /// `BrowserSocketTransport` before the first command; until then calls
    /// report the transport as unavailable.
    public static let shared = BrowserBridgeService(transport: { _ in
        throw BrowserBridgeError.transportUnavailable
    })

    private var transport: Transport
    private var nextID = 1
    public private(set) var latestSnapshot: DOMSnapshot?
    /// Identity of the current page observation. Actions are bound to this and
    /// it is refreshed from every snapshot and mutated by every action result.
    public private(set) var currentIdentity: BrowserIdentity?
    /// True only while currentIdentity came from a fresh snapshot. Every action
    /// invalidates it, so the next action needs another snapshot.
    private var snapshotIsFresh = false

    public var hasFreshSnapshot: Bool {
        snapshotIsFresh && currentIdentity != nil
    }

    public init(transport: @escaping Transport) {
        self.transport = transport
    }

    public func configure(transport: @escaping Transport) {
        self.transport = transport
    }

    /// Forgets the current page identity and snapshot, for example after the
    /// user selects another tab.
    public func invalidate() {
        latestSnapshot = nil
        currentIdentity = nil
        snapshotIsFresh = false
    }

    /// Alias used by tab selection so callers read clearly.
    public func invalidateForTabChange() {
        invalidate()
    }

    /// Sends one command and returns the parsed response. Throws only for
    /// transport or framing failures; an `ok: false` reply is returned as a
    /// response with `error` set.
    public func command(_ cmd: DOMCommand) async throws -> DOMResponse {
        let id = nextID
        nextID += 1
        let encoded: Data
        do {
            encoded = try JSONSerialization.data(withJSONObject: cmd.jsonObject(id: id), options: [])
        } catch {
            throw BrowserBridgeError.encodingFailed
        }
        let reply: Data
        do {
            reply = try await transport(encoded)
        } catch let error as BrowserBridgeError {
            throw error
        } catch {
            throw BrowserBridgeError.transportUnavailable
        }
        let response = DOMResponse.response(from: reply)
        guard response.id == id else {
            throw BrowserBridgeError.invalidResponse
        }
        return response
    }

    /// Requests a fresh snapshot and remembers it as `latestSnapshot`.
    @discardableResult
    public func refreshSnapshot() async throws -> DOMSnapshot {
        let response = try await self.command(.snapshot)
        guard response.ok else {
            let error = response.error ?? DOMResponseError(
                code: "request_failed",
                message: "The browser did not return a snapshot."
            )
            throw BrowserBridgeError.requestFailed(code: error.code, message: error.message)
        }
        let snapshot: DOMSnapshot
        do {
            snapshot = try response.decodeResult(DOMSnapshot.self)
        } catch let error as BrowserBridgeError {
            throw error
        } catch {
            throw BrowserBridgeError.decodingFailed
        }
        latestSnapshot = snapshot
        currentIdentity = snapshot.identity
        snapshotIsFresh = snapshot.identity != nil
        return snapshot
    }

    /// Requests a fresh snapshot and formats it for the engine.
    public func snapshotFormatted(limit: Int = 60, textLimit: Int = 1200) async throws -> String {
        let snapshot = try await refreshSnapshot()
        return DOMFormatter.format(snapshot, limit: limit, textLimit: textLimit)
    }

    /// Runs a browser action bound to the current tab, document and snapshot.
    /// On success the new snapshotId is recorded and old refs are invalidated;
    /// on failure the current identity is cleared so a fresh snapshot is needed.
    public func performAction(_ command: DOMCommand) async throws -> BrowserActionObservation {
        guard let expected = command.expected else {
            throw BrowserBridgeError.requestFailed(
                code: "bad_request",
                message: "This command is not a browser action."
            )
        }
        guard let current = currentIdentity else {
            throw BrowserBridgeError.requestFailed(
                code: "snapshot_required",
                message: "Take a browser_snapshot first."
            )
        }
        let requiresRef: Bool
        switch command {
        case .click, .focus, .select:
            requiresRef = true
        default:
            requiresRef = false
        }
        switch BrowserIdentityValidator.validate(expected: expected, current: current, requiresRef: requiresRef) {
        case .ok:
            break
        case .pageChanged:
            invalidate()
            throw BrowserBridgeError.requestFailed(
                code: "page_changed",
                message: "The page changed. Take a fresh browser snapshot."
            )
        case .staleRef:
            invalidate()
            throw BrowserBridgeError.requestFailed(
                code: "stale_ref",
                message: "These references are from an older snapshot. Take a fresh browser snapshot."
            )
        case .badParams:
            throw BrowserBridgeError.requestFailed(
                code: "bad_params",
                message: "The browser action arguments are invalid."
            )
        }
        guard snapshotIsFresh else {
            throw BrowserBridgeError.requestFailed(
                code: "snapshot_required",
                message: "Take a browser_snapshot before acting on the page."
            )
        }

        let response: DOMResponse
        do {
            response = try await self.command(command)
        } catch let error as BrowserBridgeError {
            throw error
        } catch {
            throw BrowserBridgeError.transportUnavailable
        }
        guard response.ok else {
            let code = response.error?.code ?? "request_failed"
            invalidate()
            throw BrowserBridgeError.requestFailed(
                code: code,
                message: response.error?.message ?? "The browser action failed."
            )
        }
        let observation: BrowserActionObservation
        do {
            observation = try response.decodeResult(BrowserActionObservation.self)
        } catch {
            throw BrowserBridgeError.decodingFailed
        }
        if observation.documentId.isEmpty
            || (observation.tabId != nil && observation.tabId != expected.identity.tabId) {
            throw BrowserBridgeError.invalidResponse
        }
        let tabId = observation.tabId ?? expected.identity.tabId
        currentIdentity = BrowserIdentity(
            tabId: tabId,
            documentId: observation.documentId,
            snapshotId: observation.snapshotId
        )
        snapshotIsFresh = false
        latestSnapshot = nil
        return observation
    }

    /// Sends a page-bound wait. A page change or cancellation clears the current
    /// identity so the next action cannot reuse a stale reference.
    public func performWait(_ request: BrowserWaitRequest) async throws -> BrowserWaitResult {
        let response: DOMResponse
        do {
            response = try await command(.wait(request))
        } catch let error as BrowserBridgeError {
            throw error
        } catch {
            throw BrowserBridgeError.transportUnavailable
        }
        guard response.ok else {
            let code = response.error?.code ?? "request_failed"
            throw BrowserBridgeError.requestFailed(
                code: code,
                message: response.error?.message ?? "The browser wait failed."
            )
        }
        let result: BrowserWaitResult
        do {
            result = try response.decodeResult(BrowserWaitResult.self)
        } catch {
            throw BrowserBridgeError.decodingFailed
        }
        switch result.status {
        case "page_changed", "cancelled":
            invalidate()
        case "satisfied", "timed_out":
            if let documentId = result.documentId,
               let current = currentIdentity,
               documentId != current.documentId {
                invalidate()
            }
        default:
            break
        }
        return result
    }

    /// Probes the extension for the currently active browser tab and whether
    /// the browser reports that tab's window as focused. Returns nil when the
    /// extension cannot answer; callers treat that as "not checked" rather
    /// than as proof that the active tab is correct.
    public func probeActiveTab(timeoutMilliseconds: Int = 1500) async -> BrowserActiveTabProbe? {
        do {
            let response = try await commandWithTimeout(.status, timeoutMilliseconds: timeoutMilliseconds)
            guard response.ok,
                  let parsed = try? response.decodeResult(BrowserStatusResult.self),
                  parsed.connected,
                  let tab = parsed.activeTab else {
                return nil
            }
            return BrowserActiveTabProbe(
                tabId: tab.tabId,
                title: tab.title,
                windowId: tab.windowId,
                windowFocused: parsed.windowFocused
            )
        } catch {
            return nil
        }
    }

    /// Probes the bridge with a short deadline and reports each condition
    /// separately: manifest registered, host process reachable, extension
    /// connected and active-page support available.
    public func status(
        hostRegistered: Bool? = nil,
        timeoutMilliseconds: Int = 1500
    ) async -> BrowserConnectionStatus {
        let registered: Bool
        if let hostRegistered {
            registered = hostRegistered
        } else {
            let probe = Task.detached {
                !BrowserBridgeInstaller.installedManifests().isEmpty
            }
            registered = await probe.value
        }
        do {
            let response = try await commandWithTimeout(.status, timeoutMilliseconds: timeoutMilliseconds)
            if response.ok, let parsed = try? response.decodeResult(BrowserStatusResult.self) {
                return BrowserConnectionStatus(
                    hostRegistered: registered,
                    hostRunning: true,
                    connected: parsed.connected,
                    activePage: parsed.activePage ?? false,
                    version: parsed.version,
                    error: parsed.connected ? nil : "extension_unavailable"
                )
            }
            let code = response.error?.code ?? "invalid_response"
            return BrowserConnectionStatus(
                hostRegistered: registered,
                hostRunning: true,
                connected: false,
                activePage: false,
                error: code
            )
        } catch let error as BrowserBridgeError {
            switch error {
            case .transportUnavailable:
                return BrowserConnectionStatus(
                    hostRegistered: registered,
                    hostRunning: false,
                    connected: false,
                    activePage: false,
                    error: "transport_unavailable"
                )
            case .requestFailed(let code, _):
                return BrowserConnectionStatus(
                    hostRegistered: registered,
                    hostRunning: true,
                    connected: false,
                    activePage: false,
                    error: code
                )
            case .encodingFailed, .invalidResponse, .decodingFailed:
                return BrowserConnectionStatus(
                    hostRegistered: registered,
                    hostRunning: true,
                    connected: false,
                    activePage: false,
                    error: "invalid_response"
                )
            }
        } catch {
            return BrowserConnectionStatus(
                hostRegistered: registered,
                hostRunning: false,
                connected: false,
                activePage: false,
                error: "transport_unavailable"
            )
        }
    }

    private func commandWithTimeout(
        _ command: DOMCommand,
        timeoutMilliseconds: Int
    ) async throws -> DOMResponse {
        let timeout = max(50, timeoutMilliseconds)
        return try await withCheckedThrowingContinuation { continuation in
            let gate = BridgeTimeoutGate()
            Task { @MainActor in
                do {
                    let response = try await self.command(command)
                    gate.resume(continuation, with: .success(response))
                } catch {
                    gate.resume(continuation, with: .failure(error))
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000)
                gate.resume(continuation, with: .failure(BrowserBridgeError.requestFailed(
                    code: "bridge_timeout",
                    message: "The browser bridge did not respond in time."
                )))
            }
        }
    }

    /// Structured result for the engine's tool layer. Mirrors the DOM snapshot
    /// (with the formatted text included) and never includes secure values.
    public func toToolOutput(_ snapshot: DOMSnapshot) -> [String: Any] {
        var output: [String: Any] = [
            "url": snapshot.url,
            "title": snapshot.title,
            "formatted": DOMFormatter.format(snapshot),
            "text": snapshot.text,
            "snapshotId": snapshot.snapshotId,
            "viewport": [
                "width": snapshot.viewportWidth,
                "height": snapshot.viewportHeight,
                "scrollX": snapshot.scrollX,
                "scrollY": snapshot.scrollY,
                "dpr": snapshot.dpr,
            ],
            "elements": snapshot.elements.map { element -> [String: Any] in
                var item: [String: Any] = [
                    "ref": element.ref,
                    "role": element.role,
                    "name": element.name,
                    "x": element.x,
                    "y": element.y,
                    "w": element.w,
                    "h": element.h,
                    "visible": element.visible,
                    "disabled": element.disabled,
                    "tag": element.tag,
                ]
                if let type = element.type {
                    item["type"] = type
                }
                if element.secure == true {
                    item["secure"] = true
                }
                if element.protectedField == true {
                    item["protected"] = true
                }
                if !element.isProtected, let value = element.value {
                    item["value"] = value
                }
                return item
            },
        ]
        if let tabId = snapshot.tabId {
            output["tabId"] = tabId
        }
        if let documentId = snapshot.documentId {
            output["documentId"] = documentId
        }
        if !snapshot.selection.isEmpty {
            output["selection"] = snapshot.selection
        }
        return output
    }

    /// Builds a read-only handler for the legacy command envelope.
    /// The native host has no action confirmation context.
    public func makeHostHandler() -> @Sendable (DOMCommand) async -> [String: Any] {
        { [weak self] command in
            guard command == .snapshot else {
                return NativeMessagingHost.failure(
                    code: "unsupported_method",
                    message: "The native browser bridge is read-only."
                )
            }
            guard let self else {
                return NativeMessagingHost.failure(
                    code: "unavailable",
                    message: "The browser bridge is not running."
                )
            }
            do {
                let response = try await self.command(command)
                return response.dictionary
            } catch {
                return NativeMessagingHost.failure(
                    code: "bridge_error",
                    message: "The browser bridge could not complete the request."
                )
            }
        }
    }
}
