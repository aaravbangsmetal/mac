import CoreGraphics
import Foundation

/// A screen region an annotation belongs to, in Quartz global top-left
/// points. Annotations keep normalized coordinates inside their subject, so
/// the same text or ink follows the subject when it moves or resizes.
public struct OverlaySubject: Equatable, Sendable {
    public var reference: String?
    public var rect: CGRect

    public init(reference: String? = nil, rect: CGRect) {
        let standardized = rect.standardized
        let x = standardized.origin.x.isFinite ? standardized.origin.x : 0
        let y = standardized.origin.y.isFinite ? standardized.origin.y : 0
        let width = standardized.width.isFinite && standardized.width > 0 ? standardized.width : 1
        let height = standardized.height.isFinite && standardized.height > 0 ? standardized.height : 1
        self.rect = CGRect(x: x, y: y, width: width, height: height)
        self.reference = reference
    }

    public var size: CGSize { rect.size }

    /// Quartz global point -> subject-normalized coordinates (0...1 inside,
    /// outside that range when the point sits beyond the subject bounds).
    public func normalized(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - rect.minX) / max(1, rect.width),
            y: (point.y - rect.minY) / max(1, rect.height)
        )
    }

    public func point(_ normalized: CGPoint) -> CGPoint {
        CGPoint(
            x: rect.minX + normalized.x * max(1, rect.width),
            y: rect.minY + normalized.y * max(1, rect.height)
        )
    }
}

/// Shared text sizing for drawing, hit testing and native editing. Sizes are
/// in screen points and include the annotation's internal padding.
public enum OverlayTextMetrics {
    public static let fontSize: CGFloat = 14
    public static let lineHeight: CGFloat = 18
    public static let horizontalPadding: CGFloat = 8
    public static let verticalPadding: CGFloat = 6
    public static let maxWidth: CGFloat = 300
    public static let minWidth: CGFloat = 64
    public static let characterWidth: CGFloat = 7.6
    public static let maxCharacters = 4000
    public static let selectionInset: CGFloat = 6

    public static func size(for text: String) -> CGSize {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let lines = rawLines.isEmpty ? [Substring("")] : rawLines
        let longest = lines.map(\.count).max() ?? 1
        let rawWidth = CGFloat(min(longest, 32)) * characterWidth + horizontalPadding * 2 + 4
        let width = min(maxWidth, max(minWidth, rawWidth)).rounded(.up)
        let contentWidth = max(1, width - horizontalPadding * 2)
        let charactersPerLine = max(1, Int(contentWidth / characterWidth))
        var visualLines = 0
        for line in lines {
            let columns = max(1, line.count)
            visualLines += max(1, Int(ceil(Double(columns) / Double(charactersPerLine))))
        }
        let height = (CGFloat(visualLines) * lineHeight + verticalPadding * 2).rounded(.up)
        return CGSize(width: width, height: height)
    }
}

