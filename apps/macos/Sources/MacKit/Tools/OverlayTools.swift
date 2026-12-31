import CoreGraphics
import Foundation

/// Presentation-only tools that forward to the overlay owned by the native
/// shell through `OverlayBridge`. None of these tools posts input events or
/// activates a target: explain/guide actions never become act actions.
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

    // MARK: - ui_select_region

    public static func selectRegion(_ args: ToolArguments) async -> ToolResult {
        do {
            var timeoutMs = 8_000
            if args.has("timeout_ms") {
                guard let value = args.number("timeout_ms") else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'timeout_ms' must be a number.")
                }
                let clamped = min(max(value, 500), 15_000)
                timeoutMs = Int(clamped.rounded())
            }
            guard let handler = OverlayBridge.shared.selectRegionHandler else {
                return ToolResults.success(["selected": false, "status": "unavailable"])
            }
            let result = await handler(timeoutMs)
            if Task.isCancelled {
                return ToolResults.success(["selected": false, "status": "cancelled"])
            }
            guard let result else {
                return ToolResults.success(["selected": false, "status": "cancelled"])
            }
            return ToolResults.success(result)
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for ui_select_region.")
        }
    }

    // MARK: - overlay_numbers

    /// Draws temporary numbers over given `targets` (#N), explicit `elements`
    /// rectangles, or (with no arguments) every element in the latest read.
    /// Numbers are visual only and never enter the ElementStore.
    public static func overlayNumbers(_ args: ToolArguments, store: ElementStore) -> ToolResult {
        do {
            var rects: [(rect: CGRect, label: String?)] = []
            if args.has("targets") {
                guard let raw = args.raw["targets"] as? [Any], !raw.isEmpty else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'targets' must be a non-empty array of #N references.")
                }
                var targets: [String] = []
                for item in raw {
                    guard let text = item as? String else {
                        throw ToolFailure(ToolErrorCode.badArguments, "'targets' must contain #N strings.")
                    }
                    targets.append(text)
                }
                var missing = false
                let planned = OverlayNumbers.plan(targets: targets) { reference in
                    guard let entry = store.resolve(reference) else {
                        missing = true
                        return nil
                    }
                    return (entry.frame, entry.title.isEmpty ? nil : entry.title)
                }
                if missing || planned == nil {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "A target number is no longer valid. Read the screen again.")
                }
                rects = (planned ?? []).map { ($0.rect, $0.label) }
            } else if args.has("elements") {
                guard let raw = args.raw["elements"] as? [Any], !raw.isEmpty else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'elements' must be a non-empty array of rectangles.")
                }
                for item in raw {
                    guard let dictionary = item as? [String: Any] else {
                        throw ToolFailure(ToolErrorCode.badArguments, "'elements' must contain objects with x, y, w and h.")
                    }
                    let elementArgs = ToolArguments(dictionary)
                    guard let x = elementArgs.number("x"), let y = elementArgs.number("y"),
                          let w = elementArgs.number("w"), let h = elementArgs.number("h"),
                          w > 0, h > 0 else {
                        throw ToolFailure(ToolErrorCode.badArguments, "'elements' need positive x, y, w and h numbers.")
                    }
                    let label = try elementArgs.optionalString("label")
                    rects.append((CGRect(x: x, y: y, width: w, height: h), label))
                }
            } else {
                guard !store.entries.isEmpty else {
                    throw ToolFailure(ToolErrorCode.badArguments, "Read the screen first or pass target rectangles to number.")
                }
                rects = store.entries.map { entry in
                    (entry.frame, entry.title.isEmpty ? nil : entry.title)
                }
            }
            let planned = OverlayNumbers.plan(rects: rects)
            guard !planned.isEmpty else {
                throw ToolFailure(ToolErrorCode.badArguments, "There are no valid targets to number.")
            }
            OverlayBridge.shared.numberedTargetsHandler?(OverlayNumbers.payload(planned))
            return ToolResults.success(["numbered": planned.count])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for overlay_numbers.")
        }
    }

    // MARK: - clear_marks

    public static func clearMarks() -> ToolResult {
        OverlayBridge.shared.clearMarksHandler?()
        return ToolResults.success(["cleared": true])
    }
}
