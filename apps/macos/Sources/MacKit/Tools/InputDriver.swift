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
/// separating a Character (extended grapheme cluster). Multi-scalar emoji such
/// as flags, skin tones or ZWJ sequences stay intact; a single cluster larger
/// than `limit` is emitted whole in its own chunk so it is never corrupted.
/// Keeps each Core Graphics keyboard event small enough for every app.
public enum TextChunker {
    public static let chunkLimit = 20

    public static func chunks(_ text: String, limit: Int = chunkLimit) -> [String] {
        let safeLimit = max(2, limit)
        var result: [String] = []
        var current = ""
        var currentUnits = 0

        for character in text {
            let units = String(character).utf16.count
            if currentUnits > 0 && currentUnits + units > safeLimit {
                result.append(current)
                current = ""
                currentUnits = 0
            }
            current.append(character)
            currentUnits += units
            if currentUnits >= safeLimit {
                result.append(current)
                current = ""
                currentUnits = 0
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }
}

/// Which mouse buttons may be held. Raw values match CGMouseButton.
public enum MouseHoldButton: Int32, Sendable, CaseIterable {
    case left = 0
    case right = 1
    case middle = 2

    var downType: CGEventType {
        switch self {
        case .left: return .leftMouseDown
        case .right: return .rightMouseDown
        case .middle: return .otherMouseDown
        }
    }

    var upType: CGEventType {
        switch self {
        case .left: return .leftMouseUp
        case .right: return .rightMouseUp
        case .middle: return .otherMouseUp
        }
    }

    var dragType: CGEventType {
        switch self {
        case .left: return .leftMouseDragged
        case .right: return .rightMouseDragged
        case .middle: return .otherMouseDragged
        }
    }

    var cgButton: CGMouseButton {
        switch self {
        case .left: return .left
        case .right: return .right
        case .middle: return .center
        }
    }
}

/// Pure tracking of inputs currently held down. Kept separate from Core
/// Graphics so release behaviour can be tested without posting events.
public struct HeldInputTracker: Equatable, Sendable {
    public private(set) var heldKeys: Set<CGKeyCode> = []
    public private(set) var heldButtons: Set<Int32> = []

    public init() {}

    public var hasHeldInputs: Bool {
        !heldKeys.isEmpty || !heldButtons.isEmpty
    }

    public mutating func pressKey(_ code: CGKeyCode) {
        heldKeys.insert(code)
    }

    public mutating func releaseKey(_ code: CGKeyCode) {
        heldKeys.remove(code)
    }

    public mutating func pressButton(_ button: MouseHoldButton) {
        heldButtons.insert(button.rawValue)
    }

    public mutating func releaseButton(_ button: MouseHoldButton) {
        heldButtons.remove(button.rawValue)
    }

    /// Returns everything that still needs a release event in a stable order
    /// (keys ascending, buttons ascending) and clears the tracker.
    public mutating func releaseAll() -> HeldReleasePlan {
        let plan = HeldReleasePlan(
            keys: heldKeys.sorted(),
            buttons: heldButtons.sorted()
        )
        heldKeys.removeAll()
        heldButtons.removeAll()
        return plan
    }
}

public struct HeldReleasePlan: Equatable, Sendable {
    public let keys: [CGKeyCode]
    public let buttons: [Int32]

    public init(keys: [CGKeyCode] = [], buttons: [Int32] = []) {
        self.keys = keys
        self.buttons = buttons
    }

    public var isEmpty: Bool {
        keys.isEmpty && buttons.isEmpty
    }

    public var count: Int {
        keys.count + buttons.count
    }
}

/// Pure decision for user interruption during synthetic input. Input is only
/// considered interrupted when a real mouse or keyboard event arrived after
/// our last posted event, or the pointer moved away from where we left it.
/// A grace period absorbs the system delivering our own just-posted events.
public enum InputInterruptionPolicy {
    /// Our own echo arrives at or after our post time, so a foreign event is
    /// one whose age is measurably younger than the time since our last post.
    public static let eventToleranceSeconds: Double = 0.0005
    public static let pointerTolerance: Double = 3

    public static func interrupted(
        now: Double,
        ownEventAt: Double,
        newestForeignEventAge: Double?,
        pointerDistance: Double?
    ) -> Bool {
        guard ownEventAt > 0 else { return false }
        let elapsed = max(0, now - ownEventAt)
        if let age = newestForeignEventAge, age.isFinite, age >= 0,
           age < elapsed - eventToleranceSeconds {
            return true
        }
        if let pointerDistance, pointerDistance > pointerTolerance {
            return true
        }
        return false
    }
}

/// Single cancellable input owner. Posts mouse and keyboard events at the HID
/// tap in global top-left points, remembers any key or button still held and
/// releases every one on cancellation, error, focus loss or stop. Callers
/// check Accessibility trust before using it.
@MainActor
public enum InputDriver {
    private static var held = HeldInputTracker()
    private static var ownEventAt: Double = 0
    private static var programmaticPointer: CGPoint?

    private static func markOwnEvent(pointer: CGPoint? = nil) {
        ownEventAt = ProcessInfo.processInfo.systemUptime
        if let pointer { programmaticPointer = pointer }
    }

    /// True when a real user mouse or keyboard event arrived after our last
    /// posted event, or the user moved the pointer. Long input loops check
    /// this before every step and stop instead of fighting the user.
    public static func userInterruptionDetected() -> Bool {
        guard ownEventAt > 0 else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let types: [CGEventType] = [
            .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown,
            .otherMouseDown, .leftMouseDragged, .rightMouseDragged,
            .otherMouseDragged, .scrollWheel, .mouseMoved,
        ]
        var newest: Double?
        for type in types {
            let age = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            if age.isFinite, age >= 0, age < 60 {
                newest = min(newest ?? age, age)
            }
        }
        var distance: Double?
        if let expected = programmaticPointer {
            let current = currentPointerLocation()
            distance = hypot(Double(current.x - expected.x), Double(current.y - expected.y))
        }
        return InputInterruptionPolicy.interrupted(
            now: now,
            ownEventAt: ownEventAt,
            newestForeignEventAge: newest,
            pointerDistance: distance
        )
    }

    // Created per event so no non-Sendable state is shared across threads.
    private static var source: CGEventSource? {
        CGEventSource(stateID: .hidSystemState)
    }

    public static var isSecureEventInputEnabled: Bool {
        IsSecureEventInputEnabled()
    }

    public static var heldInputs: HeldInputTracker { held }

    public static var hasHeldInputs: Bool { held.hasHeldInputs }

    public static func currentPointerLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    public static func postMouseMove(to point: CGPoint) -> Bool {
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { return false }
        event.post(tap: .cghidEventTap)
        markOwnEvent(pointer: point)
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
        markOwnEvent(pointer: point)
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
        markOwnEvent()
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
        markOwnEvent()
        return true
    }

    /// Types text as Unicode keyboard events, chunked to stay reliable in
    /// every app. Returns false without posting more chunks when cancelled.
    public static func typeText(_ text: String) async -> Bool {
        let chunks = TextChunker.chunks(text)
        guard !chunks.isEmpty else { return true }
        for (index, chunk) in chunks.enumerated() {
            if Task.isCancelled || userInterruptionDetected() { return false }
            guard postUnicodeChunk(chunk) else { return false }
            if index < chunks.count - 1 {
                do {
                    try await Task.sleep(for: .milliseconds(2))
                } catch {
                    return false
                }
            }
        }
        return !Task.isCancelled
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
        markOwnEvent()
        return true
    }

    // MARK: - Held inputs

    @discardableResult
    public static func pressKey(_ code: CGKeyCode, modifiers: KeyModifiers = []) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true) else {
            return false
        }
        down.flags = modifiers.cgFlags
        down.post(tap: .cghidEventTap)
        held.pressKey(code)
        markOwnEvent()
        return true
    }

