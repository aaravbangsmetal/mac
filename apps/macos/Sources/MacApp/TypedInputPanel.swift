import AppKit
import Observation
import SwiftUI
import MacKit

/// Small observable model for the typed request field so the panel can refocus
/// the field each time it is shown without rebuilding the window.
@MainActor
@Observable
final class TypedInputModel {
    var draft: String = ""
    var showCount: Int = 0
}

/// Floating panel that catches Esc and routes it to the close handler even
/// while the text field is first responder.
@MainActor
final class TypedInputWindow: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

@MainActor
struct TypedInputView: View {
    @Bindable var model: TypedInputModel
    let onSubmit: (String) -> Void
    let onCancel: () -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        @Bindable var l10n = L10n.shared
        VStack(alignment: .leading, spacing: 10) {
            TextField(l10n.t(.typedInputPlaceholder), text: $model.draft)
                .textFieldStyle(.roundedBorder)
                .font(.body)
                .focused($fieldFocused)
                .onSubmit { submit() }
                .accessibilityLabel(l10n.t(.typedInputRequestLabel))
            HStack(spacing: 8) {
                Text(l10n.t(.typedInputHint))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Button(l10n.t(.actionCancel)) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(l10n.t(.actionSend)) { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 460)
        .onAppear { fieldFocused = true }
        .onChange(of: model.showCount) { _, _ in
            fieldFocused = true
        }
    }

    private var trimmed: String {
        model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submit() {
        let text = trimmed
        guard !text.isEmpty else { return }
        model.draft = ""
        onSubmit(text)
    }
}

/// Owns the small "Type to Mac" window. The app activates only while this
/// panel is on screen, and returns activation to the previous app when hidden.
@MainActor
final class TypedInputPanel: NSObject, NSWindowDelegate {
    private let coordinator: AppCoordinator
    private let model = TypedInputModel()
    private var panel: TypedInputWindow?
    private var previousApp: NSRunningApplication?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        super.init()
    }

    func show() {
        if panel == nil {
            buildPanel()
        }
        guard let panel else { return }
        panel.title = L10n.shared.t(.typedInputTitle)
        if !NSApp.isActive {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApp = front
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        model.showCount += 1
    }

    private func buildPanel() {
        let view = TypedInputView(
            model: model,
            onSubmit: { [weak self] text in
                guard let self else { return }
                self.coordinator.sendTyped(text)
                self.hide()
            },
            onCancel: { [weak self] in self?.hide() }
        )
        let hosting = NSHostingView(rootView: view)
        let fitting = hosting.fittingSize
        let size = NSSize(width: 460, height: max(96, fitting.height))
        let window = TypedInputWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.shared.t(.typedInputTitle)
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.isMovableByWindowBackground = true
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        window.setContentSize(size)
        window.center()
        window.delegate = self
        window.onCancel = { [weak self] in self?.hide() }
        self.panel = window
    }

    private func hide() {
        panel?.orderOut(nil)
        restorePreviousApp()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        restorePreviousApp()
        return false
    }

    private func restorePreviousApp() {
        guard let previous = previousApp else { return }
        previousApp = nil
        if !previous.isTerminated {
            previous.activate(options: [])
        }
    }
}
