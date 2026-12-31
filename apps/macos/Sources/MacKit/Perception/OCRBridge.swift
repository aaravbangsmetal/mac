import Foundation
import CoreGraphics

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
        let frame = CGRect(x: imageOrigin.x, y: imageOrigin.y, width: imageWidth / scale, height: imageHeight / scale)
        return globalRect(normalizedBox: normalizedBox, imageFrame: frame)
    }

    package static func globalRect(normalizedBox: CGRect, imageFrame: CGRect) -> CGRect {
        let box = normalizedBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !box.isEmpty, !imageFrame.isEmpty,
              [imageFrame.minX, imageFrame.minY, imageFrame.maxX, imageFrame.maxY].allSatisfy(\.isFinite) else {
            return .zero
        }
        return CGRect(
            x: imageFrame.minX + box.minX * imageFrame.width,
            y: imageFrame.minY + (1 - box.maxY) * imageFrame.height,
            width: box.width * imageFrame.width,
            height: box.height * imageFrame.height
        )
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
        let frame = CGRect(
            x: imageOrigin.x,
            y: imageOrigin.y,
            width: Double(cgImage.width) / scale,
            height: Double(cgImage.height) / scale
        )
        return await recognize(in: cgImage, imageFrame: frame)
    }

    static func recognize(in image: CGImage, imageFrame: CGRect) async -> [PerceptionOCRLine] {
        let observations = await OCR.recognizeLines(in: image, fast: false)
        let lines = observations.compactMap { observation -> PerceptionOCRLine? in
            let rect = OCRGeometry.globalRect(normalizedBox: observation.box, imageFrame: imageFrame)
            guard !rect.isEmpty else { return nil }
            return PerceptionOCRLine(
                text: observation.text,
                x: rect.minX,
                y: rect.minY,
                w: rect.width,
                h: rect.height,
                confidence: observation.confidence
            )
        }
        return sorted(lines)
    }

    /// Formats observations for the existing screen text field.
    package static func screenText(from lines: [PerceptionOCRLine]) -> String {
        let lines = sorted(lines)
        let originals = lines.map { $0.text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        guard originals.contains(where: { !$0.isEmpty }) else { return "" }
        let redacted = originals.map(ScreenMemoryRedactor.redact)
        // A secret may straddle observations. In that case keep the sanitized
        // text and omit boxes, since the replacement spans multiple boxes.
        let joined = ScreenMemoryRedactor.redact(originals.joined(separator: " "))
        if joined != redacted.joined(separator: " ") {
            return "OCR text:\n" + joined
        }

        let boxes = zip(lines, redacted).prefix(80).compactMap { line, text -> String? in
            guard let x = Int(exactly: line.x.rounded()), let y = Int(exactly: line.y.rounded()),
                  let w = Int(exactly: line.w.rounded(.up)), let h = Int(exactly: line.h.rounded(.up)),
                  w > 0, h > 0, !text.isEmpty else { return nil }
            return "@ \(x),\(y) \(w)x\(h): " + String(text.prefix(200))
        }
        guard !boxes.isEmpty else { return "" }
        return "OCR text (global screen points):\n" + boxes.joined(separator: "\n")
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
