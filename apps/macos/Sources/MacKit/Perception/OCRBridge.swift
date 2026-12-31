import Foundation
import CoreGraphics
import Vision

/// One recognized text line in global top-left screen points.
public struct PerceptionOCRLine: Equatable, Sendable {
    public let text: String
    public let x: Double
    public let y: Double
    public let w: Double
    public let h: Double
    public let confidence: Float

    public init(text: String, x: Double, y: Double, w: Double, h: Double, confidence: Float) {
        self.text = text
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.confidence = confidence
    }
}

/// Coordinate conversion from Vision's normalized bottom-left boxes to global
/// top-left screen points.
public enum OCRGeometry {
    public static func globalRect(
        normalizedBox: CGRect,
        imageWidth: Double,
        imageHeight: Double,
        scale: Double,
        imageOrigin: CGPoint = .zero
    ) -> CGRect {
        guard scale > 0, scale.isFinite,
              imageWidth > 0, imageHeight > 0,
              imageWidth.isFinite, imageHeight.isFinite else {
            return .zero
        }
        let bx = Double(normalizedBox.origin.x)
        let by = Double(normalizedBox.origin.y)
        let bw = Double(normalizedBox.size.width)
        let bh = Double(normalizedBox.size.height)
        let pointsWidth = imageWidth / scale
        let pointsHeight = imageHeight / scale
        let x = Double(imageOrigin.x) + bx * pointsWidth
        let y = Double(imageOrigin.y) + (1.0 - by - bh) * pointsHeight
        let w = bw * pointsWidth
        let h = bh * pointsHeight
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

/// Vision-backed OCR. Runs recognition off the main actor and returns lines
/// sorted top-to-bottom, left-to-right. Nothing is logged or persisted.
public enum OCRBridge {
    public static func recognize(
        in cgImage: CGImage,
        scale: Double,
        imageOrigin: CGPoint = .zero
    ) async -> [PerceptionOCRLine] {
        guard scale > 0, scale.isFinite, cgImage.width > 0, cgImage.height > 0 else {
            return []
        }
        let imageWidth = Double(cgImage.width)
        let imageHeight = Double(cgImage.height)

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["en-US"]
                request.usesLanguageCorrection = true

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(returning: [])
                    return
                }

                let observations = request.results ?? []
                var lines: [PerceptionOCRLine] = []
                lines.reserveCapacity(observations.count)
                for observation in observations {
                    guard let candidate = observation.topCandidates(1).first else { continue }
                    let rect = OCRGeometry.globalRect(
                        normalizedBox: observation.boundingBox,
                        imageWidth: imageWidth,
                        imageHeight: imageHeight,
                        scale: scale,
                        imageOrigin: imageOrigin
                    )
                    lines.append(
                        PerceptionOCRLine(
                            text: candidate.string,
                            x: Double(rect.origin.x),
                            y: Double(rect.origin.y),
                            w: Double(rect.size.width),
                            h: Double(rect.size.height),
                            confidence: candidate.confidence
                        )
                    )
                }
                continuation.resume(returning: sorted(lines))
            }
        }
    }

    /// Top-to-bottom, then left-to-right, with a deterministic title tiebreak.
    public static func sorted(_ lines: [PerceptionOCRLine]) -> [PerceptionOCRLine] {
        lines.sorted { a, b in
            if a.y != b.y { return a.y < b.y }
            if a.x != b.x { return a.x < b.x }
            return a.text < b.text
        }
    }

    /// Joins recognized lines in reading order with newlines.
    public static func text(from lines: [PerceptionOCRLine]) -> String {
        sorted(lines)
            .map(\.text)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}
