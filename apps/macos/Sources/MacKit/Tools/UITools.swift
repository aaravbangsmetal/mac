import AppKit
import Carbon
import CoreGraphics
import Foundation

/// The `ui_*` tools. Targeted actions resolve `#N` against the ElementStore;
/// keyboard input is verified against the app from the last read and refuses
/// secure fields. Coordinates are global top-left points.
@MainActor
public final class UITools {
    private let store: ElementStore

    public init(store: ElementStore) {
        self.store = store
    }

    // MARK: - ui_click

    public func click(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            if args.has("target") {
                let target = try args.requiredString("target")
                let entry = try resolveEntry(target)
                if AX.perform(AX.pressAction, on: entry.element) {
                    return ToolResults.success(["changed": true])
                }
                let point = CGPoint(x: entry.frame.midX, y: entry.frame.midY)
                try requireFrontmostMatchesLastRead()
                guard InputDriver.click(at: point) else {
                    throw ToolFailure(ToolErrorCode.failed, "The click could not be sent.")
                }
                return ToolResults.success([
                    "changed": true,
                    "x": Int(point.x.rounded()),
                    "y": Int(point.y.rounded()),
                ])
            }
            let x = try args.requiredNumber("x")
            let y = try args.requiredNumber("y")
            try validatePoint(x: x, y: y)
            let point = CGPoint(x: x, y: y)
            guard InputDriver.click(at: point) else {
                throw ToolFailure(ToolErrorCode.failed, "The click could not be sent.")
            }
            return ToolResults.success([
                "changed": true,
                "x": Int(point.x.rounded()),
                "y": Int(point.y.rounded()),
            ])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The click failed.")
        }
    }

    // MARK: - ui_press

    public func press(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            let target = try args.requiredString("target")
            let entry = try resolveEntry(target)
            if entry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Pressing a secure field is not allowed.")
            }
            if AX.perform(AX.pressAction, on: entry.element) {
                return ToolResults.success(["changed": true])
            }
            let point = CGPoint(x: entry.frame.midX, y: entry.frame.midY)
            try requireFrontmostMatchesLastRead()
            guard InputDriver.click(at: point) else {
                throw ToolFailure(ToolErrorCode.failed, "The press could not be sent.")
            }
            return ToolResults.success(["changed": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The press failed.")
        }
    }

    // MARK: - ui_focus

    public func focus(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            let target = try args.requiredString("target")
            let entry = try resolveEntry(target)
            let focused = focusEntry(entry)
            return ToolResults.success(["focused": focused])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The element could not be focused.")
        }
    }

    // MARK: - ui_type

    public func type(_ args: ToolArguments) async -> ToolResult {
        do {
            try requireTrust()
            guard let text = args.string("text") else {
                throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid 'text'.")
            }
            let replace = args.bool("replace") ?? false
            let enter = args.bool("enter") ?? false

            var targetEntry: ElementStore.Entry?
            if let target = try args.optionalString("target") {
                let entry = try resolveEntry(target)
                if entry.isSecure {
                    throw ToolFailure(ToolErrorCode.secureField, "Typing into a secure field is not allowed.")
                }
                guard focusEntry(entry) else {
                    throw ToolFailure(ToolErrorCode.failed, "The target field could not be focused.")
                }
                targetEntry = entry
                try await Task.sleep(for: .milliseconds(40))
            }

            try requireFrontmostMatchesLastRead()
            try requireNoSecureInput()
            if let targetEntry, targetEntry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Typing into a secure field is not allowed.")
            }

            if replace {
                guard InputDriver.send(KeyChord(keyCode: CGKeyCode(kVK_ANSI_A), modifiers: .command)) else {
                    throw ToolFailure(ToolErrorCode.failed, "Select all could not be sent.")
                }
                try await Task.sleep(for: .milliseconds(30))
            }

            if text.isEmpty {
                if replace {
                    guard InputDriver.send(KeyChord(keyCode: 51)) else {
                        throw ToolFailure(ToolErrorCode.failed, "The delete key could not be sent.")
                    }
                }
            } else {
                guard await InputDriver.typeText(text) else {
                    throw ToolFailure(ToolErrorCode.failed, "Typing could not be sent.")
                }
            }

            if enter {
                try await Task.sleep(for: .milliseconds(20))
                guard InputDriver.send(KeyChord(keyCode: 36)) else {
                    throw ToolFailure(ToolErrorCode.failed, "The return key could not be sent.")
                }
            }
            return ToolResults.success(["changed": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "Typing failed.")
        }
    }

    // MARK: - ui_keys

    public func keys(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            let raw = try args.requiredString("keys")
            guard let chord = KeyChordParser.parse(raw) else {
                throw ToolFailure(ToolErrorCode.badArguments, "Unsupported key combination.")
            }
            try requireFrontmostMatchesLastRead()
            try requireNoSecureInput()
            guard InputDriver.send(chord) else {
                throw ToolFailure(ToolErrorCode.failed, "The keys could not be sent.")
            }
            return ToolResults.success(["changed": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The keys could not be sent.")
        }
    }

    // MARK: - ui_set_value

    public func setValue(_ args: ToolArguments) async -> ToolResult {
        do {
            try requireTrust()
            let target = try args.requiredString("target")
            let value = try args.requiredString("value", allowEmpty: true)
            let entry = try resolveEntry(target)
            if entry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Changing a secure field is not allowed.")
            }
            if AX.setString(entry.element, AX.valueAttr, value) {
                return ToolResults.success(["changed": true])
            }

            guard focusEntry(entry) else {
                throw ToolFailure(ToolErrorCode.failed, "The target field could not be focused.")
            }
            try await Task.sleep(for: .milliseconds(40))
            try requireFrontmostMatchesLastRead()
            try requireNoSecureInput()
            guard InputDriver.send(KeyChord(keyCode: CGKeyCode(kVK_ANSI_A), modifiers: .command)) else {
                throw ToolFailure(ToolErrorCode.failed, "Select all could not be sent.")
            }
            try await Task.sleep(for: .milliseconds(30))
            if value.isEmpty {
                guard InputDriver.send(KeyChord(keyCode: 51)) else {
                    throw ToolFailure(ToolErrorCode.failed, "The delete key could not be sent.")
                }
            } else {
                guard await InputDriver.typeText(value) else {
                    throw ToolFailure(ToolErrorCode.failed, "Typing could not be sent.")
                }
            }
            return ToolResults.success(["changed": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The value could not be set.")
        }
    }

    // MARK: - ui_scroll

    public func scroll(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            let raw = try args.requiredString("direction")
            guard let direction = ScrollDirection(rawValue: raw.lowercased()) else {
                throw ToolFailure(ToolErrorCode.badArguments, "'direction' must be up, down, left or right.")
            }
            let requested = try args.optionalNumber("amount") ?? 3
            let amount = Int(min(max(requested.rounded(), 1), 100))
            guard InputDriver.scroll(direction: direction, amount: amount) else {
                throw ToolFailure(ToolErrorCode.failed, "The scroll could not be sent.")
            }
            return ToolResults.success(["changed": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The scroll failed.")
        }
    }

    // MARK: - ui_move

    public func move(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            let x = try args.requiredNumber("x")
            let y = try args.requiredNumber("y")
            try validatePoint(x: x, y: y)
            guard InputDriver.postMouseMove(to: CGPoint(x: x, y: y)) else {
                throw ToolFailure(ToolErrorCode.failed, "The pointer could not be moved.")
            }
            return ToolResults.success(["moved": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The pointer could not be moved.")
        }
    }

    // MARK: - Helpers

    private func requireTrust() throws {
        guard AX.isTrusted else {
            throw ToolFailure(
                ToolErrorCode.accessibilityDenied,
                "Accessibility permission is off. Allow Mac in System Settings › Privacy & Security › Accessibility."
            )
        }
    }

    private func validatePoint(x: Double, y: Double) throws {
        let limit = 1_000_000.0
        guard x.isFinite, y.isFinite, abs(x) <= limit, abs(y) <= limit else {
            throw ToolFailure(ToolErrorCode.badArguments, "'x' and 'y' must be screen points.")
        }
    }

    private func resolveEntry(_ target: String) throws -> ElementStore.Entry {
        guard let entry = store.resolve(target) else {
            throw ToolFailure(ToolErrorCode.targetNotFound, "No element matches \(target). Read the screen again.")
        }
        return entry
    }

    /// Keyboard events go to whatever is frontmost, so only type when the app
    /// from the last read is still frontmost. With no prior read, the current
    /// focus is the best available target.
    private func requireFrontmostMatchesLastRead() throws {
        guard let pid = store.currentPID else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw ToolFailure(ToolErrorCode.targetNotFocused, "The app from the last screen read is not frontmost.")
        }
    }

    private func requireNoSecureInput() throws {
        if InputDriver.isSecureEventInputEnabled {
            throw ToolFailure(ToolErrorCode.secureField, "Secure keyboard entry is active; typing is not allowed.")
        }
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           AX.isTrusted,
           AX.focusedElementIsSecure(pid: pid) {
            throw ToolFailure(ToolErrorCode.secureField, "The focused element is a secure field.")
        }
    }

    private func focusEntry(_ entry: ElementStore.Entry) -> Bool {
        let attrOK = AX.setBool(entry.element, AX.focusedAttr, true)
        let pid = entry.pid ?? store.currentPID ?? AX.pid(of: entry.element) ?? getpid()
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
        let appOK = AX.setElement(appElement, AX.focusedUIElementAttr, entry.element)
        if let window = entry.window ?? store.window {
            AXUIElementSetMessagingTimeout(window, AX.messagingTimeout)
            _ = AX.setBool(window, AX.mainAttr, true)
            _ = AX.setBool(window, AX.focusedAttr, true)
            _ = AX.setElement(appElement, AX.focusedWindowAttr, window)
        }
        return attrOK || appOK
    }
}
