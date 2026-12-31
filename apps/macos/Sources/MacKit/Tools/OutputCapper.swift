import Foundation

/// Caps large tool output (for example shell output) by keeping the head and
/// the tail around a marker. Works on UTF-8 bytes so multibyte characters are
/// never cut in half.
public enum OutputCapper {
    public static let defaultLimit = 64 * 1024
    public static let marker = "\n[truncated]\n"

    public static func cap(_ text: String, limit: Int = defaultLimit) -> String {
        var buffer = BoundedOutputBuffer(limit: limit, marker: marker)
        buffer.append(Data(text.utf8))
        return buffer.finalize()
    }

    static func validHead(_ data: Data) -> String {
        if data.isEmpty { return "" }
        if let text = String(data: data, encoding: .utf8) { return text }
        let maxTrim = min(3, data.count)
        if maxTrim > 0 {
            for trim in 1...maxTrim {
                let candidate = data.prefix(data.count - trim)
                if let text = String(data: candidate, encoding: .utf8) { return text }
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func validTail(_ data: Data) -> String {
        if data.isEmpty { return "" }
        if let text = String(data: data, encoding: .utf8) { return text }
        let maxSkip = min(3, data.count - 1)
        if maxSkip > 0 {
            for skip in 1...maxSkip {
                let candidate = data.dropFirst(skip)
                if let text = String(data: candidate, encoding: .utf8) { return text }
            }
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Accumulates a stream of bytes while retaining at most `limit` bytes of it:
/// half from the beginning and half from the end. Memory stays bounded even if
/// a command writes gigabytes, and `[truncated]` marks that bytes were dropped.
public struct BoundedOutputBuffer: Sendable {
    public let limit: Int
    public let marker: String
    private let keepLimit: Int
    private let headLimit: Int
    private let tailLimit: Int
    private var head = Data()
    private var tail = Data()
    public private(set) var totalBytes = 0

    public init(limit: Int = OutputCapper.defaultLimit, marker: String = OutputCapper.marker) {
        let safeLimit = max(limit, 16)
        let markerBytes = marker.utf8.count
        let keep = max(0, safeLimit - markerBytes)
        self.limit = safeLimit
        self.marker = marker
        self.keepLimit = keep
        self.headLimit = keep / 2
        self.tailLimit = keep - headLimit
    }

    public var isTruncated: Bool {
        totalBytes > keepLimit
    }

    public mutating func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        totalBytes += chunk.count
        var rest = chunk[...]
        if head.count < headLimit {
            let take = min(headLimit - head.count, rest.count)
            head.append(contentsOf: rest.prefix(take))
            rest = rest.dropFirst(take)
        }
        guard !rest.isEmpty, tailLimit > 0 else { return }
        tail.append(contentsOf: rest)
        if tail.count > tailLimit {
            tail = Data(tail.suffix(tailLimit))
        }
    }

    public func finalize() -> String {
        guard isTruncated else {
            var all = head
            all.append(tail)
            return String(decoding: all, as: UTF8.self)
        }
        return OutputCapper.validHead(head) + marker + OutputCapper.validTail(tail)
    }
}
