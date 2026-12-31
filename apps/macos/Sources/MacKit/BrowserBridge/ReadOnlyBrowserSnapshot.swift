import Foundation

/// Point-in-time browser geometry. Controls carry no identifiers that could
/// be replayed against a later document or passed to a browser action.
public struct ReadOnlyBrowserSnapshot: Decodable, Sendable {
    public struct Control: Decodable, Sendable {
        public enum Kind: String, Decodable, Sendable {
            case button, a, summary
        }

        public let kind: Kind
        public let x: Int
        public let y: Int
        public let width: Int
        public let height: Int
    }

    public let origin: String
    public let controls: [Control]

    private static let maxFrameBytes: UInt32 = 32 * 1024

    private struct Envelope: Decodable {
        let version: Int
        let type: String
        let snapshot: ReadOnlyBrowserSnapshot
    }

    /// Reads one Chromium native messaging frame from caller-owned streams.
    /// Call off the main actor because the streams can block. The caller owns
    /// transport authorization and lifecycle. This receiver does no launching,
    /// storage, logging, or browser command dispatch.
    ///
    /// EOF returns nil. A complete but unsupported envelope gets a fixed error
    /// reply and returns nil. Invalid framing and I/O errors propagate.
    public static func receive(read input: FileHandle, write output: FileHandle) throws -> Self? {
        guard let body = try NativeMessagingCodec.readMessage(from: input, limit: maxFrameBytes) else {
            return nil
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: body),
              envelope.version == 1,
              envelope.type == "snapshot",
              envelope.snapshot.isValid else {
            let reply = NativeMessagingHost.failure(code: "bad_snapshot", message: "Invalid read-only snapshot.")
            try NativeMessagingCodec.writeMessage(NativeMessagingCodec.encode(reply), to: output)
            return nil
        }

        try NativeMessagingCodec.writeMessage(NativeMessagingCodec.encode(NativeMessagingHost.success()), to: output)
        return envelope.snapshot
    }

    private var isValid: Bool {
        guard origin.utf8.count <= 512,
              let url = URLComponents(string: origin),
              url.scheme == "http" || url.scheme == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              url.percentEncodedPath.isEmpty, url.query == nil, url.fragment == nil,
              controls.count <= 100 else {
            return false
        }

        let position = -10_000_000...10_000_000
        let dimension = 1...10_000_000
        return controls.allSatisfy {
            position.contains($0.x) && position.contains($0.y)
                && dimension.contains($0.width) && dimension.contains($0.height)
        }
    }
}
