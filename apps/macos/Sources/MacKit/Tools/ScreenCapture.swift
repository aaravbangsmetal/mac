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
    case failed(String)
}

/// ScreenCaptureKit capture of one display, excluding Mac's own windows.
/// Pixel dimensions are points × scale; the cursor is never captured.
@MainActor
public enum ScreenCapture {
    public static func capture(
        region: CGRect?,
        promptIfDenied: Bool = true
    ) async -> Result<CapturedImage, ScreenCaptureFailure> {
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
            let content = try await SCShareableContent.current
            guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayID })
                ?? content.displays.first else {
                return .failure(.noDisplay)
            }
            let ownPID = getpid()
            let ownApplications = content.applications.filter { $0.processID == ownPID }
            let filter = SCContentFilter(
                display: scDisplay,
                excludingApplications: ownApplications,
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
