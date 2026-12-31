import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Pure geometry and clamps for paced pointer gestures.
public enum GestureGeometry {
    /// Number of move steps for a duration at roughly 60 Hz, bounded so a
    /// gesture can never flood the event tap or run too long.
    public static func steps(durationMs: Int, intervalMs: Int = 16) -> Int {
        let interval = max(4, intervalMs)
        let count = (max(0, durationMs) + interval / 2) / interval
        return min(max(count, 1), 400)
    }

    /// Positions after the origin along a straight line, excluding `from` and
    /// ending exactly at `to`. `steps` is clamped to 1...600.
    public static func interpolate(from: CGPoint, to: CGPoint, steps: Int) -> [CGPoint] {
        let count = min(max(steps, 1), 600)
        var points: [CGPoint] = []
        points.reserveCapacity(count)
        for index in 1...count {
            let progress = CGFloat(index) / CGFloat(count)
            let x = from.x + (to.x - from.x) * progress
            let y = from.y + (to.y - from.y) * progress
            points.append(CGPoint(x: x, y: y))
        }
        if let last = points.last, last != to {
            points[points.count - 1] = to
        }
        return points
    }

    public static func relativeTarget(from: CGPoint, dx: Double, dy: Double) -> CGPoint {
        CGPoint(x: from.x + CGFloat(dx), y: from.y + CGFloat(dy))
    }

    public static func clampDuration(
        _ value: Double?,
        fallback: Double,
        minimum: Double,
        maximum: Double
    ) -> Int {
        let raw = value ?? fallback
        guard raw.isFinite else { return Int(fallback) }
        return Int(min(max(raw, minimum), maximum).rounded())
    }

    public static func validatePoint(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite
            && abs(point.x) <= 1_000_000 && abs(point.y) <= 1_000_000
    }

    /// Parses `draw_stroke` points: an array of objects with finite `x`/`y`.
    public static func parsePoints(_ raw: Any?, maxPoints: Int = 500) -> [CGPoint]? {
        guard let array = raw as? [Any], array.count >= 2, array.count <= maxPoints else { return nil }
        var points: [CGPoint] = []
        points.reserveCapacity(array.count)
        for item in array {
            guard let dictionary = item as? [String: Any] else { return nil }
            let arguments = ToolArguments(dictionary)
            guard let x = arguments.number("x"), let y = arguments.number("y") else { return nil }
            let point = CGPoint(x: x, y: y)
            guard validatePoint(point) else { return nil }
            points.append(point)
        }
        return points
    }
}

/// A single held key or modifier key plus optional flags.
public struct HeldKeyChord: Equatable, Sendable {
    public let keyCode: CGKeyCode
    public let modifiers: KeyModifiers

    public init(keyCode: CGKeyCode, modifiers: KeyModifiers = []) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

/// Parses `ui_hold` keys: an ordinary key or chord from `KeyChordParser`, or a
/// lone modifier name held on its own (shift, ctrl, opt, cmd).
public enum HoldKeyParser {
    public static func parse(_ raw: String) -> HeldKeyChord? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let chord = KeyChordParser.parse(trimmed) {
            return HeldKeyChord(keyCode: chord.keyCode, modifiers: chord.modifiers)
        }
        switch trimmed.lowercased() {
        case "shift": return HeldKeyChord(keyCode: 56)
        case "ctrl", "control": return HeldKeyChord(keyCode: 59)
        case "opt", "option", "alt": return HeldKeyChord(keyCode: 58)
        case "cmd", "command": return HeldKeyChord(keyCode: 55)
        default: return nil
        }
    }
}

/// Controlled gestures: `ui_drag`, `ui_hold`, `ui_move_relative` and
/// `draw_stroke`. All pacing goes through `InputDriver`, checks cancellation
/// and focus loss between steps and releases every held input on exit.
@MainActor
public enum GestureTools {
    private static let dragDefaultMs: Double = 350
    private static let dragMinMs: Double = 50
    private static let dragMaxMs: Double = 5_000
    private static let holdDefaultMs: Double = 500
    private static let holdMinMs: Double = 20
    private static let holdMaxMs: Double = 10_000
    private static let strokeDefaultMs: Double = 250
    private static let strokeMinMs: Double = 50
    private static let strokeMaxMs: Double = 10_000

    // MARK: - ui_drag

