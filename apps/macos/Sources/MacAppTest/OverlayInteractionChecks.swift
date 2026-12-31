import CoreGraphics
import Foundation
import MacKit

/// Pure checks for subject-positioned annotation text and ink, editing,
/// selection, clipboard copy/cut, movement, multi-display geometry, cursor
/// feedback independence and the `overlay_annotate` tool parser. No windows,
/// pasteboard, Accessibility or screen interaction are created.
enum OverlayInteractionChecks {
    private static func expectClose(
        _ actual: CGFloat,
        _ expected: CGFloat,
        _ message: String,
        tolerance: CGFloat = 0.001
    ) throws {
        try expect(abs(actual - expected) <= tolerance, "\(message): expected \(expected), got \(actual)")
    }

    private static func expectFrame(_ actual: CGRect, _ expected: CGRect, _ message: String) throws {
        try expectClose(actual.minX, expected.minX, "\(message) x")
        try expectClose(actual.minY, expected.minY, "\(message) y")
        try expectClose(actual.width, expected.width, "\(message) w")
        try expectClose(actual.height, expected.height, "\(message) h")
    }

    @MainActor
    static func register() {
        check("overlay-annotation.text.subject-tracking") {
            let subject = OverlaySubject(reference: "#3", rect: CGRect(x: 100, y: 200, width: 200, height: 100))
            var store = OverlayAnnotationStore()
            let id = try require(store.addText("Hold", subject: subject), "text annotation")
            let original = try require(store.annotation(id), "stored annotation")
            try expectFrame(original.frame(), CGRect(x: 168, y: 235, width: 64, height: 30), "text starts centered on the subject")

            try expect(store.retarget(id, to: OverlaySubject(reference: "#3", rect: CGRect(x: 400, y: 300, width: 200, height: 100))), "retarget succeeds")
            let followed = try require(store.annotation(id), "followed annotation")
            try expectFrame(followed.frame(), CGRect(x: 468, y: 335, width: 64, height: 30), "text follows its subject")

            let moved = store.move([id], by: CGPoint(x: 20, y: -10), within: CGRect(x: 0, y: 0, width: 1440, height: 900))
            try expectEqual(moved, 1, "one annotation moves")
            let afterMove = try require(store.annotation(id), "moved annotation")
            try expectFrame(afterMove.frame(), CGRect(x: 488, y: 325, width: 64, height: 30), "moving shifts the anchor")
            try expectEqual(afterMove.subject.rect, CGRect(x: 400, y: 300, width: 200, height: 100), "the subject itself does not move")
        }

        check("overlay-annotation.ink.normalized") {
            let subject = OverlaySubject(rect: CGRect(x: 100, y: 200, width: 200, height: 100))
            var store = OverlayAnnotationStore()
            let id = try require(store.addInk(points: [CGPoint(x: 110, y: 210), CGPoint(x: 150, y: 260)], subject: subject), "ink annotation")
            let ink = try require(store.annotation(id), "stored ink")
            try expectFrame(ink.frame(), CGRect(x: 110, y: 210, width: 40, height: 50), "ink resolves in screen points")
            try expect(store.updateInk(id, points: [CGPoint(x: 120, y: 220), CGPoint(x: 140, y: 240), CGPoint(x: 160, y: 300)]), "ink updates")
            let updated = try require(store.annotation(id), "updated ink")
            try expectEqual(updated.quartzPoints.count, 3, "new stroke keeps every point")
            try expectFrame(updated.frame(), CGRect(x: 120, y: 220, width: 40, height: 80), "updated ink box")

            let moved = store.move([id], by: CGPoint(x: 100, y: 50), within: CGRect(x: 0, y: 0, width: 1440, height: 900))
            try expectEqual(moved, 1, "ink moves")
            let afterMove = try require(store.annotation(id), "moved ink")
            try expectFrame(afterMove.frame(), CGRect(x: 220, y: 270, width: 40, height: 80), "ink moves as a stroke")

            try expect(store.addInk(points: [CGPoint(x: 1, y: 1)], subject: subject) == nil, "one-point ink is refused")
        }

        check("overlay-annotation.editing.update-remove") {
            let subject = OverlaySubject(rect: CGRect(x: 0, y: 0, width: 400, height: 300))
            var store = OverlayAnnotationStore()
            let textID = try require(store.addText("First", subject: subject), "text annotation")
            let inkID = try require(store.addInk(points: [CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 30)], subject: subject), "ink annotation")

            try expect(store.beginEditing(textID), "text begins editing")
            try expectEqual(store.editingID, textID, "editing id is recorded")
            try expectEqual(store.selection, [textID], "editing selects the annotation")
            try expect(!store.beginEditing(inkID), "ink cannot be text-edited")
            try expect(!store.updateText(inkID, text: "nope"), "ink text update is refused")
            try expect(!store.updateInk(textID, points: [CGPoint(x: 1, y: 1), CGPoint(x: 2, y: 2)]), "text ink update is refused")

            try expect(store.updateText(textID, text: "Changed"), "text updates")
            try expectEqual(store.annotation(textID)?.text, "Changed", "updated text is stored")
            store.endEditing()
            try expect(store.editingID == nil, "editing ends")
            try expect(store.annotation(textID) != nil, "non-empty text survives end editing")

            try expect(store.updateText(textID, text: "   "), "temporary whitespace is accepted while editing")
            try expect(store.beginEditing(textID), "editing reopens")
            store.endEditing()
            try expect(store.annotation(textID) == nil, "empty text is removed on end editing")
            try expect(store.annotation(inkID) != nil, "ink is untouched")

            try expectEqual(store.removeSelected(), 0, "nothing selected after empty cleanup")
            store.select([inkID])
            try expectEqual(store.removeSelected(), 1, "selected ink removes")
            try expect(store.annotations.isEmpty, "store is empty")
        }

