import AppKit
import Observation
import SwiftUI

/// Pure sizing and timing rules for the floating answer card.
public enum AnswerCardLayout {
    public static let maxWidth: CGFloat = 420
    public static let minWidth: CGFloat = 260
    public static let horizontalPadding: CGFloat = 16
    public static let maxCardHeight: CGFloat = 340
    public static let charactersPerLine = 46
    public static let minimumDismissDelay: TimeInterval = 6
    public static let secondsPerCharacter: TimeInterval = 1.0 / 18.0

    public static func size(for text: String) -> CGSize {
        let count = max(1, text.count)
        let longestLine = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(\.count)
            .max() ?? 1
        let estimatedColumns = min(charactersPerLine, max(18, longestLine + 4))
        let width = min(maxWidth, max(minWidth, CGFloat(estimatedColumns) * 7.4 + horizontalPadding * 2 + 4))
        let usableWidth = max(1, width - horizontalPadding * 2)
        let charsPerLine = max(16, Int(usableWidth / 7.4))
        let lines = max(1, Int(ceil(Double(count) / Double(charsPerLine))))
        let textHeight = CGFloat(lines) * 18 + 4
        let height = min(maxCardHeight, max(92, 44 + textHeight + 16))
        return CGSize(width: width.rounded(.up), height: height.rounded(.up))
    }

    /// Reading time: at least six seconds, longer for longer answers.
    public static func dismissDelay(for text: String) -> TimeInterval {
        max(minimumDismissDelay, Double(text.count) * secondsPerCharacter)
    }
}

/// Renders markdown-lite for the answer card without live links.
public enum AnswerMarkdown {
    public static func render(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        guard var attributed = try? AttributedString(markdown: text, options: options) else {
            return AttributedString(text)
        }
        let linkRanges = attributed.runs.compactMap { run -> Range<AttributedString.Index>? in
            attributed[run.range].link != nil ? run.range : nil
        }
        for range in linkRanges {
            attributed[range].link = nil
        }
        return attributed
    }
}

@MainActor
@Observable
final class AnswerCardModel {
    var text: String = ""
    var streaming: Bool = false
    var isPresented: Bool = false
}

@MainActor
final class AnswerCardRelay {
    var onCopy: (() -> Void)?
    var onClose: (() -> Void)?
    var onHover: ((Bool) -> Void)?
}

/// Non-activating panel that may become key so its Copy and Close buttons
/// work without bringing the app to the foreground.
private final class AnswerCardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct AnswerCardView: View {
    let model: AnswerCardModel
    let relay: AnswerCardRelay

