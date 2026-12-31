import AppKit
import Foundation

/// Owns the three overlay surfaces — cursor, answer card and marks — and
/// connects them to the presentation bridge used by tool calls.
///
/// Every panel is borderless, non-activating, at shielding level, present on
/// all spaces and excluded from captures. Only the answer card accepts mouse
/// events, so the cursor and marks never intercept clicks.
@MainActor
public final class OverlayController {
    public static let shared = OverlayController()

    private let cursor = CursorPanel()
    private let answerCard = AnswerCard()
    private let marks = MarkOverlay()
    private let numbers = NumberOverlay()
    private let regionSelector = RegionSelector()
    private let annotations = OverlayAnnotationOverlay()

    /// Last known cursor position in global top-left screen points. Kept
    /// while hidden so the next glide starts where Mac left off.
    private var currentPoint: CGPoint?
    private var glideTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?

    private init() {
        let bridge = OverlayBridge.shared
        bridge.clickHandler = { [weak self] point in self?.click(at: point) }
        bridge.pointHandler = { [weak self] x, y, label in
            self?.point(to: CGPoint(x: x, y: y), label: label)
        }
        bridge.textHandler = { [weak self] text, _, _ in
            self?.showAnswer(text)
        }
        bridge.markHandler = { [weak self] arguments in
            self?.drawMark(arguments)
        }
        bridge.numberedTargetsHandler = { [weak self] items in
            self?.showNumbers(items)
        }
        bridge.clearMarksHandler = { [weak self] in
            self?.clearMarks()
        }
        bridge.selectRegionHandler = { [weak self] timeoutMs in
            guard let self else { return ["selected": false, "status": "cancelled"] }
            return await self.selectRegion(timeoutMs: timeoutMs)
        }
        OverlayAnnotationBridge.shared.handler = { [weak self] command in
            guard let self else {
                return .failure(ToolErrorCode.unsupported, "Overlay annotations are unavailable.")
            }
            return self.annotations.perform(command)
        }
    }

    // MARK: - Timing

    /// Glide duration for a pointer travel distance: 80–160 ms.
    public static func glideDuration(distance: CGFloat) -> TimeInterval {
        let clamped = max(0, Double(distance))
        return min(0.16, max(0.08, 0.08 + clamped / 2400.0))
    }

    // MARK: - Cursor

