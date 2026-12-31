import CoreGraphics
import Foundation

/// Presentation-only tools that forward to the overlay owned by the native
/// shell through `OverlayBridge`.
@MainActor
public enum OverlayTools {
    public static func cursorPoint(_ args: ToolArguments) -> ToolResult {
        do {
            let x = try args.requiredNumber("x")
            let y = try args.requiredNumber("y")
            let label = try args.optionalString("label")
            OverlayBridge.shared.pointHandler?(x, y, label)
            return ToolResults.success(["pointed": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for cursor_point.")
        }
    }

    public static func drawText(_ args: ToolArguments) -> ToolResult {
        do {
            let text = try args.requiredString("text", allowEmpty: true)
            let x = try args.optionalNumber("x")
            let y = try args.optionalNumber("y")
            OverlayBridge.shared.textHandler?(text, x, y)
            return ToolResults.success(["drawn": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for draw_text.")
        }
    }

    public static func drawMark(_ args: ToolArguments, store: ElementStore) -> ToolResult {
        do {
            let shapeRaw = try args.requiredString("shape")
            let shape = shapeRaw.lowercased()
            let allowed: Set<String> = ["circle", "box", "arrow", "highlight", "underline"]
            guard allowed.contains(shape) else {
                throw ToolFailure(ToolErrorCode.badArguments, "'shape' must be circle, box, arrow, highlight or underline.")
            }
            var payload: [String: Any] = ["shape": shape]
            if let label = try args.optionalString("label") {
                payload["label"] = label
            }
            if let target = try args.optionalString("target") {
                guard let entry = store.resolve(target) else {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "No element matches \(target). Read the screen again.")
                }
                payload["target"] = target
                payload["x"] = Int(entry.frame.origin.x.rounded())
                payload["y"] = Int(entry.frame.origin.y.rounded())
                payload["w"] = Int(entry.frame.width.rounded())
                payload["h"] = Int(entry.frame.height.rounded())
            } else {
                if let x = try args.optionalNumber("x") {
                    payload["x"] = x
                }
                if let y = try args.optionalNumber("y") {
                    payload["y"] = y
                }
            }
            OverlayBridge.shared.markHandler?(payload)
            return ToolResults.success(["drawn": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for draw_mark.")
        }
    }
}
