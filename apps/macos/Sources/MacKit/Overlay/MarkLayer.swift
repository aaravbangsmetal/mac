import AppKit
import Observation
import SwiftUI

public enum MarkShape: String, CaseIterable, Sendable, Equatable {
    case circle
    case box
    case arrow
    case highlight
    case underline
}

/// One drawn mark in global top-left screen coordinates.
public struct OverlayMark: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let shape: MarkShape
    public let rect: CGRect
    public let label: String?
    public var opacity: Double

    public init(
        id: UUID = UUID(),
        shape: MarkShape,
        rect: CGRect,
        label: String? = nil,
        opacity: Double = 1
    ) {
        self.id = id
        self.shape = shape
        self.rect = rect
        self.label = label
        self.opacity = opacity
    }

    /// Arrow tail: below and to the left of the target, or to the right when
    /// the target hugs the left screen edge.
    public var arrowStart: CGPoint {
        if rect.minX - 30 < 4 {
            return CGPoint(x: rect.maxX + 28, y: rect.maxY + 20)
        }
        return CGPoint(x: rect.minX - 30, y: rect.maxY + 20)
    }

    public var arrowEnd: CGPoint {
        CGPoint(x: rect.midX, y: rect.midY)
    }
}

/// Parsed `draw_mark` arguments. The engine sends `shape`, optional `x`/`y`
/// or a resolved rect, and an optional `label`; a `target` that was already
/// resolved to a rect or point by the tool layer is accepted too.
public struct MarkSpec: Equatable, Sendable {
    public let shape: MarkShape
    public let rect: CGRect
    public let label: String?

    public init(shape: MarkShape, rect: CGRect, label: String? = nil) {
        self.shape = shape
        self.rect = rect
        self.label = label
    }

    public static func parse(_ arguments: [String: Any]) -> MarkSpec? {
        guard let rawShape = arguments["shape"] as? String,
              let shape = MarkShape(rawValue: rawShape.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            return nil
        }
        let label = (arguments["label"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        if let dict = arguments["rect"] as? [String: Any],
           let rect = rect(from: dict, requireSize: true) {
            return MarkSpec(shape: shape, rect: normalized(rect: rect, for: shape), label: label)
        }
        if let dict = arguments["target"] as? [String: Any],
           let rect = rect(from: dict, requireSize: true) {
            return MarkSpec(shape: shape, rect: normalized(rect: rect, for: shape), label: label)
        }
        if let rect = rect(from: arguments, requireSize: true) {
            return MarkSpec(shape: shape, rect: normalized(rect: rect, for: shape), label: label)
        }
        if let point = point(from: arguments) {
            return MarkSpec(shape: shape, rect: rect(around: point, for: shape), label: label)
        }
        if let dict = arguments["target"] as? [String: Any],
           let point = point(from: dict) {
            return MarkSpec(shape: shape, rect: rect(around: point, for: shape), label: label)
        }
        return nil
    }

    private static func number(_ value: Any?) -> CGFloat? {
        guard let value, !(value is Bool) else { return nil }
        if let number = value as? NSNumber { return CGFloat(number.doubleValue) }
        if let double = value as? Double { return CGFloat(double) }
        if let int = value as? Int { return CGFloat(int) }
        return nil
    }

    private static func point(from dict: [String: Any]) -> CGPoint? {
        guard let x = number(dict["x"]), let y = number(dict["y"]) else { return nil }
        return CGPoint(x: x, y: y)
    }

    private static func rect(from dict: [String: Any], requireSize: Bool) -> CGRect? {
        guard let x = number(dict["x"]), let y = number(dict["y"]) else { return nil }
        let width = number(dict["w"]) ?? number(dict["width"])
        let height = number(dict["h"]) ?? number(dict["height"])
        if requireSize {
            guard let width, let height, width > 0, height > 0 else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }
        return CGRect(x: x, y: y, width: width ?? 0, height: height ?? 0)
    }

    private static func rect(around point: CGPoint, for shape: MarkShape) -> CGRect {
        switch shape {
        case .circle, .box, .arrow:
            return CGRect(x: point.x - 24, y: point.y - 24, width: 48, height: 48)
        case .highlight:
            return CGRect(x: point.x - 70, y: point.y - 14, width: 140, height: 28)
        case .underline:
            return CGRect(x: point.x - 48, y: point.y + 8, width: 96, height: 14)
        }
    }

    private static func normalized(rect: CGRect, for shape: MarkShape) -> CGRect {
        switch shape {
        case .circle, .box, .arrow:
            let width = max(rect.width, 12)
            let height = max(rect.height, 12)
            return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
        case .highlight, .underline:
            return CGRect(x: rect.minX, y: rect.minY, width: max(rect.width, 12), height: max(rect.height, 6))
        }
    }
}

/// Vector paths for marks, shared by the renderer and the checks.
public enum MarkGeometry {
    public static func path(for mark: OverlayMark) -> Path {
        switch mark.shape {
        case .circle:
            return Path(ellipseIn: mark.rect.insetBy(dx: 1, dy: 1))
        case .box:
            return Path(roundedRect: mark.rect.insetBy(dx: 1, dy: 1), cornerRadius: 8, style: .continuous)
        case .highlight:
            return Path(roundedRect: mark.rect, cornerRadius: 6, style: .continuous)
        case .underline:
            return underlinePath(in: mark.rect)
        case .arrow:
            return arrowPath(start: mark.arrowStart, end: mark.arrowEnd)
        }
    }

    public static func underlinePath(in rect: CGRect) -> Path {
        var path = Path()
        let baseline = rect.maxY - 3
        let start = CGPoint(x: rect.minX, y: baseline - 2)
        let end = CGPoint(x: rect.maxX, y: baseline - 4)
        path.move(to: start)
        path.addCurve(
            to: end,
            control1: CGPoint(x: rect.minX + rect.width * 0.35, y: baseline + 5),
            control2: CGPoint(x: rect.minX + rect.width * 0.7, y: baseline - 9)
        )
        return path
    }

    public static func arrowPath(start: CGPoint, end: CGPoint) -> Path {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        let angle = atan2(end.y - start.y, end.x - start.x)
        let headLength: CGFloat = 13
        let spread: CGFloat = 0.5
        let left = CGPoint(
            x: end.x - headLength * cos(angle - spread),
            y: end.y - headLength * sin(angle - spread)
        )
        let right = CGPoint(
            x: end.x - headLength * cos(angle + spread),
            y: end.y - headLength * sin(angle + spread)
        )
        path.move(to: left)
        path.addLine(to: end)
        path.addLine(to: right)
        return path
    }
}

@MainActor
@Observable
final class MarkModel {
    var marks: [OverlayMark] = []
}

private struct MarkView: View {
    let mark: OverlayMark

    var body: some View {
        Canvas { context, _ in
            draw(mark: mark, context: &context)
        }
        .allowsHitTesting(false)
    }

    private func draw(mark: OverlayMark, context: inout GraphicsContext) {
        let path = MarkGeometry.path(for: mark)
        switch mark.shape {
        case .highlight:
            context.fill(path, with: .color(Color(nsColor: .systemYellow).opacity(0.34)))
            context.stroke(
                path,
                with: .color(Color.white.opacity(0.55)),
                style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round)
            )
        case .circle, .box, .arrow, .underline:
            // Dual ink: a white halo under a charcoal core stays legible on
            // both light and dark content without sampling the screen.
            let halo = StrokeStyle(lineWidth: 6.5, lineCap: .round, lineJoin: .round)
            let core = StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)
            context.stroke(path, with: .color(Color.white.opacity(0.92)), style: halo)
            context.stroke(path, with: .color(Color.black.opacity(0.86)), style: core)
        }

        if let label = mark.label, !label.isEmpty {
            var labelContext = context
            labelContext.addFilter(.shadow(color: Color.black.opacity(0.75), radius: 2, x: 0, y: 1))
            let text = Text(label)
                .font(.caption.weight(.semibold))
                .foregroundColor(.white)
            let anchorPoint = CGPoint(x: mark.rect.minX, y: max(14, mark.rect.minY - 6))
            labelContext.draw(text, at: anchorPoint, anchor: .bottomLeading)
        }
    }
}