        check("overlay-annotation.selection-copy-cut") {
            let subject = OverlaySubject(rect: CGRect(x: 0, y: 0, width: 400, height: 300))
            var store = OverlayAnnotationStore()
            let first = try require(store.addText("Alpha", subject: subject), "first text")
            let second = try require(store.addText("Beta", subject: subject), "second text")
            let ink = try require(store.addInk(points: [CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 30)], subject: subject), "ink")

            store.select([first])
            try expectEqual(store.selection, [first], "select replaces")
            store.select([second], extending: true)
            try expectEqual(store.selection, [first, second], "extending adds")
            store.selectAll()
            try expectEqual(store.selection, [first, second, ink], "select all includes ink")

            let payload = try require(store.copySelection(), "copy payload")
            try expectEqual(payload.text, ["Alpha", "Beta"], "copy keeps text order")
            try expectEqual(payload.ink.count, 1, "copy keeps ink geometry")
            try expectEqual(payload.textRepresentation, "Alpha\nBeta", "plain text representation")
            try expectEqual(store.annotations.count, 3, "copy leaves annotations in place")
            let decoded = try require(OverlayClipboardPayload.decode(try require(payload.encoded(), "encoded payload")), "decoded payload")
            try expectEqual(decoded, payload, "clipboard payload round-trips")

            store.select([first])
            try expect(store.beginEditing(first), "edit selected text")
            let cut = try require(store.cutSelection(), "cut payload")
            try expectEqual(cut.text, ["Alpha"], "cut returns copied text")
            try expect(store.annotation(first) == nil, "cut removes the annotation")
            try expect(store.editingID == nil, "cut clears editing")
            try expect(store.selection.isEmpty, "cut clears selection")
            try expectEqual(store.annotations.count, 2, "other annotations remain")
            try expect(store.copy(Set<UUID>()) == nil, "empty selection has no payload")
            try expect(store.cut([UUID()]) == nil, "unknown id has no payload")

