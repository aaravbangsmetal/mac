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

    public init(transport: @escaping Transport) {
        self.transport = transport
    }

    public func configure(transport: @escaping Transport) {
        self.transport = transport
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
        let response = try await command(.snapshot)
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
        return snapshot
    }

    /// Requests a fresh snapshot and formats it for the engine.
    public func snapshotFormatted(limit: Int = 60, textLimit: Int = 1200) async throws -> String {
        let snapshot = try await refreshSnapshot()
        return DOMFormatter.format(snapshot, limit: limit, textLimit: textLimit)
    }

    /// Structured result for the engine's tool layer. Mirrors the DOM snapshot
    /// (with the formatted text included) and never includes secure values.
    public func toToolOutput(_ snapshot: DOMSnapshot) -> [String: Any] {
        var output: [String: Any] = [
            "url": snapshot.url,
            "title": snapshot.title,
            "formatted": DOMFormatter.format(snapshot),
            "text": snapshot.text,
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
                } else if let value = element.value {
                    item["value"] = value
                }
                return item
            },
        ]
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
