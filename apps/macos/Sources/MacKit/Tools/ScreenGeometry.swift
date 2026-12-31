import AppKit
import CoreGraphics
import Foundation

public enum WindowPosition: String, CaseIterable, Sendable {
    case left
    case right
    case top
    case bottom
    case maximize
    case minimize
    case center
    case fullscreen
}

/// Coordinate conversions between AppKit (bottom-left origin) and Quartz /
/// Accessibility (top-left origin) using the union of every screen, plus the
/// pure window placement and screenshot crop math.
public enum ScreenGeometry {
    public struct DisplayInfo: Sendable, Equatable {
        public let displayID: UInt32
        /// Global top-left screen points.
        public let frame: CGRect
        public let scale: CGFloat

        public init(displayID: UInt32, frame: CGRect, scale: CGFloat) {
            self.displayID = displayID
            self.frame = frame
            self.scale = scale
        }
    }

    // MARK: - Coordinate conversion

    /// Union of every screen frame in AppKit (bottom-left origin) coordinates.
    @MainActor
    public static func desktopFrame() -> CGRect {
        var union = CGRect.null
        for screen in NSScreen.screens {
            union = union.isNull ? screen.frame : union.union(screen.frame)
        }
        if union.isNull {
            return CGRect(x: 0, y: 0, width: 1440, height: 900)
        }
        return union
    }

