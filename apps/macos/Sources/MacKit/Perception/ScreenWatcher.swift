import Foundation
import CoreGraphics

/// A compact, non-reversible screen signature: average Sobel edge energy per
/// tile plus overall luminance. It holds no pixels or readable content.
public struct FrameSignature: Equatable, Sendable {
    /// 48 tile values (8 columns by 6 rows), normalized to 0...1.
    public let cells: [Float]
    /// Mean luminance of the downscaled frame, 0...1.
    public let meanLuminance: Float

    public init(cells: [Float], meanLuminance: Float) {
        self.cells = cells
        self.meanLuminance = meanLuminance
    }
}

/// Pure screen-signature math over a 96x54 luminance thumbnail.
public enum ScreenSignature {
    public static let tileColumns = 8
    public static let tileRows = 6
    public static let tileCount = tileColumns * tileRows
    public static let thumbnailWidth = 96
    public static let thumbnailHeight = 54
    /// Deltas below this are treated as caret blink or compression noise.
    public static let noiseThreshold: Float = 0.02

    /// Downscales to 96x54 luminance, computes Sobel gradient magnitude per
    /// pixel and averages it into 8x6 tiles.
    public static func from(cgImage: CGImage) -> FrameSignature? {
        let width = thumbnailWidth
        let height = thumbnailHeight
        guard cgImage.width > 0, cgImage.height > 0,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue
              ) else {
            return nil
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let raw = context.data else { return nil }
        let bytesPerRow = context.bytesPerRow
        let pixels = raw.bindMemory(to: UInt8.self, capacity: bytesPerRow * height)

        func luminance(_ x: Int, _ y: Int) -> Double {
            Double(pixels[y * bytesPerRow + x])
        }

        var totalLuminance = 0.0
        for y in 0..<height {
            for x in 0..<width {
                totalLuminance += luminance(x, y)
            }
        }
        let meanLuminance = Float(totalLuminance / Double(width * height) / 255.0)

        var tileSums = [Double](repeating: 0, count: tileCount)
        var tileCounts = [Double](repeating: 0, count: tileCount)

        // Interior pixels only; borders have no full Sobel neighborhood.
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let topLeft = luminance(x - 1, y - 1)
                let top = luminance(x, y - 1)
                let topRight = luminance(x + 1, y - 1)
                let left = luminance(x - 1, y)
                let right = luminance(x + 1, y)
                let bottomLeft = luminance(x - 1, y + 1)
                let bottom = luminance(x, y + 1)
                let bottomRight = luminance(x + 1, y + 1)

                let gx = -topLeft - 2 * left - bottomLeft + topRight + 2 * right + bottomRight
                let gy = -topLeft - 2 * top - topRight + bottomLeft + 2 * bottom + bottomRight
                let magnitude = min(1.0, hypot(gx, gy) / 1020.0)

                let tileX = min(tileColumns - 1, x * tileColumns / width)
                let tileY = min(tileRows - 1, y * tileRows / height)
                let index = tileY * tileColumns + tileX
                tileSums[index] += magnitude
                tileCounts[index] += 1
            }
        }

        var cells = [Float](repeating: 0, count: tileCount)
        for index in 0..<tileCount {
            if tileCounts[index] > 0 {
                cells[index] = Float(tileSums[index] / tileCounts[index])
            }
        }
        return FrameSignature(cells: cells, meanLuminance: meanLuminance)
    }

    /// Mean absolute tile-energy change plus a luminance term. Identical
    /// signatures return zero and changes below `noiseThreshold` are ignored.
    public static func delta(_ a: FrameSignature, _ b: FrameSignature) -> Float {
        guard a.cells.count == b.cells.count, !a.cells.isEmpty else {
            return a.cells.isEmpty && b.cells.isEmpty && a.meanLuminance == b.meanLuminance ? 0 : 1
        }
        var sum: Float = 0
        for index in 0..<a.cells.count {
            sum += abs(a.cells[index] - b.cells[index])
        }
        let tileDifference = sum / Float(a.cells.count)
        let luminanceDifference = abs(a.meanLuminance - b.meanLuminance) * 0.35
        let value = min(1, tileDifference + luminanceDifference)
        return value < noiseThreshold ? 0 : value
    }
}

