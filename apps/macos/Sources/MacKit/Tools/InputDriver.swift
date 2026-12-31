import AppKit
import Carbon
import CoreGraphics
import Foundation

public enum ScrollDirection: String, CaseIterable, Sendable {
    case up
    case down
    case left
    case right
}

/// Splits text into chunks of at most `limit` UTF-16 code units without ever
/// separating a surrogate pair. Keeps each Core Graphics keyboard event small
/// enough for every app to accept.
public enum TextChunker {
    public static let chunkLimit = 20

    public static func chunks(_ text: String, limit: Int = chunkLimit) -> [String] {
        let safeLimit = max(2, limit)
        var result: [String] = []
        var current: [UInt16] = []
        current.reserveCapacity(safeLimit + 1)

        func flush() {
            guard !current.isEmpty else { return }
            result.append(String(decoding: current, as: UTF16.self))
            current.removeAll(keepingCapacity: true)
        }

        for unit in text.utf16 {
            let isHighSurrogate = (0xD800...0xDBFF).contains(unit)
            if current.count >= safeLimit { flush() }
            if isHighSurrogate && current.count == safeLimit - 1 {
                // The low surrogate that follows would push the chunk over the
                // limit, so start a fresh chunk with the pair.
                flush()
            }
            current.append(unit)
        }
        flush()
        return result
    }
}

/// Posts mouse and keyboard events at the HID tap in global top-left points.
/// Callers check Accessibility trust before using it.
public enum InputDriver {
    // Created per event so no non-Sendable state is shared across threads.
    private static var source: CGEventSource? {
        CGEventSource(stateID: .hidSystemState)
    }

    public static var isSecureEventInputEnabled: Bool {
        IsSecureEventInputEnabled()
    }

    public static func postMouseMove(to point: CGPoint) -> Bool {
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { return false }
        event.post(tap: .cghidEventTap)
        return true
    }

    public static func click(at point: CGPoint, clicks: Int = 1) -> Bool {
        let count = max(1, min(clicks, 2))
        guard postMouseMove(to: point) else { return false }
        usleep(20_000)
        for index in 1...count {
            guard let down = CGEvent(
                mouseEventSource: source,
                mouseType: .leftMouseDown,
                mouseCursorPosition: point,
                mouseButton: .left
            ), let up = CGEvent(
                mouseEventSource: source,
                mouseType: .leftMouseUp,
                mouseCursorPosition: point,
                mouseButton: .left
            ) else { return false }
            let clickState = Int64(index)
            down.setIntegerValueField(.mouseEventClickState, value: clickState)
            up.setIntegerValueField(.mouseEventClickState, value: clickState)
            down.post(tap: .cghidEventTap)
            usleep(15_000)
            up.post(tap: .cghidEventTap)
            if index < count {
                usleep(40_000)
            }
        }
        return true
    }

    public static func scroll(direction: ScrollDirection, amount: Int) -> Bool {
        let lines = max(1, min(amount, 100))
        var vertical = 0
        var horizontal = 0
        switch direction {
        case .up: vertical = lines
        case .down: vertical = -lines
        case .left: horizontal = -lines
        case .right: horizontal = lines
        }
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .line,
            wheelCount: 2,
            wheel1: Int32(vertical),
            wheel2: Int32(horizontal),
            wheel3: 0
        ) else { return false }
        if let mouseLocation = CGEvent(source: nil)?.location {
            event.location = mouseLocation
        }
        event.post(tap: .cghidEventTap)
        return true
    }

    public static func send(_ chord: KeyChord) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: false) else {
            return false
        }
        let flags = chord.modifiers.cgFlags
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        usleep(8_000)
        up.post(tap: .cghidEventTap)
        return true
    }

    /// Types text as Unicode keyboard events, chunked to stay reliable in
    /// every app.
    public static func typeText(_ text: String) async -> Bool {
        let chunks = TextChunker.chunks(text)
        guard !chunks.isEmpty else { return true }
        for (index, chunk) in chunks.enumerated() {
            guard postUnicodeChunk(chunk) else { return false }
            if index < chunks.count - 1 {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        return true
    }

    private static func postUnicodeChunk(_ chunk: String) -> Bool {
        let units = Array(chunk.utf16)
        guard !units.isEmpty else { return true }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            return false
        }
        units.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}
