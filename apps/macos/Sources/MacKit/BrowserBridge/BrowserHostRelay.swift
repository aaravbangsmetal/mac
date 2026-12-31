import Darwin
import Foundation

public enum BrowserHostRelayError: Error, Equatable, Sendable {
    case invalidSocketPath
    case parentDirectoryFailed
    case socketFailed(Int32)
    case bindFailed(Int32)
    case permissionsFailed(Int32)
    case listenFailed(Int32)
}

/// The browser-launched native host relay.
///
/// It binds the user-only Unix-domain socket that the main app connects to
/// and bridges commands to the extension over Chrome native messaging stdio.
/// For each framed app request it writes one little-endian length-prefixed
/// JSON command to stdout, waits for the matching reply on stdin, and returns
/// one framed JSON response to the app. Only native messaging frames are ever
/// written to stdout.
///
/// Only one command is in flight at a time. Repeated connections and multiple
/// sequential commands on one connection are both supported. A clean EOF on
/// stdin (the extension disconnected) or a signal wake-up ends the loop and
/// removes the socket.
public final class BrowserHostRelay: @unchecked Sendable {
    public let socketPath: URL
    public let timeout: TimeInterval
    private let input: FileHandle
    private let output: FileHandle
    private let lock = NSLock()
    private var stopRequested = false
    private var wakeReadFD: Int32 = -1
    private var wakeWriteFD: Int32 = -1
    private var listenerFD: Int32 = -1
    private var socketInode: UInt64 = 0
    private var socketDevice: Int32 = 0
    private var started = false

    public init(
        socketPath: URL = BrowserSocketTransport.defaultSocketURL,
        timeout: TimeInterval = BrowserSocketTransport.defaultTimeout,
        input: FileHandle = .standardInput,
        output: FileHandle = .standardOutput
    ) {
        self.socketPath = socketPath
        self.timeout = timeout
        self.input = input
        self.output = output
    }

    /// Creates the parent directory when needed, removes a stale socket,
    /// binds the socket with mode 0600 and starts listening.
    public func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !started else {
            return
        }

        let path = socketPath.standardizedFileURL.path
        do {
            _ = try BridgeUnixSocket.makeAddress(path: path)
        } catch {
            throw BrowserHostRelayError.invalidSocketPath
        }