/// One editable overlay annotation: text or freehand ink. Ink points and the
/// text anchor are normalized to `subject`, so rendering and movement always
/// resolve against the subject's current screen rectangle.
public struct OverlayAnnotation: Identifiable, Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case text(String)
        case ink([CGPoint])
    }

    public let id: UUID
    public var subject: OverlaySubject
    public var content: Content
    /// Normalized subject coordinate of the text box center (the ink
    /// centroid for ink, kept in step when moved).
    public var anchor: CGPoint

    public init(
        id: UUID = UUID(),
        subject: OverlaySubject,
        content: Content,
        anchor: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) {
        self.id = id
        self.subject = subject
        self.content = content
        self.anchor = anchor
    }

    public var text: String? {
        if case .text(let value) = content { return value }
        return nil
    }

    public var isInk: Bool {
        if case .ink = content { return true }
        return false
    }

    /// Quartz global ink points resolved through the current subject rect.
    public var quartzPoints: [CGPoint] {
        guard case .ink(let points) = content else { return [] }
        return points.map { subject.point($0) }
    }

    /// Screen rectangle in Quartz global top-left points. Text is centered
    /// on its normalized anchor; ink uses the stroke's bounding box.
    public func frame(textSize: (String) -> CGSize = OverlayTextMetrics.size) -> CGRect {
        switch content {
        case .text(let string):
            let measured = textSize(string)
            let width = min(OverlayTextMetrics.maxWidth, max(OverlayTextMetrics.minWidth, measured.width))
            let height = max(measured.height, OverlayTextMetrics.lineHeight + OverlayTextMetrics.verticalPadding * 2)
            let center = subject.point(anchor)
            return CGRect(
                x: center.x - width / 2,
                y: center.y - height / 2,
                width: width,
                height: height
            )
        case .ink(let points):
            let resolved = points.map { subject.point($0) }
            guard let first = resolved.first else {
                return CGRect(origin: subject.rect.origin, size: CGSize(width: 1, height: 1))
            }
            var minX = first.x
            var maxX = first.x
            var minY = first.y
            var maxY = first.y
            for point in resolved.dropFirst() {
                minX = min(minX, point.x)
                maxX = max(maxX, point.x)
                minY = min(minY, point.y)
                maxY = max(maxY, point.y)
            }
            return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
        }
    }

    public func hitFrame(textSize: (String) -> CGSize = OverlayTextMetrics.size) -> CGRect {
        frame(textSize: textSize).insetBy(
            dx: -OverlayTextMetrics.selectionInset,
            dy: -OverlayTextMetrics.selectionInset
        )
    }
}

/// Native pasteboard payload for selected annotations. Text travels as plain
/// text; ink keeps its normalized geometry under a private pasteboard type.
public struct OverlayClipboardPayload: Equatable, Sendable, Codable {
    public struct Point: Equatable, Sendable, Codable {
        public var x: Double
        public var y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    public struct Ink: Equatable, Sendable, Codable {
        public var width: Double
        public var height: Double
        public var points: [Point]

        public init(width: Double, height: Double, points: [Point]) {
            self.width = width
            self.height = height
            self.points = points
        }
    }

    public var text: [String] = []
    public var ink: [Ink] = []

    public init() {}

    public var isEmpty: Bool { text.isEmpty && ink.isEmpty }
    public var textRepresentation: String { text.joined(separator: "\n") }

    public func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    public static func decode(_ data: Data) -> OverlayClipboardPayload? {
        try? JSONDecoder().decode(OverlayClipboardPayload.self, from: data)
    }
}

/// Pure annotation state: creation, updates, selection, native clipboard
/// copy/cut, subject-aware movement and removal. No AppKit or windows live
/// here; the overlay controller owns presentation and the native text editor.
public struct OverlayAnnotationStore: Equatable, Sendable {
    public private(set) var annotations: [OverlayAnnotation] = []
    public private(set) var selection: Set<UUID> = []
    public private(set) var editingID: UUID?

    public static let maxAnnotations = 200
    public static let maxInkPoints = 2000

    public init() {}

    public func annotation(_ id: UUID) -> OverlayAnnotation? {
        annotations.first { $0.id == id }
    }

    public var selectedAnnotations: [OverlayAnnotation] {
        annotations.filter { selection.contains($0.id) }
    }

    public var editingAnnotation: OverlayAnnotation? {
        editingID.flatMap(annotation)
    }

    // MARK: Creation

    @discardableResult
    public mutating func addText(
        _ text: String,
        subject: OverlaySubject,
        anchor: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) -> UUID? {
        guard annotations.count < Self.maxAnnotations,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= OverlayTextMetrics.maxCharacters,
              anchor.x.isFinite, anchor.y.isFinite else { return nil }
        if editingID != nil { editingID = nil }
        let annotation = OverlayAnnotation(subject: subject, content: .text(text), anchor: anchor)
        annotations.append(annotation)
        selection = [annotation.id]
        return annotation.id
    }

