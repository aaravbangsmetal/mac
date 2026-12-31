import AppKit
import CoreGraphics
import Foundation

/// A user-dragged region in global top-left screen points.
public struct RegionSelection: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.width)
        self.height = Double(rect.height)
    }

    public var rect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public func dictionary(selected: Bool, status: String? = nil) -> [String: Any] {
        var output: [String: Any] = [
            "selected": selected,
            "x": Int(x.rounded()),
            "y": Int(y.rounded()),
            "w": Int(width.rounded()),
            "h": Int(height.rounded()),
        ]
        if let status { output["status"] = status }
        return output
    }
}

public enum RegionSelectionOutcome: Equatable, Sendable {
    case selected(RegionSelection)
    case cancelled
    case timedOut
}

private final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class SelectionView: NSView {
    var onFinish: ((CGPoint, CGPoint) -> Void)?
    private var startPoint: CGPoint?
    private var currentPoint: CGPoint?

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    private func screenPoint(for event: NSEvent) -> CGPoint? {
        guard let window else { return nil }
        return window.convertPoint(toScreen: event.locationInWindow)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        guard let point = screenPoint(for: event) else { return }
        startPoint = point
        currentPoint = point
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard startPoint != nil, let point = screenPoint(for: event) else { return }
        currentPoint = point
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = startPoint, let end = screenPoint(for: event) else { return }
        startPoint = nil
        currentPoint = nil
        needsDisplay = true
        onFinish?(start, end)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let boundsRect = bounds
        context.setFillColor(NSColor.black.withAlphaComponent(0.22).cgColor)
        context.fill(boundsRect)

        if let start = startPoint, let current = currentPoint, let window {
            let localStart = window.convertPoint(fromScreen: start)
            let localEnd = window.convertPoint(fromScreen: current)
            let selection = CGRect(
                x: min(localStart.x, localEnd.x),
                y: min(localStart.y, localEnd.y),
                width: abs(localEnd.x - localStart.x),
                height: abs(localEnd.y - localStart.y)
            )
            if selection.width >= 1, selection.height >= 1 {
                context.clear(selection)
                context.setStrokeColor(NSColor.controlAccentColor.cgColor)
                context.setLineWidth(2)
                context.stroke(selection.insetBy(dx: 1, dy: 1))
            }
        }
    }
}

/// Full-desktop crosshair overlay for `ui_select_region`. Unlike the cursor
/// and mark panels this one accepts mouse events, but only while a selection
/// is active; it closes on mouse-up, Esc, timeout or cancellation and never
/// captures pixels itself.
@MainActor
public final class RegionSelector {
    private var panel: SelectionPanel?
    private var view: SelectionView?
    private var continuation: CheckedContinuation<RegionSelectionOutcome, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var keyMonitor: Any?

    public init() {}

    public var isSelecting: Bool { panel != nil }

    public func select(timeoutMs: Int) async -> RegionSelectionOutcome {
        if isSelecting {
            cancel()
        }
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                self.begin(continuation: continuation, timeoutMs: timeoutMs)
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        })
    }

    private func begin(continuation: CheckedContinuation<RegionSelectionOutcome, Never>, timeoutMs: Int) {
        guard let desktop = desktopFrame() else {
            continuation.resume(returning: .cancelled)
            return
        }
        self.continuation = continuation

        let panel = SelectionPanel(
            contentRect: desktop,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.isExcludedFromWindowsMenu = true
        panel.setFrame(desktop, display: true)

        let view = SelectionView(frame: CGRect(origin: .zero, size: desktop.size))
        view.autoresizingMask = [.width, .height]
        view.onFinish = { [weak self] start, end in
            let rect = OverlayGeometry.selectionRect(from: start, to: end, desktopFrame: desktop)
            guard rect.width >= 4, rect.height >= 4 else {
                self?.finish(.cancelled)
                return
            }
            self?.finish(.selected(RegionSelection(rect: rect)))
        }
        panel.contentView = view
        self.panel = panel
        self.view = view

        NSApp?.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        NSCursor.crosshair.set()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancel()
                return nil
            }
            return event
        }
        let timeout = max(200, timeoutMs)
        timeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(timeout))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.finish(.timedOut)
        }
    }

    public func cancel() {
        finish(.cancelled)
    }

    private func finish(_ outcome: RegionSelectionOutcome) {
        timeoutTask?.cancel()
        timeoutTask = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let panel {
            panel.orderOut(nil)
            panel.contentView = nil
            self.panel = nil
        }
        view = nil
        NSCursor.arrow.set()
        let waiting = continuation
        continuation = nil
        waiting?.resume(returning: outcome)
    }

    private func desktopFrame() -> CGRect? {
        let frames = NSScreen.screens.map(\.frame)
        let desktop = OverlayGeometry.desktopFrame(frames)
        guard desktop.width > 0, desktop.height > 0 else { return nil }
        return desktop
    }
}
