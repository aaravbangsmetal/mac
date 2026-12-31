import AppKit
import Foundation

/// Reads and writes the general pasteboard. Clipboard content is never logged.
@MainActor
public enum ClipboardTool {
    public static func get() -> ToolResult {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        return ToolResults.success(["text": text])
    }

    public static func set(_ text: String) -> ToolResult {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            return ToolResults.failure(ToolErrorCode.failed, "The clipboard could not be updated.")
        }
        return ToolResults.success(["set": true])
    }
}
