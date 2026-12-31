import Foundation

public enum BridgeFramingError: Error, Equatable, Sendable, CustomStringConvertible {
    case messageTooLarge(Int)
    case invalidLengthHeader
    case unexpectedEOF
    case encodingFailed

    public var description: String {
        switch self {
        case .messageTooLarge(let size):
            return "Bridge message of \(size) bytes exceeds the limit."
        case .invalidLengthHeader:
            return "Bridge message length header is invalid."
        case .unexpectedEOF:
            return "Bridge message ended before its declared length."
        case .encodingFailed:
            return "Bridge message could not be encoded."
        }
    }
}

/// Framing for the local app-to-host socket: a 4-byte big-endian length
/// prefix followed by one UTF-8 JSON object. This is separate from the native
/// messaging wire codec, which uses a 4-byte little-endian prefix.
public enum BridgeFraming {
    public static let maxMessageBytes = 4 * 1024 * 1024
    public static let headerBytes = 4

    /// Encodes a JSON object as UTF-8 body bytes, capped at 4 MB.
    public static func encode(_ object: [String: Any]) throws -> Data {
        let body: Data
        do {
            body = try JSONSerialization.data(withJSONObject: object, options: [])
        } catch {
            throw BridgeFramingError.encodingFailed
        }
        guard body.count <= maxMessageBytes else {
            throw BridgeFramingError.messageTooLarge(body.count)
        }
        return body
    }

    /// Adds the 4-byte big-endian length prefix to an encoded body.
    public static func frame(_ body: Data) throws -> Data {
        guard body.count <= maxMessageBytes else {
            throw BridgeFramingError.messageTooLarge(body.count)
        }
        let length = UInt32(body.count)
        var framed = Data(capacity: headerBytes + body.count)
        framed.append(UInt8((length >> 24) & 0xFF))
        framed.append(UInt8((length >> 16) & 0xFF))
        framed.append(UInt8((length >> 8) & 0xFF))
        framed.append(UInt8(length & 0xFF))
        framed.append(body)
        return framed
    }

    /// Decodes a 4-byte big-endian length header. Returns 0 for short input.
    public static func decodeLength(_ header: Data) -> UInt32 {
        let bytes = Array(header.prefix(headerBytes))
        guard bytes.count == headerBytes else {
            return 0
        }
        return (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
    }

    /// Reads one framed message body. Returns `nil` on clean EOF at a message
    /// boundary and throws on a short header, truncated body or oversized
    /// declared length.
    public static func readMessage(from handle: FileHandle) throws -> Data? {
        guard let header = try readExactly(headerBytes, from: handle, allowCleanEOF: true) else {
            return nil
        }
        let declared = decodeLength(header)
        guard declared > 0 else {
            throw BridgeFramingError.invalidLengthHeader
        }
        guard declared <= UInt32(maxMessageBytes) else {
            throw BridgeFramingError.messageTooLarge(Int(declared))
        }
        guard let body = try readExactly(Int(declared), from: handle, allowCleanEOF: false) else {
            throw BridgeFramingError.unexpectedEOF
        }
        return body
    }

    /// Writes one length-prefixed message body to `handle`.
    public static func writeMessage(_ body: Data, to handle: FileHandle) throws {
        let framed = try frame(body)
        try handle.write(contentsOf: framed)
    }

    private static func readExactly(_ count: Int, from handle: FileHandle, allowCleanEOF: Bool) throws -> Data? {
        var collected = Data()
        collected.reserveCapacity(count)
        while collected.count < count {
            let remaining = count - collected.count
            let chunk = try handle.read(upToCount: remaining)
            guard let chunk, !chunk.isEmpty else {
                if collected.isEmpty && allowCleanEOF {
                    return nil
                }
                throw BridgeFramingError.unexpectedEOF
            }
            collected.append(chunk)
        }
        return collected
    }
}
