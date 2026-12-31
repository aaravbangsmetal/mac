import CMacCore
import Darwin
import Foundation

/// JSON encoding and decoding across the C ABI. Kept free of UI so checks can
/// exercise it without starting the engine.
public enum CoreWire {
    public static func encode(_ message: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(message) else { return nil }
        return try? JSONSerialization.data(
            withJSONObject: message,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    public static func decode(_ data: Data) -> RawMessage? {
        var trimmed = data
        while let last = trimmed.last,
              last == 0 || last == 0x0A || last == 0x0D || last == 0x20 || last == 0x09 {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: trimmed, options: []),
              let dictionary = object as? [String: Any] else {
            return nil
        }
        return RawMessage(dictionary)
    }

    public static func decode(cString: UnsafePointer<CChar>, length: Int) -> RawMessage? {
        let count = length > 0 ? length : Int(strlen(cString))
        guard count > 0 else { return nil }
        let data = Data(bytes: cString, count: count)
        return decode(data)
    }
}

/// Owns the opaque engine pointer while the reader thread runs. The pointer is
/// only touched by `CoreClient` sends (which the C ABI allows from any thread)
/// and by the single reader thread that finally destroys it.
private final class CoreHandle: @unchecked Sendable {
    let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }
}

/// Cross-thread stop signal. A lock keeps the flag safe to read from the reader
/// thread while the main actor sets it.
private final class CoreStopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

/// Thin Swift wrapper around the engine's C ABI.
///
/// Sends are short JSON copies and never wait for network or model work. One
/// dedicated background thread blocks in `mac_core_wait` and hops decoded
/// events onto the main actor. Message content is never logged.
@MainActor
public final class CoreClient {
    /// Called on the main actor for every decoded engine event.
    public var onEvent: ((RawMessage) -> Void)?

    private var handle: CoreHandle?
    private var stopFlag: CoreStopFlag?
    private var thread: Thread?

    public init() {}

    /// Engine version string reported by `mac_core_version`.
    public static var version: String {
        guard let pointer = mac_core_version() else { return "" }
        return String(cString: pointer)
    }

    public var isRunning: Bool { handle != nil }

    public func start() {
        guard handle == nil else { return }
        guard let pointer = mac_core_create() else { return }
        let handle = CoreHandle(pointer)
        let flag = CoreStopFlag()
        self.handle = handle
        self.stopFlag = flag
        let deliver: @Sendable (RawMessage) -> Void = { [weak self] message in
            Task { @MainActor in
                self?.onEvent?(message)
            }
        }
        let thread = Thread {
            CoreClient.readerLoop(handle: handle, flag: flag, deliver: deliver)
        }
        thread.name = "MacCoreReader"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
    }

    /// Stops event delivery. The reader thread exits within one wait timeout
    /// and destroys the engine on its way out, so `stop` never blocks the main
    /// thread and never frees memory the reader might still be reading.
    public func stop() {
        stopFlag?.stop()
        stopFlag = nil
        handle = nil
        thread = nil
    }

    /// Sends one protocol message. Encoding happens here so callers can pass a
    /// plain dictionary; invalid payloads are dropped instead of trapping.
    public func send(_ message: [String: Any]) {
        guard let handle, let data = CoreWire.encode(message) else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return }
            _ = mac_core_send(handle.pointer, base, data.count)
        }
    }

    private nonisolated static func readerLoop(
        handle: CoreHandle,
        flag: CoreStopFlag,
        deliver: @escaping @Sendable (RawMessage) -> Void
    ) {
        while !flag.isStopped {
            var length = 0
            guard let buffer = mac_core_wait(handle.pointer, 500, &length) else { continue }
            let message = CoreWire.decode(cString: UnsafePointer(buffer), length: length)
            mac_core_free(buffer)
            if let message, !flag.isStopped {
                deliver(message)
            }
        }
        mac_core_destroy(handle.pointer)
    }
}
