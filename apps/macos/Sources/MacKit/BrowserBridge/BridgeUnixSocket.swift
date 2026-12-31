import Darwin
import Foundation

enum BridgeSocketError: Error, Equatable, Sendable {
    case socketFailed(Int32)
    case pathTooLong
    case bindFailed(Int32)
    case listenFailed(Int32)
    case connectFailed(Int32)
    case ioFailed(Int32)
    case closed
    case truncated
    case timeout
    case invalidLength
    case messageTooLarge(Int)
}

/// Small POSIX Unix-domain-socket helpers shared by the app transport and the
/// host relay. Sockets are non-blocking and use poll deadlines so a stalled
/// peer can never wedge a command past its timeout.
enum BridgeUnixSocket {
    static func monotonicNow() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    static func deadline(after seconds: TimeInterval) -> UInt64 {
        let nanos = seconds > 0 ? UInt64(seconds * 1_000_000_000) : 0
        return monotonicNow() &+ nanos
    }

    static func remainingMilliseconds(until deadline: UInt64) -> Int32? {
        let now = monotonicNow()
        guard now < deadline else {
            return nil
        }
        let millis = (deadline - now + 999_999) / 1_000_000
        return Int32(min(millis, UInt64(Int32.max)))
    }

    static func setNoSigPipe(_ fd: Int32) {
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    static func makeAddress(path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else {
            throw BridgeSocketError.pathTooLong
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: capacity) { buffer in
                for (index, byte) in bytes.enumerated() {
                    buffer[index] = byte
                }
                buffer[bytes.count] = 0
            }
        }
        return address
    }

    static func bind(fd: Int32, path: String) throws {
        var address = try makeAddress(path: path)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            throw BridgeSocketError.bindFailed(errno)
        }
    }

    /// Connects to a Unix-domain socket. The returned descriptor is
    /// non-blocking and has `SO_NOSIGPIPE` set.
    static func connect(path: String, timeout: TimeInterval) throws -> Int32 {
        var address = try makeAddress(path: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw BridgeSocketError.socketFailed(errno)
        }
        setNoSigPipe(fd)
        setNonBlocking(fd)

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.connect(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 {
            return fd
        }
        let code = errno
        guard code == EINPROGRESS else {
            _ = Darwin.close(fd)
            throw BridgeSocketError.connectFailed(code)
        }
        do {
            _ = try waitFor(fd: fd, events: Int16(POLLOUT), deadline: deadline(after: timeout))
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
                throw BridgeSocketError.connectFailed(errno)
            }
            guard socketError == 0 else {
                throw BridgeSocketError.connectFailed(socketError)
            }
            return fd
        } catch {
            _ = Darwin.close(fd)
            throw error
        }
    }

    static func waitFor(fd: Int32, events: Int16, deadline: UInt64) throws -> Int16 {
        while true {
            guard let millis = remainingMilliseconds(until: deadline) else {
                throw BridgeSocketError.timeout
            }
            var item = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&item, 1, millis)
            if result < 0 {
                if errno == EINTR {
                    continue
                }
                throw BridgeSocketError.ioFailed(errno)
            }
            if result == 0 {
                throw BridgeSocketError.timeout
            }
            return item.revents
        }
    }

    static func readFrame(fd: Int32, deadline: UInt64) throws -> Data? {
        guard let header = try readExactly(
            fd: fd,
            count: BridgeFraming.headerBytes,
            deadline: deadline,
            allowCleanEOF: true
        ) else {
            return nil
        }
        let declared = BridgeFraming.decodeLength(header)
        guard declared > 0 else {
            throw BridgeSocketError.invalidLength
        }
        let size = Int(declared)
        guard size <= BridgeFraming.maxMessageBytes else {
            throw BridgeSocketError.messageTooLarge(size)
        }
        guard let body = try readExactly(fd: fd, count: size, deadline: deadline, allowCleanEOF: false) else {
            throw BridgeSocketError.truncated
        }
        return body
    }

    static func writeFrame(fd: Int32, body: Data, deadline: UInt64) throws {
        let framed = try BridgeFraming.frame(body)
        try writeAll(fd: fd, data: framed, deadline: deadline)
    }

    static func writeAll(fd: Int32, data: Data, deadline: UInt64) throws {
        guard !data.isEmpty else {
            return
        }
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else {
                return
            }
            var sent = 0
            while sent < data.count {
                let written = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if written > 0 {
                    sent += written
                    continue
                }
                if written == 0 {
                    throw BridgeSocketError.closed
                }
                let code = errno
                if code == EINTR {
                    continue
                }
                if code == EAGAIN || code == EWOULDBLOCK {
                    let revents = try waitFor(fd: fd, events: Int16(POLLOUT), deadline: deadline)
                    if revents & Int16(POLLERR | POLLHUP) != 0 && revents & Int16(POLLOUT) == 0 {
                        throw BridgeSocketError.closed
                    }
                    continue
                }
                if code == EPIPE || code == ECONNRESET || code == ENOTCONN {
                    throw BridgeSocketError.closed
                }
                throw BridgeSocketError.ioFailed(code)
            }
        }
    }

    static func readExactly(
        fd: Int32,
        count: Int,
        deadline: UInt64,
        allowCleanEOF: Bool
    ) throws -> Data? {
        var collected = Data()
        collected.reserveCapacity(min(count, 64 * 1024))
        while collected.count < count {
            let remaining = count - collected.count
            let chunkSize = min(remaining, 64 * 1024)
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            let received = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else {
                    return -1
                }
                return Darwin.read(fd, base, chunkSize)
            }
            if received > 0 {
                collected.append(contentsOf: buffer[0..<received])
                continue
            }
            if received == 0 {
                if collected.isEmpty && allowCleanEOF {
                    return nil
                }
                throw BridgeSocketError.truncated
            }
            let code = errno
            if code == EINTR {
                continue
            }
            if code == EAGAIN || code == EWOULDBLOCK {
                _ = try waitFor(fd: fd, events: Int16(POLLIN), deadline: deadline)
                continue
            }
            if code == ECONNRESET || code == ENOTCONN {
                throw BridgeSocketError.truncated
            }
            throw BridgeSocketError.ioFailed(code)
        }
        return collected
    }
}

final class BridgeSocketConnection {
    let fd: Int32
    private var isClosed = false

    init(fd: Int32) {
        self.fd = fd
    }

    func close() {
        guard !isClosed else {
            return
        }
        isClosed = true
        _ = Darwin.close(fd)
    }
}