    @discardableResult
    public mutating func addInk(points: [CGPoint], subject: OverlaySubject) -> UUID? {
        guard annotations.count < Self.maxAnnotations,
              points.count >= 2, points.count <= Self.maxInkPoints,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        if editingID != nil { editingID = nil }
        let normalized = points.map { subject.normalized($0) }
        let sumX = normalized.reduce(CGFloat(0)) { $0 + $1.x }
        let sumY = normalized.reduce(CGFloat(0)) { $0 + $1.y }
        let count = CGFloat(normalized.count)
        let anchor = CGPoint(x: sumX / count, y: sumY / count)
        let annotation = OverlayAnnotation(subject: subject, content: .ink(normalized), anchor: anchor)
        annotations.append(annotation)
        selection = [annotation.id]
        return annotation.id
    }

    // MARK: Updating

    @discardableResult
    public mutating func updateText(_ id: UUID, text: String) -> Bool {
        guard text.count <= OverlayTextMetrics.maxCharacters,
              let index = annotations.firstIndex(where: { $0.id == id }),
              case .text = annotations[index].content else { return false }
        annotations[index].content = .text(text)
        return true
    }

    @discardableResult
    public mutating func updateInk(_ id: UUID, points: [CGPoint]) -> Bool {
        guard points.count >= 2, points.count <= Self.maxInkPoints,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              let index = annotations.firstIndex(where: { $0.id == id }),
              case .ink = annotations[index].content else { return false }
        let subject = annotations[index].subject
        let normalized = points.map { subject.normalized($0) }
        let sumX = normalized.reduce(CGFloat(0)) { $0 + $1.x }
        let sumY = normalized.reduce(CGFloat(0)) { $0 + $1.y }
        let count = CGFloat(normalized.count)
        annotations[index].content = .ink(normalized)
        annotations[index].anchor = CGPoint(x: sumX / count, y: sumY / count)
        return true
    }

    /// Moves an annotation to a new subject rectangle without changing its
    /// normalized placement, so it follows the subject on screen.
    @discardableResult
    public mutating func retarget(_ id: UUID, to subject: OverlaySubject) -> Bool {
        guard let index = annotations.firstIndex(where: { $0.id == id }) else { return false }
        annotations[index].subject = subject
        return true
    }

    // MARK: Removal

    @discardableResult
    public mutating func remove(_ ids: Set<UUID>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let before = annotations.count
        annotations.removeAll { ids.contains($0.id) }
        if let editingID, ids.contains(editingID) { self.editingID = nil }
        selection.subtract(ids)
        return before - annotations.count
    }

    @discardableResult
    public mutating func removeSelected() -> Int {
        remove(selection)
    }

    @discardableResult
    public mutating func removeAll() -> Int {
        let removed = annotations.count
        annotations.removeAll()
        selection.removeAll()
        editingID = nil
        return removed
    }

    // MARK: Selection and editing

    public mutating func select(_ ids: Set<UUID>, extending: Bool = false) {
        let existing = Set(annotations.map(\.id))
        let valid = ids.intersection(existing)
        if extending {
            selection.formUnion(valid)
        } else {
            selection = valid
        }
        if let editingID, !selection.contains(editingID) { self.editingID = nil }
    }

    public mutating func selectAll() {
        selection = Set(annotations.map(\.id))
    }

    public mutating func clearSelection() {
        selection.removeAll()
        editingID = nil
    }

    @discardableResult
    public mutating func beginEditing(_ id: UUID) -> Bool {
        guard let annotation = annotation(id), !annotation.isInk else { return false }
        editingID = id
        selection = [id]
        return true
    }

    /// Ends native text editing. A text annotation left empty is removed.
    public mutating func endEditing() {
        guard let id = editingID else { return }
        editingID = nil
        if let annotation = annotation(id),
           case .text(let text) = annotation.content,
           text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            remove([id])
        }
    }

    // MARK: Clipboard

