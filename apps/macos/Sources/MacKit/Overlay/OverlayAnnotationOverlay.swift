import AppKit
import CoreGraphics
import Foundation

/// Bridge from `OverlayTools` to the annotation overlay owned by
/// `OverlayController`. Kept separate from `OverlayBridge` so annotation
/// editing stays presentation-only and can be replaced in checks.
@MainActor
public final class OverlayAnnotationBridge {
    public static let shared = OverlayAnnotationBridge()

    public var handler: (@MainActor (OverlayAnnotationCommand) async -> OverlayAnnotationOutcome)?

    private init() {}
}

enum OverlayAnnotationPasteboard {
    static let inkType = NSPasteboard.PasteboardType("mac.overlay.annotation.ink")
}

private final class OverlayAnnotationPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class OverlayAnnotationTextView: NSTextView {
    override func cancelOperation(_ sender: Any?) {
        if let canvas = superview {
            window?.makeFirstResponder(canvas)
        }
    }
}

@MainActor
private final class OverlayAnnotationTextDelegate: NSObject, NSTextViewDelegate {
    var onChange: ((String) -> Void)?
    var onEnd: (() -> Void)?

    func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView else { return }
        onChange?(textView.string)
    }

    func textDidEndEditing(_ notification: Notification) {
        onEnd?()
    }
}

/// Interactive full-desktop canvas. Ink, text boxes, selection outlines and
/// drag movement all resolve from Quartz global points through the display
/// space, so annotations on any display share one coordinate system.
@MainActor
private final class OverlayAnnotationCanvas: NSView {
    weak var owner: OverlayAnnotationOverlay?

    private enum Drag {
        case none
        case move(lastQuartz: CGPoint)
        case ink(points: [CGPoint], travelled: CGFloat)
    }