struct MarkLayerView: View {
    let model: MarkModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(model.marks) { mark in
                MarkView(mark: mark)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .opacity(mark.opacity)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// Full-desktop, click-through drawing overlay. Marks fade out after a few
/// seconds; the panel is excluded from captures.
@MainActor
final class MarkOverlay {
    let model: MarkModel

    private let panel: NSPanel
    private let hosting: NSHostingView<MarkLayerView>
    private var fadeTasks: [UUID: Task<Void, Never>] = [:]

    private static let visibleMilliseconds = 6000

    init() {
        let model = MarkModel()
        let view = MarkLayerView(model: model)
        let hosting = NSHostingView(rootView: view)
        let desktop = OverlayGeometry.desktopFrame(NSScreen.screens.map(\.frame))
        let initialFrame = desktop.width > 0 && desktop.height > 0
            ? desktop
            : CGRect(x: 0, y: 0, width: 1, height: 1)
        let panel = NSPanel(
            contentRect: initialFrame,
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
        hosting.frame = NSRect(origin: .zero, size: initialFrame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        self.model = model
        self.hosting = hosting
        self.panel = panel
    }

    private func refreshPanel() {
        let frame = OverlayGeometry.desktopFrame(NSScreen.screens.map(\.frame))
        guard frame.width > 0, frame.height > 0 else { return }
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
        panel.orderFrontRegardless()
    }

    func add(_ spec: MarkSpec) {
        refreshPanel()
        let mark = OverlayMark(shape: spec.shape, rect: spec.rect, label: spec.label)
        model.marks.append(mark)

        fadeTasks[mark.id]?.cancel()
        fadeTasks[mark.id] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.visibleMilliseconds))
            guard let self, !Task.isCancelled else { return }
            guard let index = self.model.marks.firstIndex(where: { $0.id == mark.id }) else { return }
            withAnimation(.easeOut(duration: 0.6)) {
                self.model.marks[index].opacity = 0
            }
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            self.model.marks.removeAll { $0.id == mark.id }
            self.fadeTasks[mark.id] = nil
            if self.model.marks.isEmpty {
                self.panel.orderOut(nil)
            }
        }
    }

    func clear() {
        for task in fadeTasks.values {
            task.cancel()
        }
        fadeTasks.removeAll()
        model.marks.removeAll()
        panel.orderOut(nil)
    }
}
