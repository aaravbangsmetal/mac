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

    // MARK: - overlay_annotate

    /// General, subject-positioned editable annotations. Text and ink are
    /// anchored to a screen region resolved from a `#N` element or an explicit
    /// rectangle, never to an app name, label or fixed coordinate. Actions:
    /// add_text, add_ink, update, remove, select, copy, cut, move, list.
    public static func annotate(_ args: ToolArguments, store: ElementStore) async -> ToolResult {
        do {
            let command = try annotationCommand(args, store: store)
            guard let handler = OverlayAnnotationBridge.shared.handler else {
                return ToolResults.failure(ToolErrorCode.unsupported, "Overlay annotations are unavailable.")
            }
            let outcome = await handler(command)
            guard outcome.isSuccess else {
                return ToolResults.failure(
                    outcome.error ?? ToolErrorCode.failed,
                    outcome.message ?? "The annotation action failed."
                )
            }
            return ToolResults.success(annotationOutput(command.action, outcome: outcome))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for overlay_annotate.")
        }
    }

    private static let annotationActions: Set<String> = [
        "add_text", "add_ink", "update", "remove", "select", "copy", "cut", "move", "list",
    ]

    private static func annotationCommand(_ args: ToolArguments, store: ElementStore) throws -> OverlayAnnotationCommand {
        guard let rawValue = try args.optionalString("action") else {
            throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid 'action'.")
        }
        let rawAction = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !rawAction.isEmpty else {
            throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid 'action'.")
        }
        guard annotationActions.contains(rawAction) else {
            throw ToolFailure(
                ToolErrorCode.badArguments,
                "'action' must be add_text, add_ink, update, remove, select, copy, cut, move or list."
            )
        }
        switch rawAction {
        case "add_text":
            let text = try args.requiredString("text")
            guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  text.count <= OverlayTextMetrics.maxCharacters else {
                throw ToolFailure(ToolErrorCode.badArguments, "'text' must not be empty and must stay under \(OverlayTextMetrics.maxCharacters) characters.")
            }
            let subject = try annotationSubject(args, store: store)
            let anchor = try annotationAnchor(args)
            return OverlayAnnotationCommand(action: .addText(text: text, anchor: anchor), subject: subject)

        case "add_ink":
            let subject = try annotationSubject(args, store: store)
            let points = try annotationPoints(args)
            return OverlayAnnotationCommand(action: .addInk(points: points), subject: subject)

        case "update":
            let id = try annotationID(args, key: "id")
            let hasText = args.has("text")
            let hasPoints = args.has("points")
            guard hasText != hasPoints else {
                throw ToolFailure(ToolErrorCode.badArguments, "Provide exactly one of 'text' or 'points'.")
            }
            if hasText {
                let text = try args.requiredString("text")
                guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                      text.count <= OverlayTextMetrics.maxCharacters else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'text' must not be empty and must stay under \(OverlayTextMetrics.maxCharacters) characters.")
                }
                return OverlayAnnotationCommand(action: .updateText(id: id, text: text))
            }
            let points = try annotationPoints(args)
            return OverlayAnnotationCommand(action: .updateInk(id: id, points: points))

        case "remove":
            let ids = try annotationIDs(args)
            let all = try annotationFlag(args, "all")
            let selected = try annotationFlag(args, "selected")
            guard !(all && (ids != nil || selected)) else {
                throw ToolFailure(ToolErrorCode.badArguments, "Use either 'ids', 'all' or 'selected', not more than one.")
            }
            return OverlayAnnotationCommand(action: .remove(ids: ids, all: all))

        case "select":
            let clear = try annotationFlag(args, "clear")
            let all = try annotationFlag(args, "all")
            let ids = try annotationIDs(args)
            guard [clear, all, ids != nil].filter({ $0 }).count <= 1 else {
                throw ToolFailure(ToolErrorCode.badArguments, "Use either 'ids', 'all' or 'clear', not more than one.")
            }
            if !clear && !all && ids == nil {
                throw ToolFailure(ToolErrorCode.badArguments, "Provide 'ids', 'all' or 'clear'.")
            }
            return OverlayAnnotationCommand(action: .select(ids: ids, all: all, clear: clear))

        case "copy":
            return OverlayAnnotationCommand(action: .copy(ids: try annotationIDs(args)))

        case "cut":
            return OverlayAnnotationCommand(action: .cut(ids: try annotationIDs(args)))

        case "move":
            let dx = try args.requiredNumber("dx")
            let dy = try args.requiredNumber("dy")
            return OverlayAnnotationCommand(
                action: .move(ids: try annotationIDs(args), delta: CGPoint(x: dx, y: dy))
            )

        default:
            return OverlayAnnotationCommand(action: .list)
        }
    }

    private static func annotationID(_ args: ToolArguments, key: String) throws -> UUID {
        guard let raw = try args.optionalString(key), let id = UUID(uuidString: raw) else {
            throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid '\(key)'.")
        }
        return id
    }

    private static func annotationIDs(_ args: ToolArguments) throws -> Set<UUID>? {
        if args.has("ids") {
            guard let raw = args.raw["ids"] as? [Any] else {
                throw ToolFailure(ToolErrorCode.badArguments, "'ids' must be an array of annotation ids.")
            }
            var ids = Set<UUID>()
            for item in raw {
                guard let string = item as? String, let id = UUID(uuidString: string) else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'ids' must contain annotation ids returned by overlay_annotate.")
                }
                ids.insert(id)
            }
            return ids
        }
        if args.has("id") {
            return [try annotationID(args, key: "id")]
        }
        return nil
    }

    private static func annotationFlag(_ args: ToolArguments, _ key: String) throws -> Bool {
        guard args.has(key) else { return false }
        guard let value = args.bool(key) else {
            throw ToolFailure(ToolErrorCode.badArguments, "'\(key)' must be a boolean.")
        }
        return value
    }

    private static func annotationSubject(_ args: ToolArguments, store: ElementStore) throws -> OverlaySubject {
        if let target = try args.optionalString("target") {
            guard let entry = store.resolve(target) else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "No element matches \(target). Read the screen again.")
            }
            let frame = entry.frame
            guard frame.origin.x.isFinite, frame.origin.y.isFinite,
                  frame.width.isFinite, frame.height.isFinite,
                  frame.width > 0, frame.height > 0 else {
                throw ToolFailure(ToolErrorCode.badArguments, "That target has no visible rectangle to anchor to.")
            }
            return OverlaySubject(reference: target, rect: frame)
        }
        let subjectArgs: ToolArguments
        if let dictionary = args.dictionary("subject") {
            subjectArgs = ToolArguments(dictionary)
        } else if args.has("x") || args.has("y") || args.has("w") || args.has("h") {
            subjectArgs = args
        } else {
            throw ToolFailure(ToolErrorCode.badArguments, "A 'target' or subject rectangle (x, y, w, h) is required.")
        }
        guard let x = subjectArgs.number("x"), let y = subjectArgs.number("y"),
              let w = subjectArgs.number("w"), let h = subjectArgs.number("h"),
              w > 0, h > 0 else {
            throw ToolFailure(ToolErrorCode.badArguments, "The subject rectangle needs finite x, y and positive w, h.")
        }
        let reference = try subjectArgs.optionalString("reference")
        return OverlaySubject(reference: reference, rect: CGRect(x: x, y: y, width: w, height: h))
    }

    private static func annotationAnchor(_ args: ToolArguments) throws -> CGPoint? {
        guard args.has("u") || args.has("v") else { return nil }
        let u = try args.requiredNumber("u")
        let v = try args.requiredNumber("v")
        return CGPoint(x: u, y: v)
    }

    private static func annotationPoints(_ args: ToolArguments) throws -> [CGPoint] {
        guard let raw = args.raw["points"] as? [Any] else {
            throw ToolFailure(ToolErrorCode.badArguments, "'points' must be an array of {x, y} global screen points.")
        }
        guard raw.count >= 2 else {
            throw ToolFailure(ToolErrorCode.badArguments, "'points' needs at least 2 points.")
        }
        guard raw.count <= OverlayAnnotationStore.maxInkPoints else {
            throw ToolFailure(ToolErrorCode.badArguments, "'points' has more than \(OverlayAnnotationStore.maxInkPoints) points.")
        }
        var points: [CGPoint] = []
        points.reserveCapacity(raw.count)
        for item in raw {
            guard let dictionary = item as? [String: Any] else {
                throw ToolFailure(ToolErrorCode.badArguments, "'points' must contain objects with x and y.")
            }
            let pointArgs = ToolArguments(dictionary)
            guard let x = pointArgs.number("x"), let y = pointArgs.number("y") else {
                throw ToolFailure(ToolErrorCode.badArguments, "Every ink point needs finite x and y numbers.")
            }
            points.append(CGPoint(x: x, y: y))
        }
        return points
    }

    private static func annotationOutput(
        _ action: OverlayAnnotationCommand.Action,
        outcome: OverlayAnnotationOutcome
    ) -> [String: Any] {
        switch action {
        case .addText, .addInk:
            var output: [String: Any] = ["created": true]
            if let id = outcome.annotationID { output["id"] = id }
            return output
        case .updateText, .updateInk:
            return ["updated": outcome.count > 0]
        case .remove:
            return ["removed": outcome.count]
        case .select:
            return ["selected": outcome.selectedIDs, "count": outcome.count]
        case .copy:
            return ["copied": outcome.count]
        case .cut:
            return ["cut": outcome.count]
        case .move:
            return ["moved": outcome.count]
        case .list:
            let items: [[String: Any]] = outcome.summary.map { item in
                var dictionary: [String: Any] = [
                    "id": item.id,
                    "kind": item.kind,
                    "x": Int(item.frame.minX.rounded()),
                    "y": Int(item.frame.minY.rounded()),
                    "w": Int(item.frame.width.rounded()),
                    "h": Int(item.frame.height.rounded()),
                    "subject": [
                        "x": Int(item.subject.minX.rounded()),
                        "y": Int(item.subject.minY.rounded()),
                        "w": Int(item.subject.width.rounded()),
                        "h": Int(item.subject.height.rounded()),
                    ],
                    "selected": item.selected,
                    "editing": item.editing,
                ]
                if let text = item.text { dictionary["text"] = text }
                if item.kind == "ink" { dictionary["points"] = item.pointCount }
                if let reference = item.reference { dictionary["target"] = reference }
                return dictionary
            }
            var output: [String: Any] = ["annotations": items, "count": items.count]
            if let editing = outcome.editingID { output["editing"] = editing }
            return output
        }
    }
}