    var body: some View {
        let size = AnswerCardLayout.size(for: model.text)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if model.streaming {
                    ProgressView()
                        .controlSize(.mini)
                }
                Spacer(minLength: 0)
                Button {
                    relay.onCopy?()
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(L10n.shared.t(.actionCopy))
                .accessibilityLabel(L10n.shared.t(.answerCopyLabel))

                Button {
                    relay.onClose?()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(L10n.shared.t(.actionClose))
                .accessibilityLabel(L10n.shared.t(.answerCloseLabel))
            }
            .font(.system(size: 11, weight: .semibold))

            ScrollView(.vertical, showsIndicators: false) {
                Text(model.text.isEmpty ? " " : AnswerMarkdown.render(model.text))
                    .font(.body)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(AnswerCardLayout.horizontalPadding)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .scaleEffect(model.isPresented ? 1 : 0.96, anchor: .topTrailing)
        .opacity(model.isPresented ? 1 : 0)
        .onHover { hovering in
            relay.onHover?(hovering)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.shared.t(.answerFromMac))
    }
}

/// Owns the floating answer card panel: top-right under the menu bar,
/// auto-dismissing after a reading delay that pauses while hovered.
@MainActor
final class AnswerCard {
    let model: AnswerCardModel

    private let relay: AnswerCardRelay
    private let panel: AnswerCardPanel
    private let hosting: NSHostingView<AnswerCardView>
    private var dismissTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var isShown = false
    private var isHovered = false
    private var currentText = ""

    init() {
        let model = AnswerCardModel()
        let relay = AnswerCardRelay()
        let view = AnswerCardView(model: model, relay: relay)
        let hosting = NSHostingView(rootView: view)
        let initialSize = AnswerCardLayout.size(for: "")
        let panel = AnswerCardPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.isExcludedFromWindowsMenu = true
        hosting.frame = NSRect(origin: .zero, size: initialSize)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        self.model = model
        self.relay = relay
        self.hosting = hosting
        self.panel = panel

        relay.onCopy = { [weak self] in self?.copyToPasteboard() }
        relay.onClose = { [weak self] in self?.hideCard() }
        relay.onHover = { [weak self] hovering in self?.hoverChanged(hovering) }
    }

    var isVisible: Bool { isShown }

    /// Shows a complete final answer. Replaces any previous card.
    func showAnswer(_ text: String) {
        dismissTask?.cancel()
        dismissTask = nil
        hideTask?.cancel()
        hideTask = nil
        currentText = text
        isHovered = false
        model.text = text
        model.streaming = false
        present()
        scheduleDismiss(after: AnswerCardLayout.dismissDelay(for: text))
    }

    /// Shows or updates live streaming text while the model is answering.
    func showStreaming(_ text: String) {
        dismissTask?.cancel()
        dismissTask = nil
        hideTask?.cancel()
        hideTask = nil
        currentText = text
        model.text = text
        model.streaming = true
        present()
    }

    /// Removes a live streaming card when its turn ended without a final
    /// answer (for example after cancellation). Final answers are kept.
    func finishStreaming() {
        guard isShown, model.streaming else { return }
        clear()
    }

    /// Clears the card without waiting for the dismiss timer.
    func clear() {
        dismissTask?.cancel()
        dismissTask = nil
        hideTask?.cancel()
        hideTask = nil
        currentText = ""
        model.text = ""
        model.streaming = false
        if isShown {
            isShown = false
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            model.isPresented = false
            if panel.isKeyWindow {
                panel.resignKey()
            }
        }
    }

    private func present() {
        let size = AnswerCardLayout.size(for: model.text)
        positionPanel(size: size)
        panel.ignoresMouseEvents = false
        if !isShown {
            isShown = true
            model.isPresented = false
            panel.orderFrontRegardless()
            Task { @MainActor [weak self] in
                guard let self, self.isShown else { return }
                let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                let animation: Animation = reduce
                    ? .easeOut(duration: 0.12)
                    : .spring(response: 0.3, dampingFraction: 0.82)
                withAnimation(animation) {
                    self.model.isPresented = true
                }
            }
        } else {
            panel.orderFrontRegardless()
            if !model.isPresented {
                withAnimation(.easeOut(duration: 0.15)) {
                    model.isPresented = true
                }
            }
        }
    }

    private func positionPanel(size: CGSize) {
        let screens = NSScreen.screens
        let screen = NSScreen.main ?? screens.first
        guard let screen else { return }
        let origin = OverlayGeometry.answerCardOrigin(
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            size: size
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func scheduleDismiss(after seconds: TimeInterval) {
        dismissTask?.cancel()
        guard !isHovered else { return }
        let delay = max(0.5, seconds)
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard let self, !Task.isCancelled, !self.isHovered else { return }
            self.hideCard()
        }
    }

    private func hoverChanged(_ hovering: Bool) {
        isHovered = hovering
        if hovering {
            dismissTask?.cancel()
            dismissTask = nil
        } else if isShown, !model.streaming {
            scheduleDismiss(after: AnswerCardLayout.dismissDelay(for: currentText))
        }
    }

    private func copyToPasteboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(currentText, forType: .string)
    }

    private func hideCard() {
        dismissTask?.cancel()
        dismissTask = nil
        hideTask?.cancel()
        guard isShown else { return }
        isShown = false
        panel.ignoresMouseEvents = true
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(.easeOut(duration: reduce ? 0.1 : 0.16)) {
            model.isPresented = false
        }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(reduce ? 120 : 180))
            guard let self, !self.isShown else { return }
            self.panel.orderOut(nil)
            if self.panel.isKeyWindow {
                self.panel.resignKey()
            }
        }
    }
}