    public static func drag(_ args: ToolArguments, store: ElementStore) async -> ToolResult {
        do {
            let from = try endpoint(
                args,
                xKey: "from_x",
                yKey: "from_y",
                targetKey: "from_target",
                store: store
            )
            let to = try endpoint(
                args,
                xKey: "to_x",
                yKey: "to_y",
                targetKey: "to_target",
                store: store
            )
            let requested = try args.optionalNumber("duration_ms")
            let duration = GestureGeometry.clampDuration(
                requested,
                fallback: dragDefaultMs,
                minimum: dragMinMs,
                maximum: dragMaxMs
            )
            try requireTrust()
            try requireNoSecureInput()
            let startPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let steps = GestureGeometry.steps(durationMs: duration)
            let points = GestureGeometry.interpolate(from: from, to: to, steps: steps)

            guard InputDriver.postMouseMove(to: from) else {
                throw ToolFailure(ToolErrorCode.failed, "The pointer could not be moved.")
            }
            guard await pause(15) else {
                throw ToolFailure(ToolErrorCode.cancelled, "The drag was cancelled.")
            }
            guard InputDriver.pressMouse(at: from, button: .left) else {
                throw ToolFailure(ToolErrorCode.failed, "The drag could not be started.")
            }
            var current = from
            var released = false
            defer {
                if !released {
                    _ = InputDriver.releaseMouse(at: current, button: .left)
                }
            }
            let stepSleep = max(1, duration / max(1, steps))
            for point in points {
                if Task.isCancelled {
                    InputDriver.releaseAllHeldInputs()
                    released = true
                    throw ToolFailure(ToolErrorCode.cancelled, "The drag was cancelled.")
                }
                if let startPID,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier != startPID {
                    InputDriver.releaseAllHeldInputs()
                    released = true
                    throw ToolFailure(ToolErrorCode.targetChanged, "The focused app changed during the drag.")
                }
                guard InputDriver.dragMouse(to: point, button: .left) else {
                    InputDriver.releaseAllHeldInputs()
                    released = true
                    throw ToolFailure(ToolErrorCode.failed, "The drag was interrupted.")
                }
                current = point
                guard await pause(stepSleep) else {
                    InputDriver.releaseAllHeldInputs()
                    released = true
                    throw ToolFailure(ToolErrorCode.cancelled, "The drag was cancelled.")
                }
            }
            guard InputDriver.releaseMouse(at: current, button: .left) else {
                released = true
                throw ToolFailure(ToolErrorCode.failed, "The drag could not be released cleanly.")
            }
            released = true
            if InputDriver.hasHeldInputs {
                InputDriver.releaseAllHeldInputs()
            }
            return ToolResults.success([
                "dragged": true,
                "from_x": Int(from.x.rounded()),
                "from_y": Int(from.y.rounded()),
                "to_x": Int(to.x.rounded()),
                "to_y": Int(to.y.rounded()),
            ], effect: .unknown(.none))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The drag failed.")
        }
    }

    // MARK: - ui_hold

