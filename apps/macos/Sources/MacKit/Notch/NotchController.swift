import AppKit
import Observation
import SwiftUI

/// Value snapshot of everything the notch shows.
public struct NotchState: Equatable, Sendable {
    public var phase: NotchPhase
    public var level: Float
    public var partialText: String
    public var stepLabel: String?
    public var stepStatus: StepStatus?
    public var notice: NoticeState?
    public var confirmation: ConfirmationRequest?
    public var line: String?

    public init(
        phase: NotchPhase = .idle,
        level: Float = 0,
        partialText: String = "",
        stepLabel: String? = nil,
        stepStatus: StepStatus? = nil,
        notice: NoticeState? = nil,
        confirmation: ConfirmationRequest? = nil,
        line: String? = nil
    ) {
        self.phase = phase
        self.level = level
        self.partialText = partialText
        self.stepLabel = stepLabel
        self.stepStatus = stepStatus
        self.notice = notice
        self.confirmation = confirmation
        self.line = line
    }

    public init(session: SessionState) {
        self.init(
            phase: session.phase,
            level: session.level,
            partialText: session.partialText,
            stepLabel: session.stepLabel,
            stepStatus: session.stepStatus,
            notice: session.notice,
            confirmation: session.confirmation,
            line: session.line
        )
    }
}

/// Pure layout rules for the notch panel and its black shape.
public enum NotchLayout {
    /// Compact shape on a display with a hardware notch.
    public static let compactWidth: CGFloat = 220
    public static let compactHeight: CGFloat = 34
    /// Compact black pill on an external display without a hardware notch.
    public static let pillWidth: CGFloat = 168
    public static let pillHeight: CGFloat = 28
    /// Expanded shape sizes.
    public static let expandedWidth: CGFloat = 420
    public static let pillExpandedWidth: CGFloat = 388
    public static let maxShapeHeight: CGFloat = 240
    /// Gap between the physical screen top and the pill on notchless displays.
    public static let pillTopGap: CGFloat = 6

    public static func isExpanded(for state: NotchState) -> Bool {
        if state.confirmation != nil || state.notice != nil || state.line != nil {
            return true
        }
        if let step = state.stepLabel, !step.isEmpty {
            return true
        }
        if !state.partialText.isEmpty {
            return true
        }
        switch state.phase {
        case .thinking, .acting, .speaking, .failed:
            return true
        case .idle, .listening:
            return false
        }
    }

    public static func size(for state: NotchState, hasHardwareNotch: Bool) -> CGSize {
        let compact = hasHardwareNotch
            ? CGSize(width: compactWidth, height: compactHeight)
            : CGSize(width: pillWidth, height: pillHeight)
        guard isExpanded(for: state) else { return compact }

        var height: CGFloat = 50
        if !state.partialText.isEmpty {
            let lines = min(2, max(1, Int(ceil(Double(state.partialText.count) / 42.0))))
            height += CGFloat(lines) * 18 + 4
        }
        if let step = state.stepLabel, !step.isEmpty {
            height += 24
        }
        if state.notice != nil {
            height += 66
        }
        if state.confirmation != nil {
            height += 74
        }
        if state.line != nil {
            height += 22
        }
        height = min(max(height, 44), maxShapeHeight)
        let width = hasHardwareNotch ? expandedWidth : pillExpandedWidth
        return CGSize(width: width, height: height)
    }

    /// Panel frame size. It tracks the shape (plus the small top gap on
    /// notchless displays) so an interactive notch only captures clicks over
    /// the black shape itself, never over the transparent area beneath it.
    public static func panelSize(for state: NotchState, hasHardwareNotch: Bool) -> CGSize {
        let shape = size(for: state, hasHardwareNotch: hasHardwareNotch)
        return CGSize(
            width: shape.width,
            height: shape.height + (hasHardwareNotch ? 0 : pillTopGap)
        )
    }
}

/// Mutable, observable model observed by `NotchView`.
@MainActor
@Observable
public final class NotchModel {
    public var phase: NotchPhase = .idle
    public var level: Float = 0
    public var partialText: String = ""
    public var stepLabel: String?
    public var stepStatus: StepStatus?
    public var notice: NoticeState?
    public var confirmation: ConfirmationRequest?
    public var line: String?
    public var isExpanded: Bool = false
    public var isPresented: Bool = false
    public var hasHardwareNotch: Bool = false

    public init() {}

    public var snapshot: NotchState {
        NotchState(
            phase: phase,
            level: level,
            partialText: partialText,
            stepLabel: stepLabel,
            stepStatus: stepStatus,
            notice: notice,
            confirmation: confirmation,
            line: line
        )
    }

    func apply(_ state: NotchState) {
        phase = state.phase
        level = state.level
        partialText = state.partialText
        stepLabel = state.stepLabel
        stepStatus = state.stepStatus
        notice = state.notice
        confirmation = state.confirmation
        line = state.line
    }
}

/// Indirection so SwiftUI buttons can reach the controller without a retain
/// cycle between the hosting view and the controller.
@MainActor
final class NotchActionRelay {
    var onAllow: ((String) -> Void)?
    var onDeny: ((String) -> Void)?
    var onOpenSettings: ((String?) -> Void)?
    var onStop: (() -> Void)?
}

/// Owns the notch panel and drives show (two-step spring) and hide
/// (three-step collapse) transitions while respecting Reduce Motion.
@MainActor
public final class NotchController {
    public let model: NotchModel

