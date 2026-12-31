import Foundation
import CoreGraphics
import ImageIO

/// Pure pixel/point geometry and image transforms for screen zoom and crops.
public enum PerceptionGeometry {
    /// Converts a region in image-local top-left points to a clamped pixel
    /// rectangle for an image of `imageSize` pixels at `scale` pixels per point.
    public static func pixelRect(
        for regionInPoints: CGRect,
        scale: Double,
        imageSize: CGSize
    ) -> CGRect {
        guard scale > 0, scale.isFinite,
              imageSize.width > 0, imageSize.height > 0,
              imageSize.width.isFinite, imageSize.height.isFinite else {
            return .zero
        }
        let region = regionInPoints.standardized
        guard region.width > 0, region.height > 0,
              region.width.isFinite, region.height.isFinite else {
            return .zero
        }
        let bounds = CGRect(origin: .zero, size: imageSize)
        let scaled = CGRect(
            x: region.origin.x * CGFloat(scale),
            y: region.origin.y * CGFloat(scale),
            width: region.width * CGFloat(scale),
            height: region.height * CGFloat(scale)
        )
        let clipped = scaled.intersection(bounds)
        guard !clipped.isNull, !clipped.isEmpty,
              clipped.width.isFinite, clipped.height.isFinite else {
            return .zero
        }
        return clipped
    }

    /// Crops a region given in image-local top-left points.
    public static func crop(
        _ image: CGImage,
        regionInPoints: CGRect,
        scale: Double
    ) -> CGImage? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let pixels = pixelRect(for: regionInPoints, scale: scale, imageSize: bounds.size)
        guard !pixels.isNull, pixels.width >= 1, pixels.height >= 1 else { return nil }
        let integral = CGRect(
            x: floor(pixels.minX),
            y: floor(pixels.minY),
            width: ceil(pixels.maxX) - floor(pixels.minX),
            height: ceil(pixels.maxY) - floor(pixels.minY)
        ).intersection(bounds)
        guard !integral.isNull, integral.width >= 1, integral.height >= 1 else { return nil }
        return image.cropping(to: integral)
    }

    /// Scales an image by an integer factor clamped to 1...4 using smooth
    /// Core Graphics interpolation.
    public static func zoom(_ image: CGImage, factor: Int) -> CGImage? {
        let clamped = min(4, max(1, factor))
        if clamped == 1 { return image }
        let width = image.width * clamped
        let height = image.height * clamped
        guard width > 0, height > 0, width <= 32768, height <= 32768 else { return nil }
        guard let context = makeRGBContext(width: width, height: height) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Encodes an image as JPEG with a clamped compression quality.
    public static func jpegData(_ image: CGImage, quality: Double = 0.75) -> Data? {
        let clamped = min(1, max(0, quality.isFinite ? quality : 0.75))
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            "public.jpeg" as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clamped,
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    static func makeRGBContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }
}

/// Composes several images into a horizontal filmstrip with a common height.
public struct Filmstrip {
    public static let targetHeight: CGFloat = 180
    public static let gap: CGFloat = 8

    public static func compose(_ images: [CGImage], maxWidth: Int = 1600) -> CGImage? {
        guard !images.isEmpty, maxWidth > 0 else { return nil }

        let naturalWidths = images.map { image -> CGFloat in
            guard image.height > 0 else { return 1 }
            return max(1, CGFloat(image.width) * targetHeight / CGFloat(image.height))
        }
        let gapCount = CGFloat(max(0, images.count - 1))
        let naturalTotal = naturalWidths.reduce(0, +) + gap * gapCount
        guard naturalTotal > 0, naturalTotal.isFinite else { return nil }

        let factor = min(1, CGFloat(maxWidth) / naturalTotal)
        let canvasWidth = max(1, min(maxWidth, Int((naturalTotal * factor).rounded())))
        let contentHeight = targetHeight * factor
        let canvasHeight = max(1, Int(contentHeight.rounded()))
        guard let context = PerceptionGeometry.makeRGBContext(width: canvasWidth, height: canvasHeight) else {
            return nil
        }

        context.interpolationQuality = .medium
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))

        let canvasRect = CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight)
        let scaledGap = gap * factor
        var x: CGFloat = 0
        for (index, image) in images.enumerated() {
            let width = naturalWidths[index] * factor
            let rect = CGRect(x: x, y: 0, width: width, height: CGFloat(canvasHeight)).intersection(canvasRect)
            if !rect.isNull, !rect.isEmpty {
                context.draw(image, in: rect)
            }
            x += width + scaledGap
        }
        return context.makeImage()
    }
}
