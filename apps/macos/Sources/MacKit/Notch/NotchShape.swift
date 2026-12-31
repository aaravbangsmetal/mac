import SwiftUI

/// Silhouette of the hardware-adjacent notch: concave top "ears" that flare
/// back out to the top edge, convex bottom corners, and both radii animatable
/// so the shape can grow and shrink with the spring.
public struct NotchShape: Shape {
    public var topCornerRadius: CGFloat
    public var bottomCornerRadius: CGFloat

    public init(topCornerRadius: CGFloat = 10, bottomCornerRadius: CGFloat = 16) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
    }

    public var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topCornerRadius, bottomCornerRadius) }
        set {
            topCornerRadius = newValue.first
            bottomCornerRadius = newValue.second
        }
    }

    public func path(in rect: CGRect) -> Path {
        let width = rect.width
        let height = rect.height
        guard width > 0, height > 0 else { return Path() }

        let tr = min(min(max(topCornerRadius, 0), width / 4), height / 2)
        let br = min(min(max(bottomCornerRadius, 0), (width - 2 * tr) / 2), max(0, height - tr))
        // Cubic circle constant: a close approximation of a quarter circle.
        let k: CGFloat = 0.5523
        let minX = rect.minX
        let maxX = rect.maxX
        let minY = rect.minY
        let maxY = rect.maxY

        var path = Path()
        // Top edge, left to right.
        path.move(to: CGPoint(x: minX, y: minY))
        path.addLine(to: CGPoint(x: maxX, y: minY))

        // Top-right concave ear: (maxX, minY) inward to (maxX - tr, minY + tr).
        path.addCurve(
            to: CGPoint(x: maxX - tr, y: minY + tr),
            control1: CGPoint(x: maxX, y: minY + tr * k),
            control2: CGPoint(x: maxX - tr + tr * k, y: minY + tr)
        )

        // Right side down to the bottom-right corner.
        path.addLine(to: CGPoint(x: maxX - tr, y: maxY - br))

        // Bottom-right convex corner.
        path.addCurve(
            to: CGPoint(x: maxX - tr - br, y: maxY),
            control1: CGPoint(x: maxX - tr, y: maxY - br + br * k),
            control2: CGPoint(x: maxX - tr - br + br * k, y: maxY)
        )

        // Bottom edge.
        path.addLine(to: CGPoint(x: minX + tr + br, y: maxY))

        // Bottom-left convex corner.
        path.addCurve(
            to: CGPoint(x: minX + tr, y: maxY - br),
            control1: CGPoint(x: minX + tr + br - br * k, y: maxY),
            control2: CGPoint(x: minX + tr, y: maxY - br + br * k)
        )

        // Left side up to the top-left ear.
        path.addLine(to: CGPoint(x: minX + tr, y: minY + tr))

        // Top-left concave ear back to the top-left corner.
        path.addCurve(
            to: CGPoint(x: minX, y: minY),
            control1: CGPoint(x: minX + tr - tr * k, y: minY + tr),
            control2: CGPoint(x: minX, y: minY + tr * k)
        )

        path.closeSubpath()
        return path
    }
}