    public var onAllow: ((String) -> Void)?
    public var onDeny: ((String) -> Void)?
    public var onOpenSettings: ((String?) -> Void)?
    public var onStop: (() -> Void)?

    private let relay: NotchActionRelay
    private let hosting: NSHostingView<NotchView>
    private let panel: NotchPanel
    private var hideTask: Task<Void, Never>?
    private var isShown = false
    private var showGeneration = 0
    private var lastShownState: NotchState?

    public init() {
        let model = NotchModel()
        let relay = NotchActionRelay()
        let view = NotchView(model: model, relay: relay)
        let hosting = NSHostingView(rootView: view)
        let panel = NotchPanel(contentRect: NSRect(origin: .zero, size: NotchLayout.panelSize(for: NotchState(), hasHardwareNotch: false)))
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        self.model = model
        self.relay = relay
        self.hosting = hosting
        self.panel = panel

        relay.onAllow = { [weak self] id in self?.onAllow?(id) }
        relay.onDeny = { [weak self] id in self?.onDeny?(id) }
        relay.onOpenSettings = { [weak self] target in self?.onOpenSettings?(target) }
        relay.onStop = { [weak self] in self?.onStop?() }

        positionPanel(for: NotchState())
    }

    /// Updates the notch content. The first call orders the panel front with
    /// compact content and expands on the next runloop tick; later calls
    /// animate from the current shape to the new size.
    public func show(state: NotchState) {
        hideTask?.cancel()
        hideTask = nil
        positionPanel(for: state)

        if isShown, lastShownState == state {
            applyInteractivity(state)
            return
        }
        lastShownState = state

        showGeneration += 1
        let generation = showGeneration
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let animation: Animation = reduce
            ? .easeOut(duration: 0.15)
            : .spring(response: 0.35, dampingFraction: 0.75)
        let expanded = NotchLayout.isExpanded(for: state)

        if !isShown {
            isShown = true
            var compact = state
            compact.phase = (state.phase == .listening || state.phase == .speaking) ? state.phase : .listening
            compact.partialText = ""
            compact.stepLabel = nil
            compact.stepStatus = nil
            compact.notice = nil
            compact.confirmation = nil
            compact.line = nil
            model.apply(compact)
            model.isExpanded = false
            model.isPresented = false
            panel.orderFrontRegardless()
            applyInteractivity(state)

            // Two-step show: order the panel front compact, then expand on the
            // next tick so SwiftUI animates from the compact silhouette.
            Task { @MainActor [weak self] in
                guard let self, self.isShown, self.showGeneration == generation else { return }
                withAnimation(animation) {
                    self.model.apply(state)
                    self.model.isExpanded = expanded
                    self.model.isPresented = true
                }
                self.applyInteractivity(state)
            }
        } else {
            withAnimation(animation) {
                model.apply(state)
                model.isExpanded = expanded
                model.isPresented = true
            }
            applyInteractivity(state)
        }
    }

    /// Collapses the content, fades the shape on the next beat, then orders
    /// the panel out after about 0.65 s.
    public func hide() {
        guard isShown, hideTask == nil else { return }
        showGeneration += 1
        lastShownState = nil

        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let collapse: Animation = reduce
            ? .easeOut(duration: 0.12)
            : .spring(response: 0.28, dampingFraction: 0.82)

        withAnimation(collapse) {
            model.isExpanded = false
            model.partialText = ""
            model.stepLabel = nil
            model.stepStatus = nil
            model.notice = nil
            model.confirmation = nil
            model.line = nil
        }
        panel.isInteractive = false
        if panel.isKeyWindow {
            panel.resignKey()
        }

        hideTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: reduce ? 0.01 : 0.12)) {
                self.model.isPresented = false
                self.model.phase = .idle
                self.model.level = 0
            }
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self.panel.orderOut(nil)
            self.isShown = false
            self.hideTask = nil
        }
    }

    /// Fast path for live audio levels so the shape does not recompute.
    public func setLevel(_ level: Float) {
        let safe = level.isFinite ? level : 0
        model.level = min(max(safe, 0), 1)
    }

    public var isVisible: Bool { isShown }

    private func currentScreen() -> NSScreen? {
        NSScreen.main ?? NSScreen.screens.first
    }

    /// Keeps the panel frame equal to the shape so the transparent area below
    /// the notch never swallows clicks while the panel accepts mouse events.
    private func positionPanel(for state: NotchState) {
        guard let screen = currentScreen() else { return }
        let hasNotch = screen.safeAreaInsets.top > 0
        model.hasHardwareNotch = hasNotch
        let frameSize = NotchLayout.panelSize(for: state, hasHardwareNotch: hasNotch)
        let origin = OverlayGeometry.panelOriginTopCenter(
            screenFrame: screen.frame,
            size: frameSize
        )
        let frame = NSRect(origin: origin, size: frameSize)
        if panel.frame != frame {
            panel.setFrame(frame, display: false)
        }
        if hosting.frame.size != frameSize {
            hosting.frame = NSRect(origin: .zero, size: frameSize)
        }
    }

    private func applyInteractivity(_ state: NotchState) {
        let hasStop = state.phase == .thinking || state.phase == .acting
        let interactive = state.confirmation != nil || (state.notice?.open != nil) || hasStop
        panel.isInteractive = interactive
        if state.confirmation != nil {
            // Non-activating panels can become key without activating the app;
            // this lets the Deny/Allow buttons (and Esc) receive input while
            // the user's app stays active in the menu bar.
            panel.makeKey()
        } else if panel.isKeyWindow {
            panel.resignKey()
        }
    }
}