            try expectEqual(store.removeAll(), 2, "remove all count")
            try expect(store.annotations.isEmpty && store.selection.isEmpty && store.editingID == nil, "remove all resets state")
        }

        check("overlay-annotation.move.clamped-to-desktop") {
            let desktop = CGRect(x: 0, y: 0, width: 1000, height: 800)
            let subject = OverlaySubject(rect: CGRect(x: 100, y: 200, width: 200, height: 100))
            var store = OverlayAnnotationStore()
            let textID = try require(store.addText("Edge", subject: subject), "text")
            let inkID = try require(store.addInk(points: [CGPoint(x: 110, y: 210), CGPoint(x: 150, y: 260)], subject: subject), "ink")
            store.selectAll()

            try expectEqual(store.moveSelection(by: CGPoint(x: 5000, y: 5000), within: desktop), 2, "both move")
            let text = try require(store.annotation(textID), "text")
            let ink = try require(store.annotation(inkID), "ink")
            try expectClose(text.frame().maxX, 1000, "text clamps to the right desktop edge")
            try expectClose(text.frame().maxY, 800, "text clamps to the bottom desktop edge")
            try expectClose(ink.frame().maxY, 795, "ink keeps its rigid group offset at the bottom")
            try expect(ink.frame().maxY <= 800, "ink stays inside the desktop")

            try expectEqual(store.moveSelection(by: CGPoint(x: -5000, y: -5000), within: desktop), 2, "both move back")
            let backText = try require(store.annotation(textID), "text after moving back")
            let backInk = try require(store.annotation(inkID), "ink after moving back")
            try expectClose(backInk.frame().minX, 0, "ink clamps to the left desktop edge")
            try expectClose(backInk.frame().minY, 0, "ink clamps to the top desktop edge")
            try expectClose(backText.frame().minX, 58, "text keeps its rigid group offset at the left")
            try expectClose(backText.frame().minY, 25, "text keeps its rigid group offset at the top")

            let group = backText
            let inkBefore = backInk
            store.move([textID], by: CGPoint(x: 10, y: 10), within: desktop)
            try expectFrame(try require(store.annotation(inkID), "ink after unselected move").frame(), inkBefore.frame(), "unselected annotations stay")
            try expectClose(try require(store.annotation(textID), "text after move").frame().minX, group.frame().minX + 10, "selected annotation moves")

            try expectEqual(store.move([textID], by: CGPoint(x: CGFloat.infinity, y: 0), within: desktop), 0, "non-finite deltas are ignored")
            try expectEqual(store.move([textID], by: CGPoint(x: 10, y: 10), within: .zero), 0, "empty desktop ignores moves")
        }

        check("overlay-annotation.multi-display") {
            let mainAppKit = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let leftAppKit = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
            let aboveAppKit = CGRect(x: -200, y: 900, width: 1600, height: 1080)
            let mainQuartz = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let leftQuartz = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
            let aboveQuartz = CGRect(x: -200, y: -1080, width: 1600, height: 1080)

            let side = OverlayDisplaySpace(appKitFrames: [mainAppKit, leftAppKit], quartzFrames: [mainQuartz, leftQuartz])
            try expectEqual(side.quartzDesktop, CGRect(x: -1920, y: 0, width: 3360, height: 1080), "Quartz union spans the left display")
            try expectEqual(side.appKitDesktop, CGRect(x: -1920, y: 0, width: 3360, height: 1080), "AppKit union spans the left display")
            let leftPoint = side.localPoint(fromQuartz: CGPoint(x: -1900, y: 50))
            try expectEqual(leftPoint, CGPoint(x: 20, y: 50), "negative-display points map into the local canvas")
            try expectEqual(side.quartzPoint(fromLocal: leftPoint), CGPoint(x: -1900, y: 50), "local points map back to Quartz")
            try expectEqual(side.localRect(fromQuartz: CGRect(x: -100, y: 20, width: 50, height: 40)), CGRect(x: 1820, y: 20, width: 50, height: 40), "rects map into the local canvas")

            let stacked = OverlayDisplaySpace(appKitFrames: [mainAppKit, aboveAppKit], quartzFrames: [mainQuartz, aboveQuartz])
            try expectEqual(stacked.quartzDesktop, CGRect(x: -200, y: -1080, width: 1640, height: 1980), "Quartz union starts above the main display")
            try expectEqual(stacked.localPoint(fromQuartz: CGPoint(x: -150, y: -1050)), CGPoint(x: 50, y: 30), "display above the main display is addressable")

            let subject = OverlaySubject(rect: CGRect(x: 100, y: 200, width: 200, height: 100))
            var store = OverlayAnnotationStore()
            let id = try require(store.addText("Across", subject: subject), "text on the main display")
            let moved = store.move([id], by: CGPoint(x: -2000, y: 0), within: side.quartzDesktop)
            try expectEqual(moved, 1, "annotation moves across the display boundary")
            let frame = try require(store.annotation(id), "moved annotation").frame()
            try expect(frame.maxX < 0, "annotation lands on the left display without a boundary at x = 0")
            try expect(side.contains(quartz: CGPoint(x: frame.midX, y: frame.midY)), "moved annotation sits inside the desktop union")

            let leftSubject = OverlaySubject(rect: CGRect(x: -1500, y: 100, width: 200, height: 100))
            let leftID = try require(store.addInk(points: [CGPoint(x: -1490, y: 120), CGPoint(x: -1450, y: 160)], subject: leftSubject), "ink on the left display")
            let localInk = try require(store.annotation(leftID), "left ink").quartzPoints.map { side.localPoint(fromQuartz: $0) }
            try expectEqual(localInk.first, CGPoint(x: 430, y: 120), "ink on a negative display draws in the shared local canvas")

            let empty = OverlayDisplaySpace(appKitFrames: [], quartzFrames: [])
            try expect(empty.isEmpty, "no displays is empty")
            try expectEqual(empty.quartzDesktop, .zero, "no displays has zero union")
        }

        check("overlay-annotation.cursor-feedback-independent") {
            let subject = OverlaySubject(rect: CGRect(x: 0, y: 0, width: 400, height: 300))
            var store = OverlayAnnotationStore()
            let id = try require(store.addText("Note", subject: subject), "text")
            try expect(store.beginEditing(id), "begin editing")
            try expect(store.updateText(id, text: "Edited"), "edit text")

            var cursor = CursorFeedbackState()
            try expect(!cursor.isVisible, "cursor starts hidden")
            cursor.point()
            try expect(cursor.isVisible && cursor.lastAction == .point, "point feedback is visible")
            try expectEqual(store.editingID, id, "pointing does not end annotation editing")
            try expectEqual(store.annotation(id)?.text, "Edited", "pointing does not change annotation text")
            cursor.click()
            try expectEqual(cursor.lastAction, .click, "click feedback is independent")
            try expectEqual(store.editingID, id, "clicking does not end annotation editing")
            try expectEqual(store.selection, [id], "clicking does not change selection")
            cursor.cancel()
            try expect(cursor.isVisible && cursor.lastAction == .cancel, "cancel feedback is visible")
            try expectEqual(store.editingID, id, "cancel feedback does not end annotation editing")
            try expectEqual(store.annotation(id)?.text, "Edited", "cancel feedback does not change text")
            try expectEqual(store.selection, [id], "cancel feedback does not change selection")
            cursor.hide()
            try expect(!cursor.isVisible && cursor.lastAction == .none, "hide clears cursor feedback")
            try expectEqual(store.editingID, id, "hiding the cursor does not end annotation editing")

            store.selectAll()
            store.endEditing()
            try expectEqual(cursor.lastAction, .none, "selection changes do not create cursor feedback")
            try expect(!cursor.isVisible, "selection changes do not show the cursor")
        }

        check("overlay-annotation.tool-parsing") {
            let previous = OverlayAnnotationBridge.shared.handler
            defer { OverlayAnnotationBridge.shared.handler = previous }
            var captured: [OverlayAnnotationCommand] = []
            let fakeID = UUID().uuidString
            OverlayAnnotationBridge.shared.handler = { command in
                captured.append(command)
                switch command.action {
                case .addText, .addInk:
                    return OverlayAnnotationOutcome(annotationID: fakeID, count: 1, selectedIDs: [fakeID])
                case .updateText, .updateInk:
                    return OverlayAnnotationOutcome(count: 1)
                case .remove:
                    return OverlayAnnotationOutcome(count: 1)
                case .select:
                    return OverlayAnnotationOutcome(count: 1, selectedIDs: [fakeID])
                case .copy:
                    return OverlayAnnotationOutcome(count: 1)
                case .cut:
                    return OverlayAnnotationOutcome(count: 1)
                case .move:
                    return OverlayAnnotationOutcome(count: 1)
                case .list:
                    return OverlayAnnotationOutcome(
                        count: 1,
                        selectedIDs: [fakeID],
                        summary: [
                            OverlayAnnotationSummary(
                                id: fakeID,
                                kind: "text",
                                text: "Note",
                                pointCount: 0,
                                frame: CGRect(x: 10, y: 20, width: 64, height: 30),
                                subject: CGRect(x: 0, y: 0, width: 200, height: 100),
                                reference: "#3",
                                selected: true,
                                editing: false
                            ),
                        ]
                    )
                }
            }
            let store = ElementStore()

            let addText = await OverlayTools.annotate(
                ToolArguments(["action": "add_text", "text": "Note", "x": 0, "y": 0, "w": 200, "h": 100, "u": 0.25, "v": 0.75]),
                store: store
            )
            try expect(addText.ok, "add_text succeeds")
            try expectEqual(addText.output["id"] as? String, fakeID, "add_text returns the id")
            try expectEqual(addText.output["created"] as? Bool, true, "add_text reports creation")
            try expectEqual(captured.last?.action, .addText(text: "Note", anchor: CGPoint(x: 0.25, y: 0.75)), "add_text parses anchor")
            try expectEqual(captured.last?.subject?.rect, CGRect(x: 0, y: 0, width: 200, height: 100), "add_text parses the subject")

            let nested = await OverlayTools.annotate(
                ToolArguments(["action": "add_ink", "subject": ["x": 10, "y": 20, "w": 30, "h": 40], "points": [["x": 15, "y": 25], ["x": 25, "y": 35]]]),
                store: store
            )
            try expect(nested.ok, "nested subject add_ink succeeds")
            try expectEqual(captured.last?.action, .addInk(points: [CGPoint(x: 15, y: 25), CGPoint(x: 25, y: 35)]), "add_ink parses points")
            try expectEqual(captured.last?.subject?.rect, CGRect(x: 10, y: 20, width: 30, height: 40), "add_ink parses nested subject")

            let update = await OverlayTools.annotate(
                ToolArguments(["action": "update", "id": fakeID, "text": "Changed"]),
                store: store
            )
            try expect(update.ok, "update succeeds")
            guard let updateID = UUID(uuidString: fakeID) else { throw CheckFailure("invalid fake id") }
            try expectEqual(captured.last?.action, .updateText(id: updateID, text: "Changed"), "update parses text")
            try expectEqual(update.output["updated"] as? Bool, true, "update output")

            let move = await OverlayTools.annotate(
                ToolArguments(["action": "move", "id": fakeID, "dx": -20, "dy": 8]),
                store: store
            )
            try expect(move.ok, "move succeeds")
            try expectEqual(captured.last?.action, .move(ids: [updateID], delta: CGPoint(x: -20, y: 8)), "move parses delta")
            try expectEqual(move.output["moved"] as? Int, 1, "move output")

            let remove = await OverlayTools.annotate(ToolArguments(["action": "remove", "all": true]), store: store)
            try expect(remove.ok, "remove all succeeds")
            try expectEqual(captured.last?.action, .remove(ids: nil, all: true), "remove parses all")
            try expectEqual(remove.output["removed"] as? Int, 1, "remove output")

            let select = await OverlayTools.annotate(ToolArguments(["action": "select", "all": true]), store: store)
            try expect(select.ok, "select all succeeds")
            try expectEqual(captured.last?.action, .select(ids: nil, all: true, clear: false), "select parses all")
            try expectEqual((select.output["selected"] as? [String]) ?? [], [fakeID], "select output lists ids")

            let list = await OverlayTools.annotate(ToolArguments(["action": "list"]), store: store)
            try expect(list.ok, "list succeeds")
            let items = (list.output["annotations"] as? [[String: Any]]) ?? []
            try expectEqual(items.count, 1, "list returns one item")
            try expectEqual(items.first?["kind"] as? String, "text", "list kind")
            try expectEqual(items.first?["target"] as? String, "#3", "list resolves the subject reference")
            try expectEqual(list.output["count"] as? Int, 1, "list count")

            let invalidAction = await OverlayTools.annotate(ToolArguments(["action": "draw"]), store: store)
            try expect(!invalidAction.ok && invalidAction.error == ToolErrorCode.badArguments, "unknown action is refused")
            let missingSubject = await OverlayTools.annotate(ToolArguments(["action": "add_text", "text": "Note"]), store: store)
            try expect(!missingSubject.ok && missingSubject.error == ToolErrorCode.badArguments, "missing subject is refused")
            let emptyText = await OverlayTools.annotate(ToolArguments(["action": "add_text", "text": "  ", "x": 0, "y": 0, "w": 10, "h": 10]), store: store)
            try expect(!emptyText.ok && emptyText.error == ToolErrorCode.badArguments, "empty text is refused")
            let bothUpdate = await OverlayTools.annotate(
                ToolArguments(["action": "update", "id": fakeID, "text": "x", "points": [["x": 1, "y": 1], ["x": 2, "y": 2]]]),
                store: store
            )
            try expect(!bothUpdate.ok && bothUpdate.error == ToolErrorCode.badArguments, "ambiguous update is refused")
            let badSelect = await OverlayTools.annotate(ToolArguments(["action": "select"]), store: store)
            try expect(!badSelect.ok && badSelect.error == ToolErrorCode.badArguments, "select needs a target")
            let missingTarget = await OverlayTools.annotate(
                ToolArguments(["action": "add_text", "text": "Note", "target": "#99"]),
                store: store
            )
            try expect(!missingTarget.ok && missingTarget.error == ToolErrorCode.targetNotFound, "unknown target is refused")

            OverlayAnnotationBridge.shared.handler = nil
            let unavailable = await OverlayTools.annotate(
                ToolArguments(["action": "list"]),
                store: store
            )
            try expect(!unavailable.ok && unavailable.error == ToolErrorCode.unsupported, "missing handler is reported")
        }
    }
}
