import AppKit
import QuartzCore

/// Pure cursor action feedback, separate from annotation selection or editing.
/// Pointing, clicking and hiding never depend on overlay annotation state.
public struct CursorFeedbackState: Equatable, Sendable {
    public enum Action: String, Equatable, Sendable {
        case none
        case point
        case click
        case cancel
    }

    public private(set) var isVisible = false
    public private(set) var lastAction: Action = .none

    public init() {}

    public mutating func point() {
        isVisible = true
        lastAction = .point
    }

    public mutating func click() {
        isVisible = true
        lastAction = .click
    }

    public mutating func cancel() {
        isVisible = true
        lastAction = .cancel
    }

    public mutating func hide() {
        isVisible = false
        lastAction = .none
    }
}

/// Click-through panel showing Mac's cursor glyph and click ripple. It is
/// always excluded from captures and never accepts mouse events.
@MainActor
final class CursorPanel {
    static let size = CGSize(width: 64, height: 64)
    /// Tip of the arrow inside the panel, in top-left panel coordinates.
    static let hotspot = CGPoint(x: 22, y: 22)

    private let panel: NSPanel
    private let cursorLayer = CAShapeLayer()
    private let rippleLayer = CAShapeLayer()
    private var feedback = CursorFeedbackState()

    var isShown: Bool { feedback.isVisible }
    var feedbackState: CursorFeedbackState { feedback }

    init() {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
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

        let view = NSView(frame: NSRect(origin: .zero, size: Self.size))
        view.wantsLayer = true
        view.layer?.isGeometryFlipped = true
        if let layer = view.layer {
            layer.addSublayer(rippleLayer)
            layer.addSublayer(cursorLayer)
        }
        panel.contentView = view
        self.panel = panel
        configureLayers()
    }

    private func configureLayers() {
        // Ripple expands from the hotspot on click.
        let rippleSide: CGFloat = 20
        rippleLayer.bounds = CGRect(x: 0, y: 0, width: rippleSide, height: rippleSide)
        rippleLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        rippleLayer.position = Self.hotspot
        rippleLayer.path = CGPath(
            ellipseIn: CGRect(x: 0, y: 0, width: rippleSide, height: rippleSide),
            transform: nil
        )
        rippleLayer.fillColor = NSColor.clear.cgColor
        rippleLayer.strokeColor = NSColor.white.withAlphaComponent(0.92).cgColor
        rippleLayer.lineWidth = 2
        rippleLayer.opacity = 0

        // Crisp arrow pointer ~13 pt tall: dark fill, subtle light outline,
        // soft shadow so it reads on both light and dark content.
        cursorLayer.bounds = CGRect(origin: .zero, size: Self.size)
        cursorLayer.anchorPoint = CGPoint(
            x: Self.hotspot.x / Self.size.width,
            y: Self.hotspot.y / Self.size.height
        )
        cursorLayer.position = Self.hotspot
        cursorLayer.path = Self.arrowPath()
        cursorLayer.fillColor = NSColor.black.withAlphaComponent(0.9).cgColor
        cursorLayer.strokeColor = NSColor.white.withAlphaComponent(0.95).cgColor
        cursorLayer.lineWidth = 1.1
        cursorLayer.lineJoin = .round
        cursorLayer.lineCap = .round
        cursorLayer.shadowColor = NSColor.black.cgColor
        cursorLayer.shadowOpacity = 0.35
        cursorLayer.shadowRadius = 2
        cursorLayer.shadowOffset = CGSize(width: 0.5, height: 1)
    }

    /// Arrow with its tip at `hotspot`, extending down and right.
    private static func arrowPath() -> CGPath {
        let origin = hotspot
        let path = CGMutablePath()
        path.move(to: origin)
        path.addLine(to: CGPoint(x: origin.x, y: origin.y + 11.4))
        path.addLine(to: CGPoint(x: origin.x + 2.9, y: origin.y + 8.6))
        path.addLine(to: CGPoint(x: origin.x + 5.2, y: origin.y + 13.6))
        path.addLine(to: CGPoint(x: origin.x + 7.0, y: origin.y + 12.8))
        path.addLine(to: CGPoint(x: origin.x + 4.7, y: origin.y + 7.9))
        path.addLine(to: CGPoint(x: origin.x + 8.7, y: origin.y + 7.7))
        path.closeSubpath()
        return path
    }

    func show() {
        feedback.point()
        cursorLayer.opacity = 1
        panel.orderFrontRegardless()
    }

    func hide() {
        feedback.hide()
        rippleLayer.removeAllAnimations()
        rippleLayer.opacity = 0
        cursorLayer.removeAllAnimations()
        panel.orderOut(nil)
    }

    /// Positions the panel so the arrow tip lands on a global top-left point.
    func setPosition(topLeft point: CGPoint, desktopFrame: CGRect) {
        let origin = OverlayGeometry.cursorPanelOrigin(
            topLeft: point,
            desktopFrame: desktopFrame,
            panelSize: Self.size,
            hotspot: Self.hotspot
        )
        panel.setFrameOrigin(origin)
    }

    /// Brief cancel confirmation for physical user interruption: stops any
    /// click ripple and dips the pointer's opacity once. The controller hides
    /// the pointer shortly afterwards so the confirmation is readable.
    func cancelFeedback() {
        feedback.cancel()
        rippleLayer.removeAllAnimations()
        rippleLayer.opacity = 0
        cursorLayer.removeAllAnimations()
        cursorLayer.opacity = 1
        panel.orderFrontRegardless()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let dip = CAKeyframeAnimation(keyPath: "opacity")
        dip.values = [1.0, 0.35, 1.0]
        dip.keyTimes = [0.0, 0.5, 1.0]
        dip.duration = 0.18
        dip.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        cursorLayer.add(dip, forKey: "mac.cursor.cancel")
        CATransaction.commit()
    }

    /// Soft ripple halo plus a brief ~12% scale-up of the pointer.
    func pulse() {
        feedback.click()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            rippleLayer.removeAllAnimations()
            rippleLayer.opacity = 0
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.25
        scale.toValue = 1.8
        scale.duration = 0.45
        scale.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0.0
        fade.duration = 0.45
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)

        rippleLayer.opacity = 0
        rippleLayer.add(scale, forKey: "mac.ripple.scale")
        rippleLayer.add(fade, forKey: "mac.ripple.fade")

        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [1.0, 1.12, 1.0]
        pop.keyTimes = [0.0, 0.4, 1.0]
        pop.duration = 0.24
        pop.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        cursorLayer.add(pop, forKey: "mac.cursor.pop")

        CATransaction.commit()
    }
}