    /// Union of every online display in Quartz (top-left origin) coordinates.
    @MainActor
    public static func desktopQuartzFrame() -> CGRect {
        var union = CGRect.null
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let frame = CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
            union = union.isNull ? frame : union.union(frame)
        }
        if union.isNull {
            return CGRect(x: 0, y: 0, width: 1440, height: 900)
        }
        return union
    }

    public static func appKitRect(fromQuartz rect: CGRect, desktop: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: desktop.maxY - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    public static func quartzRect(fromAppKit rect: CGRect, desktop: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: desktop.maxY - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    public static func quartzPoint(fromAppKit point: CGPoint, desktop: CGRect) -> CGPoint {
        CGPoint(x: point.x, y: desktop.maxY - point.y)
    }

    // MARK: - Screen lookup

    /// The screen with the largest overlap with a window given in global
    /// top-left points, preferring the screen whose frame contains its center.
    @MainActor
    public static func screen(containingQuartz rect: CGRect) -> NSScreen? {
        let desktop = desktopFrame()
        let appKit = appKitRect(fromQuartz: rect, desktop: desktop)
        let center = CGPoint(x: appKit.midX, y: appKit.midY)
        if let containing = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return containing
        }
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let intersection = screen.frame.intersection(appKit)
            guard !intersection.isNull, !intersection.isEmpty else { continue }
            let area = intersection.width * intersection.height
            if bestScreen == nil || area > bestArea {
                bestScreen = screen
                bestArea = area
            }
        }
        return bestScreen ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// The visible frame (menu bar and Dock excluded) of the screen holding
    /// `rect`, in global top-left points.
    @MainActor
    public static func visibleQuartzFrame(containing rect: CGRect) -> CGRect? {
        guard let screen = screen(containingQuartz: rect) else { return nil }
        let desktop = desktopFrame()
        return quartzRect(fromAppKit: screen.visibleFrame, desktop: desktop)
    }

    /// Display information for a global top-left region, or for the display
    /// containing the main menu bar when `rect` is nil.
    @MainActor
    public static func displayInfo(containingQuartz rect: CGRect?) -> DisplayInfo? {
        var infos: [DisplayInfo] = []
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let displayID = CGDirectDisplayID(number.uint32Value)
            let frame = CGDisplayBounds(displayID)
            guard frame.width > 0, frame.height > 0 else { continue }
            let scale = screen.backingScaleFactor > 0 ? screen.backingScaleFactor : 1
            infos.append(DisplayInfo(displayID: displayID, frame: frame, scale: scale))
        }
        if infos.isEmpty {
            let mainID = CGMainDisplayID()
            let frame = CGDisplayBounds(mainID)
            let fallback = CGSize(width: max(frame.width, 1), height: max(frame.height, 1))
            return DisplayInfo(displayID: mainID, frame: CGRect(origin: frame.origin, size: fallback), scale: 1)
        }
        if let rect, !rect.isNull, !rect.isEmpty {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            if let containing = infos.first(where: { $0.frame.contains(center) }) {
                return containing
            }
            var bestInfo: DisplayInfo?
            var bestArea: CGFloat = 0
            for info in infos {
                let intersection = info.frame.intersection(rect)
                guard !intersection.isNull, !intersection.isEmpty else { continue }
                let area = intersection.width * intersection.height
                if bestInfo == nil || area > bestArea {
                    bestInfo = info
                    bestArea = area
                }
            }
            if let bestInfo {
                return bestInfo
            }
        }
        let mainID = CGMainDisplayID()
        if let main = infos.first(where: { $0.displayID == mainID }) {
            return main
        }
        return infos.first
    }

    // MARK: - Window placement

    /// Target frame in global top-left points for a placement inside
    /// `visibleFrame` (also global top-left points). `nil` for minimize and
    /// fullscreen, which are window actions rather than frames.
    public static func targetFrame(
        for position: WindowPosition,
        visibleFrame: CGRect,
        currentFrame: CGRect
    ) -> CGRect? {
        let visible = visibleFrame.integral
        switch position {
        case .left:
            let half = (visible.width / 2).rounded(.down)
            return CGRect(x: visible.minX, y: visible.minY, width: half, height: visible.height)
        case .right:
            let half = (visible.width / 2).rounded(.down)
            return CGRect(x: visible.minX + visible.width - half, y: visible.minY, width: half, height: visible.height)
        case .top:
            let half = (visible.height / 2).rounded(.down)
            return CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: half)
        case .bottom:
            let half = (visible.height / 2).rounded(.down)
            return CGRect(x: visible.minX, y: visible.minY + visible.height - half, width: visible.width, height: half)
        case .maximize:
            return visible
        case .center:
            return centeredFrame(in: visible, currentFrame: currentFrame)
        case .minimize, .fullscreen:
            return nil
        }
    }

    /// Keeps the window's current size when it fits on the screen, otherwise
    /// falls back to 70% of the visible frame, and centers the result.
    public static func centeredFrame(in visibleFrame: CGRect, currentFrame: CGRect) -> CGRect {
        let visible = visibleFrame.integral
        let minWidth: CGFloat = 200
        let minHeight: CGFloat = 120
        let currentFits = currentFrame.width >= minWidth
            && currentFrame.height >= minHeight
            && currentFrame.width <= visible.width
            && currentFrame.height <= visible.height
        let width = currentFits ? currentFrame.width : visible.width * 0.7
        let height = currentFits ? currentFrame.height : visible.height * 0.7
        let w = min(width, visible.width).rounded(.down)
        let h = min(height, visible.height).rounded(.down)
        let x = (visible.midX - w / 2).rounded(.down)
        let y = (visible.midY - h / 2).rounded(.down)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: - Screenshot crop

    /// Converts a global top-left `region` into a pixel rectangle inside a
    /// captured display image. Returns the full image for `nil`; returns `nil`
    /// when the region does not intersect the display at all.
    public static func cropRectInPixels(region: CGRect?, displayFrame: CGRect, imageSize: CGSize) -> CGRect? {
        let full = CGRect(origin: .zero, size: imageSize).integral
        guard let region, !region.isNull, !region.isEmpty else { return full }
        guard displayFrame.width > 0, displayFrame.height > 0 else { return nil }
        let scaleX = imageSize.width / displayFrame.width
        let scaleY = imageSize.height / displayFrame.height
        let local = CGRect(
            x: (region.minX - displayFrame.minX) * scaleX,
            y: (region.minY - displayFrame.minY) * scaleY,
            width: region.width * scaleX,
            height: region.height * scaleY
        )
        let clipped = local.intersection(full)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width >= 1, clipped.height >= 1 else { return nil }
        return clipped.integral.intersection(full).integral
    }
}
