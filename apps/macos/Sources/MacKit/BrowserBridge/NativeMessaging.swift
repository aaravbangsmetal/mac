import Foundation

public enum NativeMessagingError: Error, Equatable, CustomStringConvertible, Sendable {
    case messageTooLarge(Int)
    case invalidLengthHeader
    case unexpectedEOF

    public var description: String {
        switch self {
        case .messageTooLarge(let size):
            return "Native message of \(size) bytes exceeds the limit."
        case .invalidLengthHeader:
            return "Native message length header is invalid."
        case .unexpectedEOF:
            return "Native message ended before its declared length."
        }
    }
}

/// Wire codec for Chrome native messaging: a 4-byte little-endian length
/// prefix followed by one UTF-8 JSON object. `encode` produces the JSON body;
/// `writeMessage` adds the prefix and `readMessage` strips it again.
public enum NativeMessagingCodec {
    public static let maxMessageBytes = 8 * 1024 * 1024
    public static let headerBytes = 4

    /// Encodes a JSON object as UTF-8 body bytes, capped at 8 MB.
    public static func encode(_ object: [String: Any]) throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: object, options: [])
        guard body.count <= maxMessageBytes else {
            throw NativeMessagingError.messageTooLarge(body.count)
        }
        return body
    }

    /// Decodes a 4-byte little-endian length header. Returns 0 for short input.
    public static func decodeLength(_ header: Data) -> UInt32 {
        let bytes = Array(header.prefix(headerBytes))
        guard bytes.count == headerBytes else {
            return 0
        }
        return UInt32(bytes[0])
            | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16)
            | (UInt32(bytes[3]) << 24)
    }

    /// Reads one message body. Returns `nil` on clean EOF at a message
    /// boundary and throws on a short header, truncated body or oversized
    /// declared length.
    public static func readMessage(from handle: FileHandle) throws -> Data? {
        try readMessage(from: handle, limit: UInt32(maxMessageBytes))
    }

    static func readMessage(from handle: FileHandle, limit: UInt32) throws -> Data? {
        guard let header = try readExactly(headerBytes, from: handle, allowCleanEOF: true) else {
            return nil
        }
        let declared = decodeLength(header)
        guard declared > 0 else {
            throw NativeMessagingError.invalidLengthHeader
        }
        guard declared <= limit else {
            throw NativeMessagingError.messageTooLarge(Int(declared))
        }
        guard let body = try readExactly(Int(declared), from: handle, allowCleanEOF: false) else {
            throw NativeMessagingError.unexpectedEOF
        }
        return body
    }

    /// Writes one length-prefixed message body to `handle`.
    public static func writeMessage(_ data: Data, to handle: FileHandle) throws {
        guard data.count <= maxMessageBytes else {
            throw NativeMessagingError.messageTooLarge(data.count)
        }
        let length = UInt32(data.count)
        var frame = Data(capacity: headerBytes + data.count)
        frame.append(UInt8(length & 0xFF))
        frame.append(UInt8((length >> 8) & 0xFF))
        frame.append(UInt8((length >> 16) & 0xFF))
        frame.append(UInt8((length >> 24) & 0xFF))
        frame.append(data)
        try handle.write(contentsOf: frame)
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
                throw NativeMessagingError.unexpectedEOF
            }
            collected.append(chunk)
        }
        return collected
    }
}