    @discardableResult
    public static func releaseKey(_ code: CGKeyCode, modifiers: KeyModifiers = []) -> Bool {
        held.releaseKey(code)
        guard let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            return false
        }
        up.flags = modifiers.cgFlags
        up.post(tap: .cghidEventTap)
        markOwnEvent()
        return true
    }

    @discardableResult
    public static func pressMouse(at point: CGPoint, button: MouseHoldButton = .left) -> Bool {
        guard let down = CGEvent(
            mouseEventSource: source,
            mouseType: button.downType,
            mouseCursorPosition: point,
            mouseButton: button.cgButton
        ) else { return false }
        down.post(tap: .cghidEventTap)
        held.pressButton(button)
        markOwnEvent(pointer: point)
        return true
    }

    @discardableResult
    public static func releaseMouse(at point: CGPoint, button: MouseHoldButton = .left) -> Bool {
        held.releaseButton(button)
        guard let up = CGEvent(
            mouseEventSource: source,
            mouseType: button.upType,
            mouseCursorPosition: point,
            mouseButton: button.cgButton
        ) else { return false }
        up.post(tap: .cghidEventTap)
        markOwnEvent(pointer: point)
        return true
    }

    @discardableResult
    public static func dragMouse(to point: CGPoint, button: MouseHoldButton = .left) -> Bool {
        guard let drag = CGEvent(
            mouseEventSource: source,
            mouseType: button.dragType,
            mouseCursorPosition: point,
            mouseButton: button.cgButton
        ) else { return false }
        drag.post(tap: .cghidEventTap)
        markOwnEvent(pointer: point)
        return true
    }

    /// Releases every key and mouse button still held. Safe to call at any
    /// time (interrupt, session stop, error, focus loss). Returns how many
    /// release events were posted.
    @discardableResult
    public static func releaseAllHeldInputs() -> Int {
        let plan = held.releaseAll()
        guard !plan.isEmpty else { return 0 }
        let location = currentPointerLocation()
        for code in plan.keys {
            if let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) {
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
        }
        for raw in plan.buttons {
            let button = MouseHoldButton(rawValue: raw) ?? .left
            if let up = CGEvent(
                mouseEventSource: source,
                mouseType: button.upType,
                mouseCursorPosition: location,
                mouseButton: button.cgButton
            ) {
                up.post(tap: .cghidEventTap)
            }
        }
        if plan.count > 0 { markOwnEvent() }
        return plan.count
    }
}
