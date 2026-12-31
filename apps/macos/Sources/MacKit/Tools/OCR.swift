import CoreGraphics
import Foundation
import Vision

public struct OCRLine: Sendable, Equatable {
    public let text: String
    /// Normalized Vision bounding box (origin at the bottom-left).
    public let box: CGRect

    public init(text: String, box: CGRect) {
        self.text = text
        self.box = box
    }
}

/// On-device text recognition for the `screen_read` fallback and `wait`.
/// Runs Vision on a background queue so the main actor stays free.
public enum OCR {
    public static func recognizeText(in image: CGImage, fast: Bool = false) async -> String {
        let boxed = UncheckedBox(image)
        let lines: [OCRLine] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: recognizeSynchronously(in: boxed.value, fast: fast))
            }
        }
        return assembleLines(lines)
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
            lines.append(OCRLine(text: text, box: observation.boundingBox))
        }
        return lines
    }
}
