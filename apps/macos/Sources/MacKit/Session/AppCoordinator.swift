import AppKit
import Foundation
import Observation

/// Owns the app's long-lived objects and turns engine events into UI state and
/// side effects. All work happens on the main actor; tool execution and the
/// engine bridge suspend or hop threads on their own.
@MainActor
@Observable
public final class AppCoordinator {
    /// Observable presentation state for the notch and overlays.
    public private(set) var state = SessionState()

    private let core = CoreClient()
    private let tools = ToolRegistry()
    private let voice = VoiceController()
    private let notch = NotchController()
    private let overlay = OverlayController.shared

    @ObservationIgnored private var reducer = SessionReducer()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var lineTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledLine: String?

    public init() {}

    public var isSessionOpen: Bool { reducer.state.sessionOpen }

    // MARK: - Lifecycle

    public func start() {
        guard !started else { return }
        started = true

        notch.onAllow = { [weak self] id in self?.confirm(id: id, allow: true) }
        notch.onDeny = { [weak self] id in self?.confirm(id: id, allow: false) }
        notch.onOpenSettings = { [weak self] open in self?.openSettings(open: open) }
        notch.onStop = { [weak self] in self?.interrupt() }

        wireVoice()

        core.onEvent = { [weak self] message in self?.handle(message) }
        core.start()

        sendConfigure()
        SettingsStore.shared.onChange = { [weak self] in self?.sendConfigure() }

        publish()
    }

    /// Stops voice and the engine reader. Called on app termination.
    public func stop() {
        guard started else { return }
        started = false
        lineTask?.cancel()
        lineTask = nil
        scheduledLine = nil
        SettingsStore.shared.onChange = nil
        voice.stop()
        core.stop()
    }

    private func sendConfigure() {
        guard started else { return }
        var message = SettingsStore.shared.configureMessage()
        message["type"] = "configure"
        message["speak"] = SettingsStore.shared.speakAnswers
        core.send(message)
    }

    // MARK: - Voice

    private func wireVoice() {
        voice.onPartial = { [weak self] text in
            guard let self, self.started, self.reducer.state.sessionOpen else { return }
            self.reducer.notePartial(text)
            self.state = self.reducer.state
            self.publishNotch()
            self.core.send(["type": "user.partial", "text": text])
        }

        voice.onFinal = { [weak self] text in
            guard let self, self.started else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.ensureSessionStarted()
            self.reducer.beginTurn()
            self.state = self.reducer.state
            self.publishNotch()
            self.overlay.hideCursor()
            self.core.send(["type": "user.final", "text": trimmed, "source": "voice"])
        }

        voice.onLevel = { [weak self] level in
            guard let self, self.started else { return }
            let previous = self.reducer.state.level
            self.reducer.setLevel(level)
            guard self.reducer.state.level != previous else { return }
            self.state = self.reducer.state
            self.notch.setLevel(self.reducer.state.level)
        }

        voice.onFailure = { [weak self] code in
            guard let self, self.reducer.state.sessionOpen else { return }
            let message = switch code {
            case "on_device_unsupported": "On-device speech recognition is unavailable for this language."
            case "permission_denied": "Allow microphone and Speech Recognition access in Settings."
            default: "Voice input is unavailable. You can still type a request."
            }
            var notice: [String: Any] = ["type": "notice", "code": code, "message": message]
            if code == "permission_denied" {
                notice["open"] = "permissions"
            }
            self.handle(RawMessage(notice))
        }
    }

    // MARK: - Session actions

    /// Starts or stops a listening session.
    public func toggleSession() {
        if reducer.state.sessionOpen {
            endSession()
        } else {
            reducer.markSessionStarted()
            state = reducer.state
            publishNotch()
            core.send(["type": "session.start"])
            voice.start()
        }
    }

    /// Stops the session, ends voice capture and clears transient overlays.
    public func endSession() {
        voice.stop()
        reducer.markSessionStopped()
        state = reducer.state
        publish()
        overlay.clearEphemeral()
        core.send(["type": "session.stop"])
    }

    /// Sends a typed request. Opens a session first if none is active; typed
    /// requests keep working even when voice is unavailable.
    public func sendTyped(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        ensureSessionStarted()
        reducer.beginTurn()
        state = reducer.state
        publishNotch()
        overlay.hideCursor()
        core.send(["type": "user.final", "text": trimmed, "source": "typed"])
    }

    /// Cancels the active turn (Esc, Stop button, or barge-in).
    public func interrupt() {
        reducer.beginInterrupt()
        state = reducer.state
        publishNotch()
        overlay.hideCursor()
        core.send(["type": "user.interrupt"])
    }

    /// Answers a gate confirmation shown in the notch and dismisses it.
    public func confirm(id: String, allow: Bool) {
        reducer.clearConfirmation(id: id)
        state = reducer.state
        publishNotch()
        core.send(["type": "permission.decision", "id": id, "allow": allow])
    }

    private func ensureSessionStarted() {
        guard !reducer.state.sessionOpen else { return }
        reducer.markSessionStarted()
        core.send(["type": "session.start"])
    }

    private func openSettings(open: String?) {
        let target = NoticeOpenTarget(open: open)
        reducer.clearNotice()
        state = reducer.state
        publishNotch()
        NSApp.activate(ignoringOtherApps: true)
        switch target {
        case .brains:
            SettingsWindowController.show(tab: .brains)
        case .permissions:
            SettingsWindowController.show(tab: .permissions)
        case .settings:
            SettingsWindowController.show(tab: .general)
        case nil:
            SettingsWindowController.show()
        }
    }

    // MARK: - Engine events

    private func handle(_ message: RawMessage) {
        guard started else { return }
        let effects = reducer.apply(message)
        state = reducer.state
        publishNotch()
        for effect in effects {
            perform(effect)
        }
    }

    private func perform(_ effect: SessionEffect) {
        switch effect {
        case .streamAnswer(let text):
            overlay.showStreaming(text)
        case .showAnswer(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            overlay.showAnswer(text)
            if SettingsStore.shared.speakAnswers {
                voice.speak(text)
            }
        case .toolCall(let request):
            executeTool(request)
        case .clearEphemeral:
            overlay.clearEphemeral()
        case .turnDone:
            overlay.finishTurn()
        }
    }

    /// Runs one tool call and always answers the engine with a matching
    /// `tool.result`, even if the registry fails or the turn was cancelled.
    private func executeTool(_ request: ToolCallRequest) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.tools.execute(name: request.name, arguments: request.arguments)
            var message = result.dictionary
            message["type"] = "tool.result"
            message["id"] = request.id
            self.core.send(message)
        }
    }

    // MARK: - Notch publishing

    private func publish() {
        publishNotch()
    }

    private func publishNotch() {
        scheduleLineClearIfNeeded()
        if reducer.state.phase == .idle && !reducer.state.sessionOpen {
            notch.hide()
        } else {
            notch.show(state: NotchState(session: reducer.state))
        }
    }

    /// Short "Done" lines in the notch disappear on their own after a beat.
    private func scheduleLineClearIfNeeded() {
        let line = reducer.state.line
        guard let line, !line.isEmpty, reducer.state.phase == .listening else {
            lineTask?.cancel()
            lineTask = nil
            scheduledLine = nil
            return
        }
        if lineTask != nil, scheduledLine == line { return }
        lineTask?.cancel()
        scheduledLine = line
        lineTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(2600))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.lineTask = nil
            self.scheduledLine = nil
            guard self.reducer.state.line == line, self.reducer.state.phase == .listening else { return }
            self.reducer.clearLine()
            self.state = self.reducer.state
            self.publishNotch()
        }
    }
}
