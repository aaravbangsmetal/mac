import AppKit
import Foundation
import Observation

/// Owns the app's long-lived objects and turns engine events into UI state and
/// side effects. All work happens on the main actor; tool execution and the
/// engine bridge suspend or hop threads on their own.
@MainActor
@Observable
public final class AppCoordinator {
    /// One coordinator per app process, shared by the shell and settings UI.
    public static let shared = AppCoordinator()

    /// Observable presentation state for the notch and overlays.
    public private(set) var state = SessionState()
    public private(set) var isRecordingSkill = false
    public private(set) var recordedStepCount = 0
    /// Name of the skill replay currently running, if any.
    public private(set) var activeSkillName: String?
    /// Last structural skill notice from the engine for the Skills pane.
    public private(set) var lastSkillNotice: SkillRunNotice?

    private let core = CoreClient()
    private let perception: PerceptionHub
    private let tools: ToolRegistry
    private let voice = VoiceController()
    private let notch = NotchController()
    private let overlay = OverlayController.shared

    @ObservationIgnored private let recorder = SkillRecorder()
    @ObservationIgnored private let executions = ToolExecutionRegistry()
    @ObservationIgnored private var approvals = ApprovalStore()
    @ObservationIgnored private var recordingState = SkillRecordingState()
    @ObservationIgnored private var pendingConfirmationIDs: Set<String> = []
    @ObservationIgnored private var perceptionRunning = false
    @ObservationIgnored private var reducer = SessionReducer()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var lineTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledLine: String?
    @ObservationIgnored private var notchHiddenByUser = false
    @ObservationIgnored private var turnCompletedOps: [String] = []
    @ObservationIgnored private var turnFailedOp: String?

    public init() {
        let hub = PerceptionHub()
        self.perception = hub
        self.tools = ToolRegistry(hub: hub)
    }

    public var isSessionOpen: Bool { reducer.state.sessionOpen }
    public var isSkillRunning: Bool { activeSkillName != nil }

    // MARK: - Lifecycle

    public func start() {
        guard !started else { return }
        started = true

        notch.onAllow = { [weak self] id in self?.confirm(id: id, allow: true) }
        notch.onDeny = { [weak self] id in self?.confirm(id: id, allow: false) }
        notch.onOpenSettings = { [weak self] open in self?.openSettings(open: open) }
        notch.onStop = { [weak self] in self?.interrupt() }

        wireVoice()

        perception.onObservationChanged = { [weak self] state, change in
            self?.tools.observationDidChange(state, change: change)
        }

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
        cancelActiveWork(.shutdown)
        lineTask?.cancel()
        lineTask = nil
        scheduledLine = nil
        SettingsStore.shared.onChange = nil
        perception.onObservationChanged = nil
        stopPerceptionIfNeeded()
        voice.stop()
        core.stop()
    }

    // MARK: - Skill recording

    /// Starts a new recording draft. Starting again discards the previous one.
    public func beginSkillRecording() {
        let session = recorder.beginRecording()
        recordingState.begin(session: session)
        syncSkillRecordingState()
    }

    /// Discards the draft and leaves recording mode.
    public func cancelSkillRecording() {
        recorder.cancelRecording()
        recordingState.cancel()
        syncSkillRecordingState()
    }

    /// Saves the recorded draft under `name`. Recording ends whether validation
    /// and saving succeed or fail.
    @discardableResult
    public func finishSkillRecording(named name: String, summary: String = "") throws -> Skill {
        let session = recordingState.end()
        syncSkillRecordingState()
        guard let session else {
            throw SkillError.emptySteps
        }
        let steps = recorder.finishRecording(session: session) ?? []
        let draft = try SkillRecordingState.makeSkill(name: name, summary: summary, steps: steps)
        return try SkillStore.shared.save(draft)
    }

    private func syncSkillRecordingState() {
        let recording = recordingState.isRecording
        let count = recordingState.recordedSteps
        if isRecordingSkill != recording {
            isRecordingSkill = recording
        }
        if recordedStepCount != count {
            recordedStepCount = count
        }
    }

