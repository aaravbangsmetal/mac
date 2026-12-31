import CoreGraphics
import Foundation
import Vision

public struct OCRLine: Sendable, Equatable {
    public let text: String
    /// Normalized Vision bounding box (origin at the bottom-left).
    public let box: CGRect

    let confidence: Float

    public init(text: String, box: CGRect) {
        self.init(text: text, box: box, confidence: 0)
    }

    init(text: String, box: CGRect, confidence: Float) {
        self.text = text
        self.box = box
        self.confidence = confidence
    }
}

/// On-device text recognition for the `screen_read` fallback and `wait`.
/// Runs Vision on a background queue so the main actor stays free.
public enum OCR {
    public static func recognizeText(in image: CGImage, fast: Bool = false) async -> String {
        assembleLines(await recognizeLines(in: image, fast: fast))
    }

    static func recognizeLines(in image: CGImage, fast: Bool) async -> [OCRLine] {
        let boxed = UncheckedBox(image)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: recognizeSynchronously(in: boxed.value, fast: fast))
            }
        }
    }

    /// Groups observations into visual rows (top to bottom, left to right).
    public static func assembleLines(_ lines: [OCRLine]) -> String {
        let sorted = lines.sorted { a, b in
            if a.box.midY != b.box.midY { return a.box.midY > b.box.midY }
            return a.box.minX < b.box.minX
        }
        var rows: [[OCRLine]] = []
        for line in sorted {
            if let first = rows.last?.first, abs(first.box.midY - line.box.midY) <= 0.012 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.map { row in
            row.sorted { $0.box.minX < $1.box.minX }
                .map(\.text)
                .joined(separator: " ")
        }.joined(separator: "\n")
    }

    private static func recognizeSynchronously(in image: CGImage, fast: Bool) -> [OCRLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = !fast
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let results = request.results else { return [] }
        var lines: [OCRLine] = []
        lines.reserveCapacity(results.count)
        for observation in results {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            lines.append(OCRLine(text: text, box: observation.boundingBox, confidence: candidate.confidence))
        }
        return lines
    }
}
