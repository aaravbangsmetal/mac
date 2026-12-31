import CoreGraphics

/// Coordinate conversion between protocol/Quartz top-left screen points and
/// AppKit bottom-left window coordinates. Conversions use the full desktop
/// frame (the union of all screen frames) so multi-display setups round-trip.
public enum OverlayGeometry {
    public static func desktopFrame(_ frames: [CGRect]) -> CGRect {
        guard var union = frames.first else { return .zero }
        for frame in frames.dropFirst() {
            union = union.union(frame)
        }
        return union
    }

    /// Global top-left screen point -> AppKit global point.
    /// Screens left of the primary display have negative x in both spaces, so
    /// x is the same global value; only y flips about the desktop top edge.
    public static func appKitPoint(fromTopLeft point: CGPoint, desktopFrame: CGRect) -> CGPoint {
        CGPoint(
            x: point.x,
            y: desktopFrame.maxY - point.y
        )
    }

    /// AppKit global point -> global top-left screen point.
    public static func topLeftPoint(fromAppKit point: CGPoint, desktopFrame: CGRect) -> CGPoint {
        CGPoint(
            x: point.x,
            y: desktopFrame.maxY - point.y
        )
    }

    /// Global top-left rect -> AppKit global rect.
    public static func appKitRect(fromTopLeft rect: CGRect, desktopFrame: CGRect) -> CGRect {
        CGRect(
            x: rect.minX,
            y: desktopFrame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// AppKit global rect -> global top-left rect.
    public static func topLeftRect(fromAppKit rect: CGRect, desktopFrame: CGRect) -> CGRect {
        CGRect(
            x: rect.minX,
            y: desktopFrame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Normalized global top-left selection rectangle between two AppKit
    /// screen points (a drag in either direction).
    public static func selectionRect(from start: CGPoint, to end: CGPoint, desktopFrame: CGRect) -> CGRect {
        let a = topLeftPoint(fromAppKit: start, desktopFrame: desktopFrame)
        let b = topLeftPoint(fromAppKit: end, desktopFrame: desktopFrame)
        return CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        ).integral
    }

    /// AppKit origin for a panel of `size` centered horizontally at the top
    /// edge of `screenFrame` (full frame, not visibleFrame).
    public static func panelOriginTopCenter(screenFrame: CGRect, size: CGSize) -> CGPoint {
        CGPoint(
            x: screenFrame.midX - size.width / 2,
            y: screenFrame.maxY - size.height
        )
    }

    /// AppKit frame origin for a cursor panel whose `hotspot` should land on
    /// the given global top-left screen point. `hotspot` is measured from the
    /// panel's top-left corner (the same space as the panel's drawing), so the
    /// y offset subtracts from the panel height in AppKit's bottom-left space.
    public static func cursorPanelOrigin(
        topLeft point: CGPoint,
        desktopFrame: CGRect,
        panelSize: CGSize,
        hotspot: CGPoint
    ) -> CGPoint {
        let appKit = appKitPoint(fromTopLeft: point, desktopFrame: desktopFrame)
        return CGPoint(
            x: appKit.x - hotspot.x,
            y: appKit.y - (panelSize.height - hotspot.y)
        )
    }

    /// AppKit frame for the answer card, tucked under the menu bar on the
    /// top-right of the screen.
    public static func answerCardOrigin(
        screenFrame: CGRect,
        visibleFrame: CGRect,
        size: CGSize,
        margin: CGFloat = 16,
        topGap: CGFloat = 8
    ) -> CGPoint {
        CGPoint(
            x: screenFrame.maxX - size.width - margin,
            y: visibleFrame.maxY - size.height - topGap
        )
    }
}
