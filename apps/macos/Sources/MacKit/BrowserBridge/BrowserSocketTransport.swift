import Darwin
import Foundation

/// App-side transport to the browser-launched native host process.
///
/// The host listens on a user-only Unix-domain socket under
/// `~/Library/Application Support/Mac/bridge-host.sock`. Each command opens a
/// fresh connection, sends one framed JSON request, waits for one framed JSON
/// reply and closes the connection. Commands are serialized on a private
/// queue; network and socket work never touches the main thread.
public final class BrowserSocketTransport: @unchecked Sendable {
    public static let defaultTimeout: TimeInterval = 15
    public static let socketFileName = "bridge-host.sock"

    public static let defaultSocketURL: URL = {
        let support: URL
        if let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            support = url
        } else {
            support = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        }
        return support
            .appendingPathComponent("Mac", isDirectory: true)
            .appendingPathComponent(socketFileName, isDirectory: false)
    }()

    public let socketPath: URL
    public let timeout: TimeInterval
    private let queue: DispatchQueue

    public init(
        socketPath: URL = BrowserSocketTransport.defaultSocketURL,
        timeout: TimeInterval = BrowserSocketTransport.defaultTimeout
    ) {
        self.socketPath = socketPath
        self.timeout = timeout
        self.queue = DispatchQueue(label: "io.github.aaravbangsmetal.mac.browser-bridge.transport")
    }

    /// Closure form accepted by `BrowserBridgeService.configure(transport:)`.
    public var transport: BrowserBridgeService.Transport {
        { [self] request in
            try await send(request)
        }
    }

    /// Sends one framed request and returns the framed reply body.
    ///
    /// Throws `BrowserBridgeError.transportUnavailable` when the host is not
    /// running or closes the connection, `requestFailed(code: "bridge_timeout")`
    /// when the host does not answer in time, and `invalidResponse` for
    /// malformed or oversized frames.
    public func send(_ request: Data) async throws -> Data {
        if Task.isCancelled {
            throw BrowserBridgeError.transportUnavailable
        }
        let path = socketPath.standardizedFileURL.path
        let timeout = timeout
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            queue.async {
                do {
                    let reply = try Self.roundTrip(request: request, path: path, timeout: timeout)
                    continuation.resume(returning: reply)
                } catch {
                    continuation.resume(throwing: Self.mapError(error))
                }
            }
        }
    }

    private static func roundTrip(request: Data, path: String, timeout: TimeInterval) throws -> Data {
        guard request.count <= BridgeFraming.maxMessageBytes else {
            throw BridgeSocketError.messageTooLarge(request.count)
        }
        let fd: Int32
        do {
            fd = try BridgeUnixSocket.connect(path: path, timeout: timeout)
        } catch let error as BridgeSocketError {
            throw error
        } catch {
            throw BridgeSocketError.connectFailed(0)
        }
        defer { _ = Darwin.close(fd) }

        let deadline = BridgeUnixSocket.deadline(after: timeout)
        try BridgeUnixSocket.writeFrame(fd: fd, body: request, deadline: deadline)
        guard let reply = try BridgeUnixSocket.readFrame(fd: fd, deadline: deadline) else {
            throw BridgeSocketError.closed
        }
        return reply
    }

    private static func mapError(_ error: Error) -> BrowserBridgeError {
        if let error = error as? BrowserBridgeError {
            return error
        }
        if error is BridgeFramingError {
            return .invalidResponse
        }
        guard let socketError = error as? BridgeSocketError else {
            return .transportUnavailable
        }
        switch socketError {
        case .timeout:
            return .requestFailed(
                code: "bridge_timeout",
                message: "The browser bridge did not respond in time."
            )
        case .messageTooLarge, .invalidLength:
            return .invalidResponse
        case .closed, .truncated, .ioFailed, .socketFailed, .bindFailed, .listenFailed,
             .connectFailed, .pathTooLong:
            return .transportUnavailable
        }
    }
}