        let parent = socketPath.deletingLastPathComponent()
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        let parentExists = fm.fileExists(atPath: parent.path, isDirectory: &isDirectory)
        if parentExists && !isDirectory.boolValue {
            throw BrowserHostRelayError.parentDirectoryFailed
        }
        if !parentExists {
            do {
                try fm.createDirectory(
                    at: parent,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            } catch {
                throw BrowserHostRelayError.parentDirectoryFailed
            }
        }

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            throw BrowserHostRelayError.socketFailed(errno)
        }
        let wakeRead = pipeFDs[0]
        let wakeWrite = pipeFDs[1]
        BridgeUnixSocket.setNonBlocking(wakeWrite)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let code = errno
            _ = Darwin.close(wakeRead)
            _ = Darwin.close(wakeWrite)
            throw BrowserHostRelayError.socketFailed(code)
        }
        BridgeUnixSocket.setNoSigPipe(fd)
        BridgeUnixSocket.setNonBlocking(fd)

        // A socket left behind by a crashed or killed host would make bind
        // fail; remove it before binding our own.
        _ = Darwin.unlink(path)

        do {
            try BridgeUnixSocket.bind(fd: fd, path: path)
        } catch let error as BridgeSocketError {
            let code: Int32
            if case .bindFailed(let underlying) = error {
                code = underlying
            } else {
                code = EINVAL
            }
            _ = Darwin.close(fd)
            _ = Darwin.close(wakeRead)
            _ = Darwin.close(wakeWrite)
            throw BrowserHostRelayError.bindFailed(code)
        } catch {
            _ = Darwin.close(fd)
            _ = Darwin.close(wakeRead)
            _ = Darwin.close(wakeWrite)
            throw BrowserHostRelayError.invalidSocketPath
        }

        guard chmod(path, 0o600) == 0 else {
            let code = errno
            _ = Darwin.unlink(path)
            _ = Darwin.close(fd)
            _ = Darwin.close(wakeRead)
            _ = Darwin.close(wakeWrite)
            throw BrowserHostRelayError.permissionsFailed(code)
        }

        guard listen(fd, 8) == 0 else {
            let code = errno
            _ = Darwin.unlink(path)
            _ = Darwin.close(fd)
            _ = Darwin.close(wakeRead)
            _ = Darwin.close(wakeWrite)
            throw BrowserHostRelayError.listenFailed(code)
        }

        var boundInfo = stat()
        if lstat(path, &boundInfo) == 0 {
            socketInode = boundInfo.st_ino
            socketDevice = boundInfo.st_dev
        }

        listenerFD = fd
        wakeReadFD = wakeRead
        wakeWriteFD = wakeWrite
        stopRequested = false
        started = true
    }

    /// Asks `serve()` to return and clean up. Safe to call from a signal
    /// source queue or another thread.
    public func stop() {
        lock.lock()
        stopRequested = true
        let fd = wakeWriteFD
        lock.unlock()
        guard fd >= 0 else {
            return
        }
        var byte: UInt8 = 1
        _ = withUnsafePointer(to: &byte) { pointer in
            Darwin.write(fd, pointer, 1)
        }
    }

    /// Runs the blocking accept/command loop. Must be called after `start()`
    /// succeeds. Returns when stdin reaches EOF, `stop()` is called, or an I/O
    /// error ends the loop; the socket is removed before returning.
    public func serve() {
        lock.lock()
        guard started else {
            lock.unlock()
            return
        }
        let listener = listenerFD
        let wakeRead = wakeReadFD
        lock.unlock()

        serveLoop(listener: listener, wakeRead: wakeRead)
    }

    /// Convenience for tests and host entry: `start()` then `serve()`.
    /// Startup failures simply return without serving.
    public func run() {
        do {
            try start()
        } catch {
            return
        }
        serve()
    }

    public func runAsync() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                self.run()
                continuation.resume()
            }
        }
    }

    // MARK: - Serving

    private enum CommandOutcome {
        case keepClient
        case closeClient
        case exitRelay
    }

    private func serveLoop(listener: Int32, wakeRead: Int32) {
        var activeClient: BridgeSocketConnection?
        defer {
            activeClient?.close()
            cleanup(listener: listener)
        }

        while !isStopRequested() {
            var pollfds: [pollfd] = [
                pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
                pollfd(fd: listener, events: activeClient == nil ? Int16(POLLIN) : 0, revents: 0),
            ]
            if let client = activeClient {
                pollfds.append(pollfd(fd: client.fd, events: Int16(POLLIN), revents: 0))
            }
            let ready = pollfds.withUnsafeMutableBufferPointer { buffer -> Int32 in
                guard let base = buffer.baseAddress else {
                    return 0
                }
                return Darwin.poll(base, nfds_t(buffer.count), -1)
            }
            if ready < 0 {
                if errno == EINTR {
                    continue
                }
                break
            }
            if ready == 0 {
                continue
            }

            // Stop request via wake pipe.
            if pollfds[1].revents & Int16(POLLIN) != 0 {
                break
            }

            // Native messaging stdin: EOF ends the relay, unexpected data from
            // the extension while no command is in flight is stale and dropped.
            if pollfds[0].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL) != 0 {
                if !readAndDiscardStdin() {
                    break
                }
            }

            // Read one request from the active app connection.
            if activeClient != nil, pollfds.count == 4 {
                let revents = pollfds[3].revents
                if revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL) != 0 {
                    if let client = activeClient {
                        switch readAndHandle(client: client, wakeRead: wakeRead) {
                        case .keepClient:
                            break
                        case .closeClient:
                            client.close()
                            activeClient = nil
                        case .exitRelay:
                            return
                        }
                    }
                }
            }

            // Accept a new connection only when none is active.
            if activeClient == nil, pollfds[2].revents & Int16(POLLIN) != 0 {
                if let client = acceptClient(listener: listener) {
                    activeClient = client
                }
            }
        }
    }

    private func readAndHandle(client: BridgeSocketConnection, wakeRead: Int32) -> CommandOutcome {
        let deadline = BridgeUnixSocket.deadline(after: timeout)
        let body: Data?
        do {
            body = try BridgeUnixSocket.readFrame(fd: client.fd, deadline: deadline)
        } catch {
            return .closeClient
        }
        guard let body else {
            return .closeClient
        }
        return handleCommand(body: body, client: client, wakeRead: wakeRead)
    }

    private func handleCommand(
        body: Data,
        client: BridgeSocketConnection,
        wakeRead: Int32
    ) -> CommandOutcome {
        guard let (id, command) = DOMCommand.parse(data: body) else {
            let reply = failureResponse(
                id: requestID(in: body) ?? 0,
                code: "bad_request",
                message: "Invalid command message."
            )
            return send(reply: reply, to: client) ? .keepClient : .closeClient
        }

        // DOMCommand.jsonObject always produces {id, method, params}; the
        // extension expects params as an object (empty for snapshot).
        do {
            let message = command.jsonObject(id: id)
            let encoded = try NativeMessagingCodec.encode(message)
            try NativeMessagingCodec.writeMessage(encoded, to: output)
        } catch {
            let reply = failureResponse(
                id: id,
                code: "bridge_error",
                message: "The browser bridge could not send the request."
            )
            _ = send(reply: reply, to: client)
            return .exitRelay
        }

        let deadline = BridgeUnixSocket.deadline(after: timeout)
        while true {
            guard let millis = BridgeUnixSocket.remainingMilliseconds(until: deadline) else {
                let reply = failureResponse(
                    id: id,
                    code: "bridge_timeout",
                    message: "The browser did not respond in time."
                )
                return send(reply: reply, to: client) ? .keepClient : .closeClient
            }

            var pollfds = [
                pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
            ]
            let ready = pollfds.withUnsafeMutableBufferPointer { buffer -> Int32 in
                guard let base = buffer.baseAddress else {
                    return 0
                }
                return Darwin.poll(base, nfds_t(buffer.count), millis)
            }
            if ready < 0 {
                if errno == EINTR {
                    continue
                }
                return .exitRelay
            }
            if ready == 0 {
                let reply = failureResponse(
                    id: id,
                    code: "bridge_timeout",
                    message: "The browser did not respond in time."
                )
                return send(reply: reply, to: client) ? .keepClient : .closeClient
            }
            if pollfds[1].revents & Int16(POLLIN) != 0 {
                return .exitRelay
            }
            if pollfds[0].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL) == 0 {
                continue
            }

            let replyBody: Data?
            do {
                replyBody = try NativeMessagingCodec.readMessage(from: input)
            } catch {
                return .exitRelay
            }
            guard let replyBody else {
                // Extension disconnected: exit and remove the socket.
                return .exitRelay
            }
            guard let replyValue = try? JSONDecoder().decode(DOMJSONValue.self, from: replyBody),
                  case .object(let fields) = replyValue else {
                let reply = failureResponse(
                    id: id,
                    code: "bridge_error",
                    message: "The browser returned an invalid response."
                )
                return send(reply: reply, to: client) ? .keepClient : .closeClient
            }

            let replyID = fields["id"]?.intValue
            if replyID != id {
                // Late reply from an earlier timed-out command: skip it.
                continue
            }

            let response = DOMResponse.response(from: replyBody)
            if response.id == id, response.ok || response.error != nil {
                let dictionary = response.dictionary
                if let encoded = try? BridgeFraming.encode(dictionary) {
                    do {
                        let clientDeadline = BridgeUnixSocket.deadline(after: timeout)
                        try BridgeUnixSocket.writeFrame(fd: client.fd, body: encoded, deadline: clientDeadline)
                        return .keepClient
                    } catch {
                        return .closeClient
                    }
                }
                let reply = failureResponse(
                    id: id,
                    code: "bridge_error",
                    message: "The browser response was too large."
                )
                return send(reply: reply, to: client) ? .keepClient : .closeClient
            }

            let reply = failureResponse(
                id: id,
                code: "bridge_error",
                message: "The browser returned an invalid response."
            )
            return send(reply: reply, to: client) ? .keepClient : .closeClient
        }
    }

    /// Reads and drops one native message from stdin. Returns false on EOF,
    /// framing failure or I/O error, which ends the relay.
    private func readAndDiscardStdin() -> Bool {
        do {
            return try NativeMessagingCodec.readMessage(from: input) != nil
        } catch {
            return false
        }
    }

    private func acceptClient(listener: Int32) -> BridgeSocketConnection? {
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else {
            return nil
        }
        BridgeUnixSocket.setNoSigPipe(fd)
        BridgeUnixSocket.setNonBlocking(fd)
        return BridgeSocketConnection(fd: fd)
    }

    private func send(reply: [String: Any], to client: BridgeSocketConnection) -> Bool {
        guard let encoded = try? BridgeFraming.encode(reply) else {
            return false
        }
        do {
            let deadline = BridgeUnixSocket.deadline(after: timeout)
            try BridgeUnixSocket.writeFrame(fd: client.fd, body: encoded, deadline: deadline)
            return true
        } catch {
            return false
        }
    }

    private func failureResponse(id: Int, code: String, message: String) -> [String: Any] {
        var response = NativeMessagingHost.failure(code: code, message: message)
        response["id"] = id
        return response
    }

    private func requestID(in body: Data) -> Int? {
        guard let value = try? JSONDecoder().decode(DOMJSONValue.self, from: body),
              case .object(let fields) = value else {
            return nil
        }
        return fields["id"]?.intValue
    }

    private func isStopRequested() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    private func cleanup(listener: Int32) {
        lock.lock()
        let readFD = wakeReadFD
        let writeFD = wakeWriteFD
        let boundInode = socketInode
        let boundDevice = socketDevice
        wakeReadFD = -1
        wakeWriteFD = -1
        listenerFD = -1
        socketInode = 0
        socketDevice = 0
        started = false
        stopRequested = false
        lock.unlock()

        _ = Darwin.close(listener)
        if readFD >= 0 {
            _ = Darwin.close(readFD)
        }
        if writeFD >= 0 {
            _ = Darwin.close(writeFD)
        }

        // Only unlink the path if it still points at the socket this relay
        // created, so a newer host's socket is never removed. fstat on the
        // socket descriptor reports the socket's own inode, which differs
        // from the filesystem node, so compare against the recorded lstat.
        guard boundInode != 0 else {
            return
        }
        let path = socketPath.standardizedFileURL.path
        var pathInfo = stat()
        guard lstat(path, &pathInfo) == 0,
              pathInfo.st_ino == boundInode,
              pathInfo.st_dev == boundDevice,
              (pathInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK) else {
            return
        }
        _ = Darwin.unlink(path)
    }
}
