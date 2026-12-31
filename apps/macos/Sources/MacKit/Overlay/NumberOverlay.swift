import AppKit
import Observation
import SwiftUI

/// One temporary numbered target drawn over the screen. Numbers are
/// presentation only: they never enter the `#N` element store and cannot be
/// activated through the overlay.
public struct NumberedTarget: Identifiable, Equatable, Sendable {
    public let id: Int
    public let rect: CGRect
    public let label: String?

    public init(id: Int, rect: CGRect, label: String? = nil) {
        self.id = id
        self.rect = rect
        self.label = label
    }
}

/// Pure numbering and badge placement helpers.
public enum OverlayNumbers {
    public static let maxTargets = 40
    public static let badgeSize: CGFloat = 22

    /// Assigns sequential numbers starting at 1 to valid rectangles, capped.
    public static func plan(rects: [(rect: CGRect, label: String?)]) -> [NumberedTarget] {
        var result: [NumberedTarget] = []
        for item in rects {
            guard result.count < maxTargets else { break }
            let rect = item.rect.standardized
            guard rect.width > 0, rect.height > 0,
                  rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width.isFinite, rect.height.isFinite else { continue }
            result.append(NumberedTarget(id: result.count + 1, rect: rect, label: item.label))
        }
        return result
    }

    /// Resolves `#N` targets through `lookup` (the live ElementStore in the
    /// app, a dictionary in checks). Returns nil if any reference is missing.
    public static func plan(
        targets: [String],
        lookup: (String) -> (rect: CGRect, label: String?)?
    ) -> [NumberedTarget]? {
        guard !targets.isEmpty else { return nil }
        var rects: [(rect: CGRect, label: String?)] = []
        for target in targets.prefix(maxTargets) {
            guard let found = lookup(target) else { return nil }
            rects.append(found)
        }
        return plan(rects: rects)
    }

    /// Center of the badge pinned to the rectangle's top-left corner, nudged
    /// inside `bounds` when provided so it never lands off screen.
    public static func badgeCenter(
        for rect: CGRect,
        badgeSize: CGFloat = badgeSize,
        inside bounds: CGRect? = nil
    ) -> CGPoint {
        let radius = badgeSize / 2
        var x = rect.minX + radius
        var y = rect.minY + radius
        if let bounds, bounds.width > badgeSize, bounds.height > badgeSize {
            x = min(max(x, bounds.minX + radius), bounds.maxX - radius)
            y = min(max(y, bounds.minY + radius), bounds.maxY - radius)
        }
        return CGPoint(x: x, y: y)
    }

    /// Payload dictionaries sent across `OverlayBridge`.
    public static func payload(_ targets: [NumberedTarget]) -> [[String: Any]] {
        targets.map { target in
            var item: [String: Any] = [
                "number": target.id,
                "x": Int(target.rect.origin.x.rounded()),
                "y": Int(target.rect.origin.y.rounded()),
                "w": Int(target.rect.width.rounded()),
                "h": Int(target.rect.height.rounded()),
            ]
            if let label = target.label, !label.isEmpty {
                item["label"] = label
            }
            return item
        }
    }

    public static func parsePayload(_ items: [[String: Any]]) -> [NumberedTarget] {
        var targets: [NumberedTarget] = []
        for item in items {
            guard targets.count < maxTargets else { break }
            let arguments = ToolArguments(item)
            let number = arguments.integer("number") ?? (targets.count + 1)
            guard let x = arguments.number("x"), let y = arguments.number("y"),
                  let w = arguments.number("w"), let h = arguments.number("h"),
                  w > 0, h > 0 else { continue }
            let label = arguments.string("label")
            let rect = CGRect(x: x, y: y, width: w, height: h)
            guard rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width.isFinite, rect.height.isFinite else { continue }
            targets.append(NumberedTarget(id: number, rect: rect, label: label))
        }
        return targets
    }
}

@MainActor
@Observable
final class NumberModel {
    var targets: [NumberedTarget] = []
}

private struct NumberLayerView: View {
    let model: NumberModel

    var body: some View {
        Canvas { context, _ in
            for target in model.targets {
                let center = OverlayNumbers.badgeCenter(for: target.rect)
                let radius = OverlayNumbers.badgeSize / 2
                let circle = Path(ellipseIn: CGRect(
                    x: center.x - radius,
                    y: center.y - radius,
                    width: OverlayNumbers.badgeSize,
                    height: OverlayNumbers.badgeSize
                ))
                context.fill(circle, with: .color(Color(nsColor: .controlAccentColor)))
                context.stroke(circle, with: .color(.white.opacity(0.95)), lineWidth: 1.5)
                let text = Text("\(target.id)")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(.white)
                context.draw(text, at: center, anchor: .center)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Full-desktop click-through panel showing temporary numbered targets. It is
/// excluded from captures and owns no activation path.
@MainActor
final class NumberOverlay {
    private let model = NumberModel()
    private let panel: NSPanel
    private let hosting: NSHostingView<NumberLayerView>

    init() {
        let model = self.model
        let view = NumberLayerView(model: model)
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
        self.hosting = hosting
        self.panel = panel
    }

    func show(_ targets: [NumberedTarget]) {
        guard !targets.isEmpty else {
            clear()
            return
        }
        let frame = OverlayGeometry.desktopFrame(NSScreen.screens.map(\.frame))
        if frame.width > 0, frame.height > 0, panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
        model.targets = targets
        panel.orderFrontRegardless()
    }

    func clear() {
        model.targets = []
        panel.orderOut(nil)
    }
}