/// What the screen appears to be doing right now.
public enum ScreenMotion: String, Sendable {
    case unknown
    case still
    case moving
}

/// Pure state machine that turns per-frame deltas into motion states.
public struct ScreenWatchState: Sendable {
    public let moveThreshold: Float
    public let settleFrames: Int
    public let settleMs: Double
    public private(set) var motion: ScreenMotion = .unknown

    private var quietStreak = 0
    private var quietSince: Double?

    public init(
        moveThreshold: Float = ScreenSignature.noiseThreshold,
        settleFrames: Int = 3,
        settleMs: Double = 600
    ) {
        self.moveThreshold = max(0, moveThreshold)
        self.settleFrames = max(1, settleFrames)
        self.settleMs = max(0, settleMs)
    }

    public mutating func reset() {
        motion = .unknown
        quietStreak = 0
        quietSince = nil
    }

    /// Feeds one frame delta and its timestamp in seconds. Returns the new
    /// motion state. A single quiet frame never settles; any moving frame
    /// resets the consecutive quiet streak.
    @discardableResult
    public mutating func feed(delta: Float, at time: Double) -> ScreenMotion {
        if delta > moveThreshold {
            motion = .moving
            quietStreak = 0
            quietSince = nil
            return motion
        }

        if motion == .still {
            return motion
        }

        if quietSince == nil {
            quietSince = time
        }
        quietStreak += 1
        let elapsedMs = max(0, (time - (quietSince ?? time)) * 1000.0)
        let settled = quietStreak >= settleFrames && elapsedMs >= settleMs
        if settled {
            motion = .still
            quietStreak = 0
            quietSince = nil
        }
        return motion
    }
}

/// Polls a frame provider, computes a signature away from the main actor and
/// reports debounced motion transitions. No pixels are stored or logged.
@MainActor
public final class ScreenWatcher {
    public var frameProvider: (() async -> CGImage?)?
    public var onMotion: ((ScreenMotion) -> Void)?
    public var pollingInterval: TimeInterval
    public private(set) var state = ScreenWatchState()
    public private(set) var isRunning = false

    private var lastSignature: FrameSignature?
    private var lastReportedMotion: ScreenMotion = .unknown

    // Cancelled from deinit, which is nonisolated.
    private nonisolated(unsafe) var task: Task<Void, Never>?

    public init(pollingInterval: TimeInterval = 0.25) {
        self.pollingInterval = max(0.05, pollingInterval)
    }

    deinit {
        task?.cancel()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        state = ScreenWatchState()
        lastSignature = nil
        lastReportedMotion = .unknown

        task?.cancel()
        let fallbackInterval = max(0.05, pollingInterval)
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                let interval = max(0.01, self?.pollingInterval ?? fallbackInterval)
                let nanoseconds = UInt64(interval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
        }
    }

    public func stop() {
        isRunning = false
        task?.cancel()
        task = nil
        lastSignature = nil
        lastReportedMotion = .unknown
        state = ScreenWatchState()
    }

    private func pollOnce() async {
        guard isRunning, let provider = frameProvider else { return }
        guard let image = await provider() else { return }
        guard isRunning else { return }

        let signature = await Task.detached(priority: .utility) {
            ScreenSignature.from(cgImage: image)
        }.value
        guard isRunning, let signature else { return }

        let delta: Float
        if let lastSignature {
            delta = ScreenSignature.delta(lastSignature, signature)
        } else {
            delta = 0
        }
        lastSignature = signature

        let now = ProcessInfo.processInfo.systemUptime
        let motion = state.feed(delta: delta, at: now)
        if motion != lastReportedMotion {
            lastReportedMotion = motion
            onMotion?(motion)
        }
    }
}