    private var drag: Drag = .none

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(bounds)
        guard let owner, !owner.displaySpace.isEmpty else { return }
        let space = owner.displaySpace
        let document = owner.document
        for annotation in document.annotations {
            if annotation.id == document.editingID { continue }
            draw(annotation, in: space, selected: document.selection.contains(annotation.id))
        }
        if case .ink(let points, let travelled) = drag, travelled >= 3, points.count >= 2 {
            let local = points.map { space.localPoint(fromQuartz: $0) }
            stroke(points: local, selection: false)
        }
    }

    private func draw(_ annotation: OverlayAnnotation, in space: OverlayDisplaySpace, selected: Bool) {
        switch annotation.content {
        case .text(let text):
            let local = space.localRect(fromQuartz: annotation.frame())
            let box = NSBezierPath(roundedRect: local, xRadius: 7, yRadius: 7)
            NSColor.windowBackgroundColor.withAlphaComponent(0.92).setFill()
            box.fill()
            NSColor.separatorColor.withAlphaComponent(0.8).setStroke()
            box.lineWidth = 0.75
            box.stroke()
            if selected {
                let outline = NSBezierPath(roundedRect: local.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
                NSColor.controlAccentColor.setStroke()
                outline.lineWidth = 2
                outline.stroke()
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.lineSpacing = 0
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: OverlayTextMetrics.fontSize, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
            let textRect = local.insetBy(
                dx: OverlayTextMetrics.horizontalPadding,
                dy: OverlayTextMetrics.verticalPadding
            )
            (text as NSString).draw(
                with: textRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attributes
            )
        case .ink:
            let local = annotation.quartzPoints.map { space.localPoint(fromQuartz: $0) }
            stroke(points: local, selection: selected)
        }
    }

    private func stroke(points: [CGPoint], selection: Bool) {
        guard let first = points.first else { return }
        let path = NSBezierPath()
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        path.move(to: first)
        for point in points.dropFirst() { path.line(to: point) }
        if selection {
            NSColor.controlAccentColor.withAlphaComponent(0.4).setStroke()
            path.lineWidth = 9
            path.stroke()
        }
        // Dual ink: a light halo under a dark core reads on light and dark content.
        NSColor.white.withAlphaComponent(0.92).setStroke()
        path.lineWidth = 6.5
        path.stroke()
        NSColor.black.withAlphaComponent(0.86).setStroke()
        path.lineWidth = 2.6
        path.stroke()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard let owner, !owner.displaySpace.isEmpty else { return }
        owner.finishEditingIfNeeded()
        window?.makeKey()
        window?.makeFirstResponder(self)
        let local = convert(event.locationInWindow, from: nil)
        let quartz = owner.displaySpace.quartzPoint(fromLocal: local)

        if event.clickCount >= 2 {
            drag = .none
            if let id = owner.hitTestAnnotation(atQuartz: quartz), owner.isTextAnnotation(id) {
                owner.beginEditing(id)
            } else {
                owner.clearSelectionFromCanvas()
            }
            return
        }
        if let id = owner.hitTestAnnotation(atQuartz: quartz) {
            let extending = event.modifierFlags.contains(.shift)
            owner.selectFromCanvas(id, extending: extending)
            drag = .move(lastQuartz: quartz)
        } else {
            if !event.modifierFlags.contains(.shift) {
                owner.clearSelectionFromCanvas()
            }
            drag = .ink(points: [quartz], travelled: 0)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let owner, !owner.displaySpace.isEmpty else { return }
        let local = convert(event.locationInWindow, from: nil)
        let quartz = owner.displaySpace.quartzPoint(fromLocal: local)
        switch drag {
        case .none:
            break
        case .move(let last):
            owner.moveSelectionFromCanvas(by: CGPoint(x: quartz.x - last.x, y: quartz.y - last.y))
            drag = .move(lastQuartz: quartz)
        case .ink(var points, let travelled):
            guard let last = points.last else { return }
            let step = hypot(quartz.x - last.x, quartz.y - last.y)
            if step >= 1.0, points.count < OverlayAnnotationStore.maxInkPoints {
                points.append(quartz)
                drag = .ink(points: points, travelled: travelled + step)
                needsDisplay = true
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let owner, !owner.displaySpace.isEmpty else { return }
        let local = convert(event.locationInWindow, from: nil)
        let quartz = owner.displaySpace.quartzPoint(fromLocal: local)
        switch drag {
        case .none:
            break
        case .move:
            drag = .none
        case .ink(var points, let travelled):
            drag = .none
            if travelled >= 3, points.count >= 2 {
                if hypot(quartz.x - (points.last?.x ?? quartz.x), quartz.y - (points.last?.y ?? quartz.y)) >= 1.0,
                   points.count < OverlayAnnotationStore.maxInkPoints {
                    points.append(quartz)
                }
                owner.addInkFromCanvas(points: points)
            } else {
                needsDisplay = true
            }
        }
    }

    // MARK: Keyboard and native menu actions

    override func keyDown(with event: NSEvent) {
        guard let owner else {
            super.keyDown(with: event)
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), let characters = event.charactersIgnoringModifiers?.lowercased() {
            switch characters {
            case "c":
                _ = owner.copySelectionFromCanvas()
                return
            case "x":
                _ = owner.cutSelectionFromCanvas()
                return
            case "a":
                owner.selectAllFromCanvas()
                return
            default:
                break
            }
        }
        switch event.keyCode {
        case 51, 117:
            owner.removeSelectionFromCanvas()
        case 53:
            owner.clearSelectionFromCanvas()
        case 36, 76:
            owner.beginEditingSelectedFromCanvas()
        case 123, 124, 125, 126:
            let step: CGFloat = flags.contains(.shift) ? 10 : 1
            var delta = CGPoint.zero
            switch event.keyCode {
            case 123: delta.x = -step
            case 124: delta.x = step
            case 125: delta.y = step
            case 126: delta.y = -step
            default: break
            }
            owner.moveSelectionFromCanvas(by: delta)
        default:
            super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) {
        _ = owner?.copySelectionFromCanvas()
    }

    @objc func cut(_ sender: Any?) {
        _ = owner?.cutSelectionFromCanvas()
    }

    override func selectAll(_ sender: Any?) {
        owner?.selectAllFromCanvas()
    }
}

/// Owns the annotation model, the spanning panel, the native text editor and
/// the cursor-independent interaction. Mark and cursor panels stay separate.
@MainActor
final class OverlayAnnotationOverlay {
    private(set) var document = OverlayAnnotationStore()
    private(set) var displaySpace = OverlayDisplaySpace(appKitFrames: [], quartzFrames: [])
    private let panel: OverlayAnnotationPanel
    private let canvas: OverlayAnnotationCanvas
    private var editor: OverlayAnnotationTextView?
    private var editorDelegate: OverlayAnnotationTextDelegate?
    private var screenObserver: NSObjectProtocol?

    init() {
        let panel = OverlayAnnotationPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.isExcludedFromWindowsMenu = true

        let canvas = OverlayAnnotationCanvas(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        canvas.autoresizingMask = [.width, .height]
        panel.contentView = canvas
        self.panel = panel
        self.canvas = canvas
        canvas.owner = self
        refreshDisplays()

        // Track display arrangement changes without polling or blocking.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.screenParametersChanged()
            }
        }
    }

    var isVisible: Bool {
        !document.annotations.isEmpty && !displaySpace.isEmpty
    }

    /// Removes every annotation and closes the editor; used by clear_marks
    /// and when a session ends.
    func clear() {
        _ = document.removeAll()
        syncPresentation()
    }

    // MARK: Display geometry

    private static func currentDisplaySpace() -> OverlayDisplaySpace {
        let screens = NSScreen.screens
        let appKit = screens.map(\.frame)
        var quartz: [CGRect] = []
        for screen in screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return OverlayDisplaySpace(appKitFrames: appKit, quartzFrames: appKit)
            }
            quartz.append(CGDisplayBounds(CGDirectDisplayID(number.uint32Value)))
        }
        return OverlayDisplaySpace(appKitFrames: appKit, quartzFrames: quartz)
    }

    private func refreshDisplays() {
        displaySpace = Self.currentDisplaySpace()
        guard !displaySpace.isEmpty else { return }
        if panel.frame != displaySpace.appKitDesktop {
            panel.setFrame(displaySpace.appKitDesktop, display: true)
        }
        canvas.frame = NSRect(origin: .zero, size: displaySpace.appKitDesktop.size)
    }

    private func screenParametersChanged() {
        refreshDisplays()
        syncPresentation()
    }

    // MARK: Presentation

    private func syncPresentation() {
        canvas.needsDisplay = true
        if document.annotations.isEmpty {
            removeEditor()
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            return
        }
        if displaySpace.isEmpty { refreshDisplays() }
        guard !displaySpace.isEmpty else { return }
        if panel.frame != displaySpace.appKitDesktop {
            panel.setFrame(displaySpace.appKitDesktop, display: true)
            canvas.frame = NSRect(origin: .zero, size: displaySpace.appKitDesktop.size)
        }
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        if let editor, let id = document.editingID, let annotation = document.annotation(id) {
            positionEditor(editor, for: annotation)
        } else if document.editingID == nil {
            removeEditor()
            if panel.isKeyWindow, panel.firstResponder !== canvas {
                panel.makeFirstResponder(canvas)
            }
        }
    }

    private func removeEditor() {
        guard let editor else { return }
        editor.delegate = nil
        editor.removeFromSuperview()
        self.editor = nil
        editorDelegate = nil
    }

    private func installEditor(for annotation: OverlayAnnotation) {
        removeEditor()
        let local = displaySpace.localRect(fromQuartz: annotation.frame())
        let textView = OverlayAnnotationTextView(frame: local)
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = true
        textView.backgroundColor = .windowBackgroundColor
        textView.textColor = .labelColor
        textView.font = .systemFont(ofSize: OverlayTextMetrics.fontSize, weight: .medium)
        textView.textContainerInset = NSSize(
            width: OverlayTextMetrics.horizontalPadding,
            height: OverlayTextMetrics.verticalPadding
        )
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.minSize = local.size
        textView.maxSize = CGSize(width: local.width, height: .greatestFiniteMagnitude)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.containerSize = CGSize(
            width: max(1, local.width - OverlayTextMetrics.horizontalPadding * 2),
            height: .greatestFiniteMagnitude
        )
        textView.string = annotation.text ?? ""
        textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
        textView.wantsLayer = true
        textView.layer?.cornerRadius = 7
        textView.layer?.borderWidth = 2
        textView.layer?.borderColor = NSColor.controlAccentColor.cgColor

        let delegate = OverlayAnnotationTextDelegate()
        delegate.onChange = { [weak self] text in
            guard let self, let id = self.document.editingID else { return }
            _ = self.document.updateText(id, text: text)
            self.syncPresentation()
        }
        delegate.onEnd = { [weak self] in
            self?.finishEditingIfNeeded()
        }
        textView.delegate = delegate
        canvas.addSubview(textView)
        editor = textView
        editorDelegate = delegate
    }

    private func positionEditor(_ textView: OverlayAnnotationTextView, for annotation: OverlayAnnotation) {
        let local = displaySpace.localRect(fromQuartz: annotation.frame())
        if textView.frame != local { textView.frame = local }
        textView.minSize = local.size
        textView.maxSize = CGSize(width: local.width, height: .greatestFiniteMagnitude)
        textView.textContainer?.containerSize = CGSize(
            width: max(1, local.width - OverlayTextMetrics.horizontalPadding * 2),
            height: .greatestFiniteMagnitude
        )
    }

    // MARK: Native text editing

    func beginEditing(_ id: UUID) {
        guard document.beginEditing(id), let annotation = document.annotation(id) else { return }
        if displaySpace.isEmpty { refreshDisplays() }
        guard !displaySpace.isEmpty else { return }
        installEditor(for: annotation)
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        panel.makeKey()
        if let editor { panel.makeFirstResponder(editor) }
        canvas.needsDisplay = true
    }

    func beginEditingSelectedFromCanvas() {
        guard document.editingID == nil,
              let annotation = document.annotations.first(where: { document.selection.contains($0.id) && !$0.isInk }) else {
            return
        }
        beginEditing(annotation.id)
    }

    func finishEditingIfNeeded() {
        guard document.editingID != nil else { return }
        removeEditor()
        document.endEditing()
        if panel.isKeyWindow { panel.makeFirstResponder(canvas) }
        syncPresentation()
    }

    // MARK: Canvas actions

    func isTextAnnotation(_ id: UUID) -> Bool {
        guard let annotation = document.annotation(id) else { return false }
        return !annotation.isInk
    }

    func hitTestAnnotation(atQuartz point: CGPoint) -> UUID? {
        for annotation in document.annotations.reversed() where annotation.hitFrame().contains(point) {
            return annotation.id
        }
        return nil
    }

    func selectFromCanvas(_ id: UUID, extending: Bool) {
        document.select([id], extending: extending)
        syncPresentation()
    }

    func clearSelectionFromCanvas() {
        document.clearSelection()
        syncPresentation()
    }

    func selectAllFromCanvas() {
        document.selectAll()
        syncPresentation()
    }

    func removeSelectionFromCanvas() {
        _ = document.removeSelected()
        syncPresentation()
    }

    func copySelectionFromCanvas() -> Int {
        copy(ids: nil)
    }

    func cutSelectionFromCanvas() -> Int {
        cut(ids: nil)
    }

    @discardableResult
    func moveSelectionFromCanvas(by delta: CGPoint) -> Int {
        let moved = document.moveSelection(by: delta, within: displaySpace.quartzDesktop)
        if moved > 0 { canvas.needsDisplay = true }
        return moved
    }

    func addInkFromCanvas(points: [CGPoint]) {
        let subject = OverlaySubject(reference: nil, rect: displaySpace.quartzDesktop)
        guard document.addInk(points: points, subject: subject) != nil else { return }
        syncPresentation()
    }

    // MARK: Clipboard

    private func writePasteboard(_ payload: OverlayClipboardPayload) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if !payload.text.isEmpty {
            pasteboard.setString(payload.textRepresentation, forType: .string)
        }
        if !payload.ink.isEmpty, let data = payload.encoded() {
            pasteboard.setData(data, forType: OverlayAnnotationPasteboard.inkType)
        }
    }

    private func copy(ids: Set<UUID>?) -> Int {
        let targets = ids ?? document.selection
        let count = document.annotations.filter { targets.contains($0.id) }.count
        guard count > 0, let payload = document.copy(targets) else { return 0 }
        writePasteboard(payload)
        return count
    }

    private func cut(ids: Set<UUID>?) -> Int {
        let targets = ids ?? document.selection
        let count = document.annotations.filter { targets.contains($0.id) }.count
        guard count > 0, let payload = document.cut(targets) else { return 0 }
        writePasteboard(payload)
        syncPresentation()
        return count
    }

    // MARK: Tool command execution

    func perform(_ command: OverlayAnnotationCommand) -> OverlayAnnotationOutcome {
        if displaySpace.isEmpty { refreshDisplays() }
        switch command.action {
        case .addText(let text, let anchor):
            guard let subject = command.subject else {
                return .failure("bad_arguments", "A subject rectangle is required for text.")
            }
            guard let id = document.addText(text, subject: subject, anchor: anchor ?? CGPoint(x: 0.5, y: 0.5)) else {
                return .failure("bad_arguments", "Text must be non-empty, under the character limit and within the annotation limit.")
            }
            syncPresentation()
            return OverlayAnnotationOutcome(
                annotationID: id.uuidString,
                count: 1,
                selectedIDs: [id.uuidString]
            )

        case .addInk(let points):
            guard let subject = command.subject else {
                return .failure("bad_arguments", "A subject rectangle is required for ink.")
            }
            guard let id = document.addInk(points: points, subject: subject) else {
                return .failure("bad_arguments", "Ink needs 2 to \(OverlayAnnotationStore.maxInkPoints) finite points and room for another annotation.")
            }
            syncPresentation()
            return OverlayAnnotationOutcome(
                annotationID: id.uuidString,
                count: 1,
                selectedIDs: [id.uuidString]
            )

        case .updateText(let id, let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure("bad_arguments", "'text' must not be empty.")
            }
            guard document.updateText(id, text: text) else {
                return .failure("target_not_found", "No text annotation matches that id.")
            }
            syncPresentation()
            return OverlayAnnotationOutcome(count: 1, selectedIDs: document.selection.map(\.uuidString))

        case .updateInk(let id, let points):
            guard document.updateInk(id, points: points) else {
                return .failure("bad_arguments", "Ink needs 2 to \(OverlayAnnotationStore.maxInkPoints) finite points on an existing ink annotation.")
            }
            syncPresentation()
            return OverlayAnnotationOutcome(count: 1)

        case .remove(let ids, let all):
            let targets: Set<UUID>
            if all {
                targets = Set(document.annotations.map(\.id))
            } else if let ids {
                targets = ids
            } else {
                targets = document.selection
            }
            let removed = document.remove(targets)
            syncPresentation()
            return OverlayAnnotationOutcome(count: removed)

        case .select(let ids, let all, let clear):
            if clear {
                document.clearSelection()
            } else if all {
                document.selectAll()
            } else if let ids {
                document.select(ids)
            }
            let selected = document.annotations
                .filter { document.selection.contains($0.id) }
                .map(\.id.uuidString)
            syncPresentation()
            return OverlayAnnotationOutcome(count: selected.count, selectedIDs: selected)

        case .copy(let ids):
            return OverlayAnnotationOutcome(count: copy(ids: ids))

        case .cut(let ids):
            return OverlayAnnotationOutcome(count: cut(ids: ids))

        case .move(let ids, let delta):
            let targets = ids ?? document.selection
            let moved = document.move(targets, by: delta, within: displaySpace.quartzDesktop)
            if moved > 0 { canvas.needsDisplay = true }
            return OverlayAnnotationOutcome(count: moved)

        case .list:
            let summaries = document.annotations.map { annotation in
                OverlayAnnotationSummary(
                    id: annotation.id.uuidString,
                    kind: annotation.isInk ? "ink" : "text",
                    text: annotation.text,
                    pointCount: annotation.quartzPoints.count,
                    frame: annotation.frame(),
                    subject: annotation.subject.rect,
                    reference: annotation.subject.reference,
                    selected: document.selection.contains(annotation.id),
                    editing: document.editingID == annotation.id
                )
            }
            let selected = document.annotations
                .filter { document.selection.contains($0.id) }
                .map(\.id.uuidString)
            return OverlayAnnotationOutcome(
                count: summaries.count,
                selectedIDs: selected,
                editingID: document.editingID?.uuidString,
                summary: summaries
            )
        }
    }
}