    private func recordCompletedTool(
        request: ToolCallRequest,
        result: ToolResult,
        classification: SkillRecorder.Classification,
        session: UUID?
    ) {
        guard let session else { return }
        let appended = recorder.recordCompletedTool(
            request,
            result: result,
            classification: classification,
            session: session
        )
        guard appended else { return }
        recordingState.noteStep(recorded: true)
        syncSkillRecordingState()
    }

    private func sendConfigure() {
        guard started else { return }
        var message = SettingsStore.shared.configureMessage()
        message["type"] = "configure"
        message["speak"] = SettingsStore.shared.speakAnswers
        core.send(message)
    }

    // MARK: - Skill replay

    /// Asks the engine to replay a saved skill through the normal safety
    /// gate. Validation happens here first: an unknown skill or a missing
    /// parameter sends nothing, so zero actions run. Returns whether the
    /// request was sent.
    @discardableResult
    public func invokeSkill(name: String, parameters: [String: String]) -> Bool {
        guard started else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let skill = SkillStore.shared.find(named: trimmed) else { return false }
        guard SkillParameters.isComplete(skill: skill, values: parameters) else { return false }
        ensureSessionStarted()
        reducer.beginTurn()
        state = reducer.state
        publishNotch()
        overlay.hideCursor()
        activeSkillName = skill.name
        lastSkillNotice = nil
        resetTurnProgress()
        core.send(SkillRunState.invocationMessage(name: skill.name, parameters: parameters))
        try? SkillStore.shared.recordUse(id: skill.id)
        return true
    }

    private func handleSkillNotice(_ fields: [String: Any]) {
        guard let code = fields["code"] as? String, SkillRunState.isSkillNotice(code: code) else { return }
        let message = fields["message"] as? String ?? ""
        lastSkillNotice = SkillRunNotice(code: code, message: String(message.prefix(400)))
    }

    private func finishSkillTurn(status: String) {
        guard activeSkillName != nil else { return }
        activeSkillName = nil
        if lastSkillNotice == nil {
            lastSkillNotice = SkillRunNotice(
                code: SkillRunState.fallbackNoticeCode(forTurnStatus: status),
                message: ""
            )
        }
    }

    // MARK: - Task checkpoints

    /// Prompts the model to read the current screen and continue from a saved
    /// checkpoint without repeating completed steps. Only runs when the user
    /// enabled checkpoints and explicitly asks to resume.
    @discardableResult
    public func resumeCheckpoint(id: UUID) -> Bool {
        let store = TaskCheckpointStore.shared
        guard store.isEnabled, let checkpoint = store.find(id: id) else { return false }
        ensureSessionStarted()
        sendTyped(Self.resumePrompt(checkpoint))
        return true
    }

    /// Recent checkpoint for the current app when checkpoints are opted in.
    public func recentCheckpoint(forApp app: String) -> TaskCheckpoint? {
        guard TaskCheckpointStore.shared.isEnabled else { return nil }
        return TaskCheckpointStore.shared.recent(forApp: app, limit: 1).first
    }

    @discardableResult
    public func saveCheckpoint(
        goal: String,
        completedSteps: [String] = [],
        remainingSteps: [String] = [],
        targetApp: String = "",
        targetTitle: String = "",
        consent: Bool = true
    ) -> TaskCheckpoint? {
        try? TaskCheckpointStore.shared.save(
            goal: goal,
            completedSteps: completedSteps,
            remainingSteps: remainingSteps,
            targetApp: targetApp,
            targetTitle: targetTitle,
            consent: consent
        )
    }

    public static func resumePrompt(_ checkpoint: TaskCheckpoint) -> String {
        var parts = ["Continue the saved task: \(checkpoint.goal)."]
        if !checkpoint.targetApp.isEmpty {
            parts.append("Target app: \(checkpoint.targetApp).")
        }
        if !checkpoint.completedSteps.isEmpty {
            parts.append("Already completed: \(checkpoint.completedSteps.joined(separator: "; ")).")
        }
        if !checkpoint.remainingSteps.isEmpty {
            parts.append("Remaining: \(checkpoint.remainingSteps.joined(separator: "; ")).")
        }
        parts.append("Read the current screen first, confirm the state, and do not repeat completed steps.")
        return parts.joined(separator: " ")
    }