    public static func hold(_ args: ToolArguments) async -> ToolResult {
        do {
            let hasKeys = args.has("keys")
            let hasX = args.has("x")
            let hasY = args.has("y")
            guard hasKeys != (hasX || hasY) else {
                throw ToolFailure(
                    ToolErrorCode.badArguments,
                    "Provide either 'keys' or both 'x' and 'y'."
                )
            }
            if hasX != hasY {
                throw ToolFailure(ToolErrorCode.badArguments, "Provide both 'x' and 'y'.")
            }
            let requested = try args.optionalNumber("duration_ms")
            let duration = GestureGeometry.clampDuration(
                requested,
                fallback: holdDefaultMs,
                minimum: holdMinMs,
                maximum: holdMaxMs
            )
            let parsedChord: HeldKeyChord?
            var parsedPoint: CGPoint?
            if hasKeys {
                let raw = try args.requiredString("keys")
                guard let chord = HoldKeyParser.parse(raw) else {
                    throw ToolFailure(ToolErrorCode.badArguments, "Unsupported key to hold.")
                }
                parsedChord = chord
            } else {
                let x = try args.requiredNumber("x")
                let y = try args.requiredNumber("y")
                let point = CGPoint(x: x, y: y)
                guard GestureGeometry.validatePoint(point) else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'x' and 'y' must be screen points.")
                }
                parsedPoint = point
                parsedChord = nil
            }
            try requireTrust()
            let startPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

            if let chord = parsedChord {
                try requireNoSecureInput()
                guard InputDriver.pressKey(chord.keyCode, modifiers: chord.modifiers) else {
                    throw ToolFailure(ToolErrorCode.failed, "The key could not be held.")
                }
                var released = false
                defer {
                    if !released {
                        _ = InputDriver.releaseKey(chord.keyCode, modifiers: chord.modifiers)
                    }
                }
                guard await pause(duration) else {
                    InputDriver.releaseAllHeldInputs()
                    released = true
                    throw ToolFailure(ToolErrorCode.cancelled, "The hold was cancelled.")
                }
                if Task.isCancelled {
                    InputDriver.releaseAllHeldInputs()
                    released = true
                    throw ToolFailure(ToolErrorCode.cancelled, "The hold was cancelled.")
                }
                if let startPID,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier != startPID {
                    InputDriver.releaseAllHeldInputs()
                    released = true
                    throw ToolFailure(ToolErrorCode.targetChanged, "The focused app changed during the hold.")
                }
                guard InputDriver.releaseKey(chord.keyCode, modifiers: chord.modifiers) else {
                    released = true
                    throw ToolFailure(ToolErrorCode.failed, "The key could not be released.")
                }
                released = true
                if InputDriver.hasHeldInputs {
                    InputDriver.releaseAllHeldInputs()
                }
                return ToolResults.success([
                    "held_ms": duration,
                    "released": !InputDriver.hasHeldInputs,
                ], effect: .unknown(.none))
            }

            guard let point = parsedPoint else {
                throw ToolFailure(ToolErrorCode.badArguments, "Provide both 'x' and 'y'.")
            }
            try requireNoSecureInput()
            guard InputDriver.postMouseMove(to: point) else {
                throw ToolFailure(ToolErrorCode.failed, "The pointer could not be moved.")
            }
            guard await pause(15) else {
                throw ToolFailure(ToolErrorCode.cancelled, "The hold was cancelled.")
            }
            guard InputDriver.pressMouse(at: point, button: .left) else {
                throw ToolFailure(ToolErrorCode.failed, "The mouse button could not be held.")
            }
            var released = false
            defer {
                if !released {
                    _ = InputDriver.releaseMouse(at: point, button: .left)
                }
            }
            guard await pause(duration) else {
                InputDriver.releaseAllHeldInputs()
                released = true
                throw ToolFailure(ToolErrorCode.cancelled, "The hold was cancelled.")
            }
            if Task.isCancelled {
                InputDriver.releaseAllHeldInputs()
                released = true
                throw ToolFailure(ToolErrorCode.cancelled, "The hold was cancelled.")
            }
            if let startPID,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != startPID {
                InputDriver.releaseAllHeldInputs()
                released = true
                throw ToolFailure(ToolErrorCode.targetChanged, "The focused app changed during the hold.")
            }
            guard InputDriver.releaseMouse(at: point, button: .left) else {
                released = true
                throw ToolFailure(ToolErrorCode.failed, "The mouse button could not be released.")
            }
            released = true
            if InputDriver.hasHeldInputs {
                InputDriver.releaseAllHeldInputs()
            }
            return ToolResults.success([
                "held_ms": duration,
                "released": !InputDriver.hasHeldInputs,
            ], effect: .unknown(.none))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The hold failed.")
        }
    }

    // MARK: - ui_move_relative

    public static func moveRelative(_ args: ToolArguments) -> ToolResult {
        do {
            let dx = try args.requiredNumber("dx")
            let dy = try args.requiredNumber("dy")
            guard abs(dx) <= 10_000, abs(dy) <= 10_000 else {
                throw ToolFailure(ToolErrorCode.badArguments, "'dx' and 'dy' must be at most 10000 points.")
            }
            try requireTrust()
            let current = InputDriver.currentPointerLocation()
            let target = GestureGeometry.relativeTarget(from: current, dx: dx, dy: dy)
            guard GestureGeometry.validatePoint(target) else {
                throw ToolFailure(ToolErrorCode.badArguments, "The resulting pointer position is off screen.")
            }
            guard InputDriver.postMouseMove(to: target) else {
                throw ToolFailure(ToolErrorCode.failed, "The pointer could not be moved.")
            }
            return ToolResults.success([
                "moved": true,
                "x": Int(target.x.rounded()),
                "y": Int(target.y.rounded()),
            ])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The pointer could not be moved.")
        }
    }

    // MARK: - draw_stroke

    public static func drawStroke(_ args: ToolArguments) async -> ToolResult {
        do {
            guard let points = GestureGeometry.parsePoints(args.raw["points"]) else {
                throw ToolFailure(
                    ToolErrorCode.badArguments,
                    "'points' must be an array of 2 to 500 objects with x and y."
                )
            }
            let requested = try args.optionalNumber("duration_ms")
            let fallback = min(max(Double(points.count * 8), strokeDefaultMs), strokeMaxMs)
            let duration = GestureGeometry.clampDuration(
                requested,
                fallback: fallback,
                minimum: strokeMinMs,
                maximum: strokeMaxMs
            )
            try requireTrust()
            try requireNoSecureInput()
            let segments = points.count - 1
            let totalSteps = min(max(GestureGeometry.steps(durationMs: duration), segments * 2), 500)
            let startPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

            guard let first = points.first else {
                throw ToolFailure(ToolErrorCode.badArguments, "'points' needs at least two points.")
            }
            guard InputDriver.postMouseMove(to: first) else {
                throw ToolFailure(ToolErrorCode.failed, "The stroke could not be started.")
            }
            guard await pause(12) else {
                throw ToolFailure(ToolErrorCode.cancelled, "The stroke was cancelled.")
            }
            guard InputDriver.pressMouse(at: first, button: .left) else {
                throw ToolFailure(ToolErrorCode.failed, "The stroke could not be started.")
            }
            var current = first
            var released = false
            defer {
                if !released {
                    _ = InputDriver.releaseMouse(at: current, button: .left)
                }
            }

            var remaining = totalSteps
            let stepSleep = max(1, duration / max(1, totalSteps))
            for index in 0..<segments {
                let from = points[index]
                let to = points[index + 1]
                let segmentsLeft = segments - index
                let steps = max(1, remaining / segmentsLeft)
                remaining = max(1, remaining - steps)
                for point in GestureGeometry.interpolate(from: from, to: to, steps: steps) {
                    if Task.isCancelled {
                        InputDriver.releaseAllHeldInputs()
                        released = true
                        throw ToolFailure(ToolErrorCode.cancelled, "The stroke was cancelled.")
                    }
                    if let startPID,
                       NSWorkspace.shared.frontmostApplication?.processIdentifier != startPID {
                        InputDriver.releaseAllHeldInputs()
                        released = true
                        throw ToolFailure(ToolErrorCode.targetChanged, "The focused app changed during the stroke.")
                    }
                    guard InputDriver.dragMouse(to: point, button: .left) else {
                        InputDriver.releaseAllHeldInputs()
                        released = true
                        throw ToolFailure(ToolErrorCode.failed, "The stroke was interrupted.")
                    }
                    current = point
                    guard await pause(stepSleep) else {
                        InputDriver.releaseAllHeldInputs()
                        released = true
                        throw ToolFailure(ToolErrorCode.cancelled, "The stroke was cancelled.")
                    }
                }
            }
            guard InputDriver.releaseMouse(at: current, button: .left) else {
                released = true
                throw ToolFailure(ToolErrorCode.failed, "The stroke could not be released cleanly.")
            }
            released = true
            if InputDriver.hasHeldInputs {
                InputDriver.releaseAllHeldInputs()
            }
            return ToolResults.success([
                "stroked": true,
                "points": points.count,
                "duration_ms": duration,
            ], effect: .unknown(.none))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The stroke failed.")
        }
    }

    // MARK: - Helpers

    private static func endpoint(
        _ args: ToolArguments,
        xKey: String,
        yKey: String,
        targetKey: String,
        store: ElementStore
    ) throws -> CGPoint {
        if let target = try args.optionalString(targetKey), !target.isEmpty {
            guard let entry = store.resolve(target) else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "No element matches \(target). Read the screen again.")
            }
            if entry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Dragging from a secure field is not allowed.")
            }
            let point = CGPoint(x: entry.frame.midX, y: entry.frame.midY)
            guard GestureGeometry.validatePoint(point) else {
                throw ToolFailure(ToolErrorCode.badArguments, "The target is off screen.")
            }
            return point
        }
        let x = try args.requiredNumber(xKey)
        let y = try args.requiredNumber(yKey)
        let point = CGPoint(x: x, y: y)
        guard GestureGeometry.validatePoint(point) else {
            throw ToolFailure(ToolErrorCode.badArguments, "'\(xKey)' and '\(yKey)' must be screen points.")
        }
        return point
    }

    /// Pauses for `ms`; returns false when the task was cancelled.
    private static func pause(_ ms: Int) async -> Bool {
        if Task.isCancelled { return false }
        guard ms > 0 else { return true }
        do {
            try await Task.sleep(for: .milliseconds(ms))
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    private static func requireTrust() throws {
        guard AX.isTrusted else {
            throw ToolFailure(
                ToolErrorCode.accessibilityDenied,
                "Accessibility permission is off. Allow Mac in System Settings › Privacy & Security › Accessibility."
            )
        }
    }

    private static func requireNoSecureInput() throws {
        if InputDriver.isSecureEventInputEnabled {
            throw ToolFailure(ToolErrorCode.secureField, "Secure keyboard entry is active; input is not allowed.")
        }
    }
}