    /// Glides the cursor panel to a global top-left screen point and shows it.
    /// The move is eased over 80–160 ms in ~120 Hz steps on the main actor; no
    /// frame ever blocks, and the cursor hides ~0.8 s after the last action.
    public func point(to target: CGPoint, label: String? = nil) {
        guard target.x.isFinite, target.y.isFinite else { return }
        hideTask?.cancel()
        hideTask = nil
        glideTask?.cancel()
        glideTask = nil

        let desktop = desktopFrame()
        guard desktop.width > 0, desktop.height > 0 else { return }

        let origin: CGPoint
        if let currentPoint {
            origin = currentPoint
        } else {
            // First move begins where the real pointer is, so the visible
            // cursor glides in from where the user is looking.
            origin = OverlayGeometry.topLeftPoint(
                fromAppKit: NSEvent.mouseLocation,
                desktopFrame: desktop
            )
            placeCursor(at: origin, desktop: desktop)
        }
        cursor.show()

        let dx = target.x - origin.x
        let dy = target.y - origin.y
        let distance = hypot(dx, dy)
        guard distance >= 0.5 else {
            currentPoint = target
            placeCursor(at: target, desktop: desktop)
            scheduleAutoHide()
            return
        }

        let duration = Self.glideDuration(distance: distance)
        let frames = max(1, Int((duration * 120.0).rounded(.up)))
        glideTask = Task { @MainActor [weak self] in
            for frame in 1...frames {
                if Task.isCancelled { return }
                let progress = Double(frame) / Double(frames)
                let eased = 1.0 - pow(1.0 - progress, 3.0)
                let step = CGFloat(eased)
                let point = CGPoint(x: origin.x + dx * step, y: origin.y + dy * step)
                guard let self else { return }
                self.currentPoint = point
                self.placeCursor(at: point, desktop: desktop)
                if frame < frames {
                    do {
                        try await Task.sleep(for: .milliseconds(8))
                    } catch {
                        return
                    }
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.currentPoint = target
            self.placeCursor(at: target, desktop: desktop)
            self.scheduleAutoHide()
        }
    }

    /// Shows the cursor at the click point, plays the ripple halo and schedules
    /// the cursor to hide after the idle delay.
    public func click(at point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        hideTask?.cancel()
        hideTask = nil
        glideTask?.cancel()
        glideTask = nil

        let desktop = desktopFrame()
        guard desktop.width > 0, desktop.height > 0 else { return }
        currentPoint = point
        placeCursor(at: point, desktop: desktop)
        cursor.show()
        cursor.pulse()
        scheduleAutoHide()
    }

    /// Hides the cursor immediately and cancels any pending motion or hide.
    public func hideCursor() {
        glideTask?.cancel()
        glideTask = nil
        hideTask?.cancel()
        hideTask = nil
        cursor.hide()
    }

    /// Feedback and cleanup when physical user input takes over and cancels
    /// the active turn. Stops the cursor glide, plays a brief cancel dip on
    /// the cursor and hides it, cancels any active region selection, ends a
    /// streaming answer card, and clears transient marks and numbered targets.
    ///
    /// User annotations are intentionally preserved, including an active
    /// annotation text editor, because the same physical input may be the user
    /// editing them. Use `clearEphemeral()` for full session cleanup, or
    /// `cancelTransientInteractions()` when only region selection and the
    /// annotation editor should be released.
    public func interruptForUserInput() {
        glideTask?.cancel()
        glideTask = nil
        hideTask?.cancel()
        hideTask = nil
        if cursor.isShown {
            cursor.cancelFeedback()
            let delay = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 80 : 200
            hideTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.hideCursor()
            }
        } else {
            cursor.hide()
        }
        regionSelector.cancel()
        answerCard.finishStreaming()
        marks.clear()
        numbers.clear()
    }

    // MARK: - Answer card

    /// Shows a completed answer in the floating card, replacing any previous
    /// answer. Callers decide whether to speak the text.
    public func showAnswer(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        answerCard.showAnswer(text)
    }

    /// Streams partial answer text into the card while the model is replying.
    public func showStreaming(_ text: String) {
        guard !text.isEmpty else { return }
        answerCard.showStreaming(text)
    }

    /// Ends the current turn visually: the cursor goes away and an unfinished
    /// streaming card is dropped. A completed answer card stays for reading.
    /// Annotations are independent user work and stay on screen.
    public func finishTurn() {
        hideCursor()
        answerCard.finishStreaming()
    }

    /// Clears every transient overlay surface (idle / stopped session).
    public func clearEphemeral() {
        hideCursor()
        answerCard.clear()
        marks.clear()
        numbers.clear()
        regionSelector.cancel()
        annotations.clear()
    }

    /// Cancels any active region selection and releases the annotation text
    /// editor. Called on interrupt and stop so a crosshair overlay can never
    /// outlive its turn; annotations themselves stay until removed.
    public func cancelTransientInteractions() {
        regionSelector.cancel()
        annotations.finishEditingIfNeeded()
    }

    // MARK: - Marks and numbered targets

    private func drawMark(_ arguments: [String: Any]) {
        guard let spec = MarkSpec.parse(arguments) else { return }
        guard spec.rect.origin.x.isFinite, spec.rect.origin.y.isFinite,
              spec.rect.width.isFinite, spec.rect.height.isFinite else { return }
        marks.add(spec)
    }

    private func showNumbers(_ items: [[String: Any]]) {
        let targets = OverlayNumbers.parsePayload(items)
        if targets.isEmpty {
            numbers.clear()
        } else {
            numbers.show(targets)
        }
    }

    /// Clears drawn marks, numbered targets and annotations. Called by
    /// `clear_marks` and when a fresh snapshot invalidates numbered references.
    public func clearMarks() {
        marks.clear()
        numbers.clear()
        annotations.clear()
    }

    public func clearNumbers() {
        numbers.clear()
    }

    // MARK: - Region selection

    private func selectRegion(timeoutMs: Int) async -> [String: Any] {
        let outcome = await regionSelector.select(timeoutMs: timeoutMs)
        switch outcome {
        case .selected(let selection):
            return selection.dictionary(selected: true)
        case .cancelled:
            return ["selected": false, "status": "cancelled"]
        case .timedOut:
            return ["selected": false, "status": "timed_out"]
        }
    }

    // MARK: - Helpers

    private func desktopFrame() -> CGRect {
        OverlayGeometry.desktopFrame(NSScreen.screens.map(\.frame))
    }

    private func placeCursor(at point: CGPoint, desktop: CGRect) {
        cursor.setPosition(topLeft: point, desktopFrame: desktop)
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(800))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.hideCursor()
        }
    }
}