    private func resetTurnProgress() {
        turnCompletedOps = []
        turnFailedOp = nil
    }

    /// Saves a structural checkpoint after a successful multi-step turn when
    /// the user opted in. Only tool names and counts are stored — no speech,
    /// typed text, replies or screen content.
    private func finishTurnProgress(status: String) {
        let ops = turnCompletedOps
        let failed = turnFailedOp
        resetTurnProgress()
        guard status == "ok", ops.count >= 2 else { return }
        let store = TaskCheckpointStore.shared
        guard store.isEnabled else { return }
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        var counts: [(name: String, count: Int)] = []
        for op in ops {
            if let index = counts.firstIndex(where: { $0.name == op }) {
                counts[index].count += 1
            } else {
                counts.append((op, 1))
            }
        }
        let completed = counts.map { $0.count == 1 ? $0.name : "\($0.name) x\($0.count)" }
        let remaining = failed.map { ["Retry \($0)"] } ?? []
        let goal = app.isEmpty ? "Completed a multi-step task" : "Task in \(app)"
        _ = try? store.save(
            goal: goal,
            completedSteps: completed,
            remainingSteps: remaining,
            targetApp: app,
            targetTitle: "",
            consent: true
        )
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

        voice.onSteer = { [weak self] text in
            guard let self, self.started else { return }
            let state = self.reducer.state
            guard VoiceRouting.shouldSteer(phase: state.phase, sessionOpen: state.sessionOpen) else { return }
            self.core.send(["type": "user.partial", "text": text])
        }

        voice.onFinal = { [weak self] text in
            guard let self, self.started, self.reducer.state.sessionOpen else { return }
            // A new request replaces any running turn and its tool work.
            self.cancelActiveWork(.newRequest)
            self.reducer.beginTurn()
            self.state = self.reducer.state
            self.publishNotch()
            self.overlay.hideCursor()
            self.resetTurnProgress()
            self.core.send(["type": "user.final", "text": text, "source": "voice"])
        }

        voice.onBargeIn = { [weak self] in
            guard let self, self.started else { return }
            let state = self.reducer.state
            guard VoiceRouting.shouldInterrupt(phase: state.phase, sessionOpen: state.sessionOpen) else { return }
            self.interrupt()
        }

        voice.onCommand = { [weak self] command in
            guard let self, self.started else { return }
            self.handleVoiceCommand(command)
        }

        voice.onWake = { [weak self] in
            guard let self, self.started, self.reducer.state.sessionOpen else { return }
            self.publishNotch()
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

    /// Runs a local instant command without a model round trip. Errors are
    /// ignored and nothing about the command is logged.
    private func handleVoiceCommand(_ command: InstantCommand) {
        switch VoiceRouting.action(for: command) {
        case .openApp(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            runLocalTool(name: "app_open", arguments: ["name": trimmed])
        case .endSession:
            endSession()
        case .interrupt:
            let state = reducer.state
            guard VoiceRouting.shouldInterrupt(phase: state.phase, sessionOpen: state.sessionOpen) else { return }
            interrupt()
        case .hideNotch:
            notchHiddenByUser = true
            publishNotch()
        case .showNotch:
            notchHiddenByUser = false
            publishNotch()
        case .scroll(let direction):
            runLocalTool(name: "ui_scroll", arguments: ["direction": direction.rawValue])
        case .ignore:
            break
        }
    }

    /// Runs an instant local command under the same cancellable execution
    /// owner as engine tool calls, without sending a tool.result anywhere.
    private func runLocalTool(name: String, arguments: [String: Any]) {
        let id = "local_\(UUID().uuidString)"
        let token = executions.register(id: id, name: name)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.executions.markRunning(id: id, token: token) else {
                _ = self.executions.finish(id: id, token: token)
                return
            }
            _ = await self.tools.execute(name: name, arguments: arguments)
            _ = self.executions.finish(id: id, token: token)
        }
        executions.attachTask(id: id, token: token, task: task)
    }

    // MARK: - Session actions

    /// Starts or stops a listening session.
    public func toggleSession() {
        guard started else { return }
        if reducer.state.sessionOpen {
            endSession()
        } else {
            notchHiddenByUser = false
            reducer.markSessionStarted()
            state = reducer.state
            publishNotch()
            startPerceptionIfNeeded()
            core.send(["type": "session.start"])
            voice.start()
        }
    }

    /// Stops the session, ends voice capture and clears transient overlays.
    /// Screen memory is left as it is; it expires on its own settings.
    public func endSession() {
        cancelActiveWork(.sessionStop)
        voice.stop()
        notchHiddenByUser = false
        reducer.markSessionStopped()
        state = reducer.state
<<<<<<< HEAD
        finishSkillTurn(status: "cancelled")
        resetTurnProgress()
        pendingConfirmationIDs.removeAll()
=======
>>>>>>> 36668d5d9a0cb01d4b48c52228d7a2421de0dcb4
        stopPerceptionIfNeeded()
        publish()
        overlay.clearEphemeral()
        core.send(["type": "session.stop"])
    }

    /// Sends a typed request. Opens a session first if none is active; typed
    /// requests keep working even when voice is unavailable.
    public func sendTyped(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cancelActiveWork(.newRequest)
        ensureSessionStarted()
        reducer.beginTurn()
        state = reducer.state
        publishNotch()
        overlay.hideCursor()
        resetTurnProgress()
        core.send(["type": "user.final", "text": trimmed, "source": "typed"])
    }

    /// Cancels the active turn (Esc, Stop button, or barge-in). Running tool
    /// tasks are cancelled, held input released and approvals invalidated.
    public func interrupt() {
        cancelActiveWork(.interrupt)
        voice.stopSpeaking()
        reducer.beginInterrupt()
        state = reducer.state
        publishNotch()
        overlay.hideCursor()
        core.send(["type": "user.interrupt"])
    }

    /// Answers a gate confirmation shown in the notch and dismisses it. Late
    /// decisions after an interrupt are ignored so an obsolete approval cannot
    /// reach the engine.
    public func confirm(id: String, allow: Bool) {
        reducer.clearConfirmation(id: id)
        state = reducer.state
        publishNotch()
        guard pendingConfirmationIDs.contains(id) else { return }
        if !allow {
            approvals.remove(id: id)
        }
        core.send(["type": "permission.decision", "id": id, "allow": allow])
    }

    /// One owner for cancellation: cancels executing tool tasks, releases any
    /// held keys or mouse buttons, invalidates pending approvals and cancels
    /// transient overlay interactions.
    private func cancelActiveWork(_ trigger: CancellationTrigger) {
        _ = executions.cancelAll(trigger: trigger)
        approvals.invalidateAll()
        pendingConfirmationIDs.removeAll()
        InputDriver.releaseAllHeldInputs()
        overlay.cancelTransientInteractions()
    }

    private func ensureSessionStarted() {
        guard !reducer.state.sessionOpen else { return }
        notchHiddenByUser = false
        reducer.markSessionStarted()
        startPerceptionIfNeeded()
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
        if message.type == "confirm", let id = message.dictionary["id"] as? String {
            pendingConfirmationIDs.insert(id)
            // Bind the approval to the exact call and the target revision the
            // user saw when the prompt appeared.
            let name = message.dictionary["name"] as? String ?? ""
            let arguments = message.dictionary["arguments"] as? [String: Any] ?? [:]
            let revision = tools.currentRevision()
            approvals.store(ActionPolicy.makeApproval(
                id: id,
                name: name,
                arguments: arguments,
                revision: revision
            ))
        }
        if message.type == "turn.done" {
            pendingConfirmationIDs.removeAll()
            approvals.invalidateAll()
            if (message.dictionary["status"] as? String) == "cancelled" {
                cancelActiveWork(.turnDone)
            }
            executions.clearFinished()
        }
        let effects = reducer.apply(message)
        if message.type == "notice" {
            handleSkillNotice(message.dictionary)
        }
        if message.type == "turn.done" {
            let status = message.dictionary["status"] as? String ?? "ok"
            finishSkillTurn(status: status)
            finishTurnProgress(status: status)
        }
        state = reducer.state
        syncPerception()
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

    /// Runs one tool call under the execution registry and answers the engine
    /// with a matching `tool.result` only while that execution is still
    /// current. Cancelled or replaced calls are dropped and their state is
    /// kept as uncertain when they had already started.
    private func executeTool(_ request: ToolCallRequest) {
        let recordingSession = recordingState.session
        let classification: SkillRecorder.Classification =
            pendingConfirmationIDs.remove(request.id) != nil ? .providerConfirmed : .providerAllowed
        let approval = approvals.consume(id: request.id)
        let context = ToolExecutionContext(actionID: request.id, approval: approval)
        let token = executions.register(id: request.id, name: request.name)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.executions.markRunning(id: request.id, token: token) else {
                _ = self.executions.finish(id: request.id, token: token)
                return
            }
<<<<<<< HEAD
            self.recordCompletedTool(
                request: request,
                result: result,
                classification: classification,
                session: recordingSession
            )
            if result.ok {
                self.turnCompletedOps.append(request.name)
            } else if result.error != "declined_by_user" {
                self.turnFailedOp = request.name
            }
            var message = result.dictionary
            message["type"] = "tool.result"
            message["id"] = request.id
            self.core.send(message)
            if request.name == "screen_read", result.ok, result.error == nil {
                self.captureScreenMemory(from: result.output)
=======
            let result = await ToolTraceRecorder.shared.record {
                await self.tools.execute(
                    name: request.name,
                    arguments: request.arguments,
                    context: context
                )
            }
            switch self.executions.finish(id: request.id, token: token) {
            case .deliver:
                self.recordCompletedTool(
                    request: request,
                    result: result,
                    classification: classification,
                    session: recordingSession
                )
                var message = result.dictionary
                message["type"] = "tool.result"
                message["id"] = request.id
                self.core.send(message)
                if request.name == "screen_read", result.ok, result.error == nil {
                    self.captureScreenMemory(from: result.output)
                }
            case .cancelled, .uncertain, .stale:
                // Late result for a cancelled or replaced execution: drop it.
                return
>>>>>>> 36668d5d9a0cb01d4b48c52228d7a2421de0dcb4
            }
        }
        executions.attachTask(id: request.id, token: token, task: task)
    }

    /// Screen memory is opt-in inside the manager, which rejects disabled
    /// stores, sensitive snapshots and blank text itself. Failures are ignored
    /// so capture never changes the tool result sent to the engine.
    private func captureScreenMemory(from output: [String: Any]) {
        let app = output["app"] as? String ?? ""
        let title = output["title"] as? String ?? ""
        let text = output["text"] as? String ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task {
            _ = try? await ScreenMemoryManager.shared.capture {
                ScreenMemorySnapshot(app: app, title: title, text: text, isSensitive: false)
            }
        }
    }

    // MARK: - Perception

    private func startPerceptionIfNeeded() {
        guard !perceptionRunning else { return }
        perceptionRunning = true
        BrowserTabs.wakeChromiumAccessibility()
        perception.start()
    }

    private func stopPerceptionIfNeeded() {
        guard perceptionRunning else { return }
        perceptionRunning = false
        perception.stop()
    }

    private func syncPerception() {
        if reducer.state.sessionOpen {
            startPerceptionIfNeeded()
        } else {
            stopPerceptionIfNeeded()
        }
    }

    // MARK: - Notch publishing

    private func publish() {
        publishNotch()
    }

    private func publishNotch() {
        scheduleLineClearIfNeeded()
        if notchHiddenByUser {
            notch.hide()
            return
        }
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