    public func copy(_ ids: Set<UUID>) -> OverlayClipboardPayload? {
        let chosen = annotations.filter { ids.contains($0.id) }
        guard !chosen.isEmpty else { return nil }
        var payload = OverlayClipboardPayload()
        for annotation in chosen {
            switch annotation.content {
            case .text(let text):
                payload.text.append(text)
            case .ink(let points):
                payload.ink.append(
                    OverlayClipboardPayload.Ink(
                        width: Double(annotation.subject.size.width),
                        height: Double(annotation.subject.size.height),
                        points: points.map { OverlayClipboardPayload.Point(x: Double($0.x), y: Double($0.y)) }
                    )
                )
            }
        }
        return payload.isEmpty ? nil : payload
    }

    public func copySelection() -> OverlayClipboardPayload? {
        copy(selection)
    }

    @discardableResult
    public mutating func cut(_ ids: Set<UUID>) -> OverlayClipboardPayload? {
        guard let payload = copy(ids) else { return nil }
        remove(ids)
        return payload
    }

    @discardableResult
    public mutating func cutSelection() -> OverlayClipboardPayload? {
        cut(selection)
    }

    // MARK: Movement

    /// Moves the chosen annotations by `delta` in Quartz global points. The
    /// group stays rigid and is clamped to the full desktop union, which spans
    /// every display; there is no per-screen edge between displays.
    @discardableResult
    public mutating func move(
        _ ids: Set<UUID>,
        by delta: CGPoint,
        within desktop: CGRect,
        textSize: (String) -> CGSize = OverlayTextMetrics.size
    ) -> Int {
        guard delta.x.isFinite, delta.y.isFinite,
              desktop.width > 0, desktop.height > 0,
              desktop.origin.x.isFinite, desktop.origin.y.isFinite,
              desktop.width.isFinite, desktop.height.isFinite else { return 0 }
        let targets = annotations.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return 0 }

        var minDX = -CGFloat.greatestFiniteMagnitude
        var maxDX = CGFloat.greatestFiniteMagnitude
        var minDY = -CGFloat.greatestFiniteMagnitude
        var maxDY = CGFloat.greatestFiniteMagnitude
        var lockedX = false
        var lockedY = false
        for annotation in targets {
            let rect = annotation.frame(textSize: textSize)
            if rect.width >= desktop.width {
                lockedX = true
            } else {
                minDX = max(minDX, desktop.minX - rect.minX)
                maxDX = min(maxDX, desktop.maxX - rect.maxX)
            }
            if rect.height >= desktop.height {
                lockedY = true
            } else {
                minDY = max(minDY, desktop.minY - rect.minY)
                maxDY = min(maxDY, desktop.maxY - rect.maxY)
            }
        }
        let appliedX = (lockedX || minDX > maxDX) ? 0 : min(max(delta.x, minDX), maxDX)
        let appliedY = (lockedY || minDY > maxDY) ? 0 : min(max(delta.y, minDY), maxDY)
        guard appliedX != 0 || appliedY != 0 else { return 0 }

        for index in annotations.indices where ids.contains(annotations[index].id) {
            let size = annotations[index].subject.size
            let unit = CGPoint(
                x: appliedX / max(1, size.width),
                y: appliedY / max(1, size.height)
            )
            annotations[index].anchor.x += unit.x
            annotations[index].anchor.y += unit.y
            if case .ink(var points) = annotations[index].content {
                for pointIndex in points.indices {
                    points[pointIndex].x += unit.x
                    points[pointIndex].y += unit.y
                }
                annotations[index].content = .ink(points)
            }
        }
        return targets.count
    }

    @discardableResult
    public mutating func moveSelection(
        by delta: CGPoint,
        within desktop: CGRect,
        textSize: (String) -> CGSize = OverlayTextMetrics.size
    ) -> Int {
        move(selection, by: delta, within: desktop, textSize: textSize)
    }
}

