import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

public struct CapturedImage {
    public let image: CGImage
    /// Global top-left frame of the display the image came from.
    public let displayFrame: CGRect
    public let scale: CGFloat

    public init(image: CGImage, displayFrame: CGRect, scale: CGFloat) {
        self.image = image
        self.displayFrame = displayFrame
        self.scale = scale
    }

    public var width: Int { image.width }
    public var height: Int { image.height }
}

public enum ScreenCaptureFailure: Error, Equatable {
    case permissionDenied
    case noDisplay
    case blocked
    case failed(String)
}

/// ScreenCaptureKit capture of one display, excluding Mac's own windows and
/// any app the user excluded from observation. Pixel dimensions are points ×
/// scale; the cursor is never captured.
@MainActor
public enum ScreenCapture {
    public static func capture(
        region: CGRect?,
        promptIfDenied: Bool = true,
        exclusions: PrivacyExclusions = PrivacyExclusions()
    ) async -> Result<CapturedImage, ScreenCaptureFailure> {
        if InputDriver.isSecureEventInputEnabled {
            return .failure(.blocked)
        }
        if region == nil, let front = AppResolver.frontmostOtherApp(),
           exclusions.isExcluded(appName: front.localizedName, bundleID: front.bundleIdentifier) {
            return .failure(.blocked)
        }
        if !CGPreflightScreenCaptureAccess() {
            if promptIfDenied {
                _ = CGRequestScreenCaptureAccess()
            }
            return .failure(.permissionDenied)
        }
        guard let display = targetDisplay(for: region) else {
            return .failure(.noDisplay)
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayID })
                ?? content.displays.first else {
                return .failure(.noDisplay)
            }
            let ownPID = getpid()
            let excludedApplications = content.applications.filter { app in
                app.processID == ownPID
                    || exclusions.isExcluded(appName: app.applicationName, bundleID: app.bundleIdentifier)
            }
            let filter = SCContentFilter(
                display: scDisplay,
                excludingApplications: excludedApplications,
                exceptingWindows: []
            )
            let filterScale = CGFloat(filter.pointPixelScale)
            let scale = filterScale > 0 ? filterScale : display.scale

            let configuration = SCStreamConfiguration()
            configuration.width = max(1, Int((display.frame.width * scale).rounded()))
            configuration.height = max(1, Int((display.frame.height * scale).rounded()))
            configuration.showsCursor = false
            configuration.captureResolution = .best
            configuration.pixelFormat = kCVPixelFormatType_32BGRA

            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )

            let cropped: CGImage
            if let region, !region.isNull, !region.isEmpty {
                guard let crop = ScreenGeometry.cropRectInPixels(
                    region: region,
                    displayFrame: display.frame,
                    imageSize: CGSize(width: image.width, height: image.height)
                ) else {
                    return .failure(.failed("The requested region is outside the captured display."))
                }
                guard let croppedImage = image.cropping(to: crop) else {
                    return .failure(.failed("The capture could not be cropped."))
                }
                cropped = croppedImage
            } else {
                cropped = image
            }
            return .success(CapturedImage(image: cropped, displayFrame: display.frame, scale: scale))
        } catch {
            if isPermissionFailure(error) {
                if promptIfDenied {
                    _ = CGRequestScreenCaptureAccess()
                }
                return .failure(.permissionDenied)
            }
            return .failure(.failed("The screen capture failed."))
        }
    }

    /// Captures the resolved window alone. A display crop can contain
    /// unrelated windows covering the target, so ambiguity leaves AX as the fallback.
    static func captureWindow(
        _ target: AXTarget,
        exclusions: PrivacyExclusions = PrivacyExclusions()
    ) async -> (image: CGImage, frame: CGRect)? {
        guard target.pid != getpid(), let frame = target.windowFrame,
              !frame.isEmpty, CGPreflightScreenCaptureAccess(),
              !InputDriver.isSecureEventInputEnabled,
              !exclusions.isExcluded(appName: target.appName, bundleID: target.app.bundleIdentifier),
              !AX.focusedElementIsSecure(pid: target.pid),
              let content = try? await SCShareableContent.excludingDesktopWindows(
                  true, onScreenWindowsOnly: true
              ) else { return nil }

        let matching = content.windows.filter { window in
            window.owningApplication?.processID == target.pid
                && window.isOnScreen && window.windowLayer == 0
                && window.frame == frame
                && (window.title ?? target.windowTitle) == target.windowTitle
        }
        guard matching.count == 1, let window = matching.first else { return nil }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = min(CGFloat(filter.pointPixelScale), 4096 / max(frame.width, frame.height))
        guard let width = Int(exactly: (frame.width * scale).rounded()),
              let height = Int(exactly: (frame.height * scale).rounded()),
              width > 0, height > 0 else { return nil }

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.captureResolution = .best

        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: configuration
        ), AX.frame(of: target.window) == frame,
           !InputDriver.isSecureEventInputEnabled,
           !AX.focusedElementIsSecure(pid: target.pid) else { return nil }
        return (image, frame)
    }

    public static func jpegData(from image: CGImage, quality: Double = 0.7) -> Data? {
        let representation = NSBitmapImageRep(cgImage: image)
        return representation.representation(
            using: .jpeg,
            properties: [.compressionFactor: NSNumber(value: quality)]
        )
    }

    /// The display holding the region, or the focused window, or the main
    /// display when neither is known.
    private static func targetDisplay(for region: CGRect?) -> ScreenGeometry.DisplayInfo? {
        if let region, !region.isNull, !region.isEmpty {
            return ScreenGeometry.displayInfo(containingQuartz: region)
        }
        if AX.isTrusted, let front = AppResolver.frontmostOtherApp() {
            let appElement = AXUIElementCreateApplication(front.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, 0.15)
            if let window = AX.focusedWindow(of: appElement) {
                AXUIElementSetMessagingTimeout(window, 0.15)
                if let frame = AX.frame(of: window), frame.width > 1, frame.height > 1 {
                    return ScreenGeometry.displayInfo(containingQuartz: frame)
                }
            }
        }
        return ScreenGeometry.displayInfo(containingQuartz: nil)
    }

    private static func isPermissionFailure(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "SCStreamErrorDomain", nsError.code == -3801 || nsError.code == -3803 {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSUserCancelledError {
            return true
        }
        return false
    }
}