/// Full desktop geometry for the overlay. `appKitDesktop` positions the
/// spanning panel; `quartzDesktop` maps Quartz global top-left screen points
/// into the flipped view. Both are unions, so displays left of or above the
/// main display remain addressable.
public struct OverlayDisplaySpace: Equatable, Sendable {
    public let appKitDesktop: CGRect
    public let quartzDesktop: CGRect

    public init(appKitFrames: [CGRect], quartzFrames: [CGRect]) {
        self.appKitDesktop = Self.union(appKitFrames)
        self.quartzDesktop = Self.union(quartzFrames)
    }

    public var isEmpty: Bool {
        quartzDesktop.width <= 0 || quartzDesktop.height <= 0
    }

    public func localPoint(fromQuartz point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - quartzDesktop.minX, y: point.y - quartzDesktop.minY)
    }

    public func quartzPoint(fromLocal point: CGPoint) -> CGPoint {
        CGPoint(x: point.x + quartzDesktop.minX, y: point.y + quartzDesktop.minY)
    }

    public func localRect(fromQuartz rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX - quartzDesktop.minX,
            y: rect.minY - quartzDesktop.minY,
            width: rect.width,
            height: rect.height
        )
    }

    public func contains(quartz point: CGPoint) -> Bool {
        quartzDesktop.contains(point)
    }

    private static func union(_ frames: [CGRect]) -> CGRect {
        var result = CGRect.null
        for frame in frames where frame.width > 0 && frame.height > 0 && frame.origin.x.isFinite && frame.origin.y.isFinite {
            result = result.isNull ? frame : result.union(frame)
        }
        return result.isNull ? .zero : result
    }
}

/// A request from `OverlayTools` to the overlay controller. Typed so tool
/// parsing stays separate from presentation and can be checked without windows.
public struct OverlayAnnotationCommand: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case addText(text: String, anchor: CGPoint?)
        case addInk(points: [CGPoint])
        case updateText(id: UUID, text: String)
        case updateInk(id: UUID, points: [CGPoint])
        case remove(ids: Set<UUID>?, all: Bool)
        case select(ids: Set<UUID>?, all: Bool, clear: Bool)
        case copy(ids: Set<UUID>?)
        case cut(ids: Set<UUID>?)
        case move(ids: Set<UUID>?, delta: CGPoint)
        case list
    }

    public let action: Action
    public let subject: OverlaySubject?

    public init(action: Action, subject: OverlaySubject? = nil) {
        self.action = action
        self.subject = subject
    }
}

/// Readback for one annotation; frames are Quartz global top-left points.
public struct OverlayAnnotationSummary: Equatable, Sendable {
    public let id: String
    public let kind: String
    public let text: String?
    public let pointCount: Int
    public let frame: CGRect
    public let subject: CGRect
    public let reference: String?
    public let selected: Bool
    public let editing: Bool

    public init(
        id: String,
        kind: String,
        text: String?,
        pointCount: Int,
        frame: CGRect,
        subject: CGRect,
        reference: String?,
        selected: Bool,
        editing: Bool
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.pointCount = pointCount
        self.frame = frame
        self.subject = subject
        self.reference = reference
        self.selected = selected
        self.editing = editing
    }
}

public struct OverlayAnnotationOutcome: Equatable, Sendable {
    public var error: String?
    public var message: String?
    public var annotationID: String?
    public var count: Int
    public var selectedIDs: [String]
    public var editingID: String?
    public var summary: [OverlayAnnotationSummary]

    public init(
        error: String? = nil,
        message: String? = nil,
        annotationID: String? = nil,
        count: Int = 0,
        selectedIDs: [String] = [],
        editingID: String? = nil,
        summary: [OverlayAnnotationSummary] = []
    ) {
        self.error = error
        self.message = message
        self.annotationID = annotationID
        self.count = count
        self.selectedIDs = selectedIDs
        self.editingID = editingID
        self.summary = summary
    }

    public var isSuccess: Bool { error == nil }

    public static func failure(_ code: String, _ message: String) -> OverlayAnnotationOutcome {
        OverlayAnnotationOutcome(error: code, message: message)
    }
}
