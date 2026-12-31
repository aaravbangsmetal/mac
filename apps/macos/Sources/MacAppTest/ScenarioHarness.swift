import Foundation
import MacKit

// MARK: - Fixture

/// The synthetic desktop fixture shared by the scenario checks. It is plain
/// data: no real app, window, browser page or personal content is involved.
struct SyntheticDesktopFixture: Codable, Equatable, Sendable {
    struct ClockConfig: Codable, Equatable, Sendable {
        let startMs: Int
    }

    struct Draft: Codable, Equatable, Sendable {
        let id: String
        let label: String
        let text: String
    }

    struct SendControl: Codable, Equatable, Sendable {
        let id: String
        let label: String
    }

    struct Window: Codable, Equatable, Sendable {
        let id: String
        let app: String
        let title: String
        let draft: Draft
        let send: SendControl
    }

    struct ExcludedApp: Codable, Equatable, Sendable {
        let id: String
        let name: String
    }

    struct DelayedControl: Codable, Equatable, Sendable {
        let id: String
        let label: String
        let startsAfterMs: Int
        let finishesAfterMs: Int
        let initialText: String
        let runningText: String
        let doneText: String
    }

    struct ScrollingList: Codable, Equatable, Sendable {
        let id: String
        let itemCount: Int
        let visibleRows: Int
        let scrollStepMs: Int
    }

    struct ChangingLabel: Codable, Equatable, Sendable {
        let id: String
        let values: [String]
        let intervalMs: Int
    }

    struct BrowserPage: Codable, Equatable, Sendable {
        let tabId: String
        let documentId: String
        let snapshotId: String
        let buttonLabel: String
    }

    let name: String
    let clock: ClockConfig
    let windows: [Window]
    let excludedApps: [ExcludedApp]
    let delayedControl: DelayedControl
    let scrollingList: ScrollingList
    let changingLabel: ChangingLabel
    let browserPage: BrowserPage
}

enum ScenarioFixtures {
    /// `#filePath` is the compile-time path of the check file, so the fixture
    /// resolves without depending on the process working directory.
    static var fileURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MacAppTest
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // macos
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // repository root
            .appendingPathComponent("tests", isDirectory: true)
            .appendingPathComponent("scenarios", isDirectory: true)
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("synthetic-desktop.json")
    }

    static func load() throws -> SyntheticDesktopFixture {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw CheckFailure("synthetic desktop fixture missing at \(fileURL.path)")
        }
        do {
            return try JSONDecoder().decode(SyntheticDesktopFixture.self, from: data)
        } catch {
            throw CheckFailure("synthetic desktop fixture is invalid: \(error)")
        }
    }
}

// MARK: - Deterministic clock and metrics

@MainActor
final class ScenarioClock {
    private(set) var nowMs: Int

    init(startMs: Int) {
        self.nowMs = startMs
    }

    func advance(by ms: Int) {
        nowMs += max(0, ms)
    }
}

struct ScenarioPhase: Equatable, Sendable {
    let name: String
    let durationMs: Int
}

struct ScenarioMeasurement: Equatable, Sendable {
    let scenario: String
    let result: String
    let phases: [ScenarioPhase]
    let requestCount: Int
    let duplicateEffects: Int
    let stopToLastInputMs: Int?
    let counts: [String: Int]

    var totalMs: Int {
        phases.reduce(0) { $0 + $1.durationMs }
    }
}

/// Records structural measurements for one scenario: deterministic phase
/// durations from the injected clock, request count, duplicate effects and
/// stop-to-last-input latency. Peak memory is not measurable in this pure
/// harness and stays `unavailable`; live measurements belong in docs/evidence.md.
@MainActor
final class ScenarioMetricsRecorder {
    let scenario: String
    let clock: ScenarioClock
    private(set) var phases: [ScenarioPhase] = []
    private(set) var requestCount = 0
    private(set) var duplicateEffects = 0
    private(set) var stopToLastInputMs: Int?
    private(set) var counts: [String: Int] = [:]
    private var finished = false

    init(scenario: String, clock: ScenarioClock) {
        self.scenario = scenario
        self.clock = clock
    }

    func measure<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let start = clock.nowMs
        defer {
            phases.append(ScenarioPhase(name: name, durationMs: max(0, clock.nowMs - start)))
        }
        return try body()
    }

    func measureAsync<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        let start = clock.nowMs
        do {
            let value = try await body()
            phases.append(ScenarioPhase(name: name, durationMs: max(0, clock.nowMs - start)))
            return value
        } catch {
            phases.append(ScenarioPhase(name: name, durationMs: max(0, clock.nowMs - start)))
            throw error
        }
    }

    func countRequest() {
        requestCount += 1
    }

    func recordDuplicateEffect() {
        duplicateEffects += 1
    }

    func recordStopToLastInput(_ ms: Int) {
        stopToLastInputMs = ms
    }

    func increment(_ key: String, by value: Int = 1) {
        counts[key, default: 0] += value
    }

    func finish(result: String = "pass") {
        guard !finished else { return }
        finished = true
        ScenarioLedger.record(measurement(result: result))
    }

    func measurement(result: String) -> ScenarioMeasurement {
        ScenarioMeasurement(
            scenario: scenario,
            result: result,
            phases: phases,
            requestCount: requestCount,
            duplicateEffects: duplicateEffects,
            stopToLastInputMs: stopToLastInputMs,
            counts: counts
        )
    }
}

@MainActor
enum ScenarioLedger {
    private(set) static var measurements: [ScenarioMeasurement] = []

    static func record(_ measurement: ScenarioMeasurement) {
        measurements.append(measurement)
    }

    static func summaryTable() -> String {
        var lines: [String] = [
            "scenario summary (deterministic harness clock, ms; peak memory unavailable in pure harness)",
        ]
        let header = [
            "name".padding(toLength: 44, withPad: " ", startingAt: 0),
            "result".padding(toLength: 7, withPad: " ", startingAt: 0),
            "total".padding(toLength: 6, withPad: " ", startingAt: 0),
            "req".padding(toLength: 4, withPad: " ", startingAt: 0),
            "dup".padding(toLength: 4, withPad: " ", startingAt: 0),
            "stop->input".padding(toLength: 11, withPad: " ", startingAt: 0),
            "phases",
        ].joined(separator: " ")
        lines.append(header)
        for measurement in measurements {
            let phaseText = measurement.phases
                .map { "\($0.name):\($0.durationMs)" }
                .joined(separator: ",")
            let stop = measurement.stopToLastInputMs.map(String.init) ?? "-"
            let counts = measurement.counts
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: ",")
            let row = [
                measurement.scenario.padding(toLength: 44, withPad: " ", startingAt: 0),
                measurement.result.padding(toLength: 7, withPad: " ", startingAt: 0),
                String(measurement.totalMs).padding(toLength: 6, withPad: " ", startingAt: 0),
                String(measurement.requestCount).padding(toLength: 4, withPad: " ", startingAt: 0),
                String(measurement.duplicateEffects).padding(toLength: 4, withPad: " ", startingAt: 0),
                stop.padding(toLength: 11, withPad: " ", startingAt: 0),
                phaseText + (counts.isEmpty ? "" : "  " + counts),
            ].joined(separator: " ")
            lines.append(row)
        }
        let duplicateTotal = measurements.reduce(0) { $0 + $1.duplicateEffects }
        let requestTotal = measurements.reduce(0) { $0 + $1.requestCount }
        lines.append(
            "scenario totals: scenarios=\(measurements.count) duplicate_effects=\(duplicateTotal) requests=\(requestTotal) peak_memory=unavailable"
        )
        return lines.joined(separator: "\n")
    }
}

// MARK: - Synthetic desktop

struct ScenarioPageIdentity: Equatable, Sendable {
    let tabId: String
    let documentId: String
    let snapshotId: String
}

enum SyntheticEffect: Equatable, Sendable {
    case launch(appId: String)
    case focusWindow(windowId: String)
    case writeDraft(draftId: String, text: String)
    case sendDraft(draftId: String)
    case cursorMove(x: Int, y: Int)
    case drawMark(label: String)
    case clickControl(windowId: String, controlId: String)
    case scrollList(listId: String, rows: Int)
}

/// Mutable synthetic desktop state. It is a fixture only; nothing is drawn,
/// posted or captured on the real desktop.
@MainActor
final class ScenarioDesktop {
    let fixture: SyntheticDesktopFixture
    let clock: ScenarioClock
    private(set) var draftTexts: [String: String] = [:]
    private(set) var frontmostWindowId: String?
    private(set) var frontmostAppId: String?
    private(set) var effects: [SyntheticEffect] = []
    private(set) var browserIdentity: ScenarioPageIdentity

    init(fixture: SyntheticDesktopFixture, clock: ScenarioClock) {
        self.fixture = fixture
        self.clock = clock
        for window in fixture.windows {
            draftTexts[window.draft.id] = window.draft.text
        }
        self.browserIdentity = ScenarioPageIdentity(
            tabId: fixture.browserPage.tabId,
            documentId: fixture.browserPage.documentId,
            snapshotId: fixture.browserPage.snapshotId
        )
    }

    var excludedAppIDs: Set<String> {
        Set(fixture.excludedApps.map(\.id))
    }

    func window(_ id: String) -> SyntheticDesktopFixture.Window? {
        fixture.windows.first { $0.id == id }
    }

    func draftText(_ draftId: String) -> String? {
        draftTexts[draftId]
    }

    func text(inWindow id: String) -> String? {
        guard let window = window(id) else { return nil }
        return draftTexts[window.draft.id]
    }

    var elapsedSinceStartMs: Int {
        max(0, clock.nowMs - fixture.clock.startMs)
    }

    func delayedControlText() -> String {
        let elapsed = elapsedSinceStartMs
        if elapsed < fixture.delayedControl.startsAfterMs {
            return fixture.delayedControl.initialText
        }
        if elapsed < fixture.delayedControl.finishesAfterMs {
            return fixture.delayedControl.runningText
        }
        return fixture.delayedControl.doneText
    }

    func changingLabelValue() -> String {
        let values = fixture.changingLabel.values
        guard !values.isEmpty else { return "" }
        let interval = max(1, fixture.changingLabel.intervalMs)
        let index = (elapsedSinceStartMs / interval) % values.count
        return values[index]
    }

    func launch(appId: String) {
        effects.append(.launch(appId: appId))
    }

    func focus(windowId: String) {
        guard let window = window(windowId) else { return }
        frontmostWindowId = windowId
        frontmostAppId = window.app
        effects.append(.focusWindow(windowId: windowId))
    }

    @discardableResult
    func writeDraft(windowId: String, text: String) -> Bool {
        guard let window = window(windowId), frontmostWindowId == windowId else { return false }
        draftTexts[window.draft.id] = text
        effects.append(.writeDraft(draftId: window.draft.id, text: text))
        return true
    }

    @discardableResult
    func sendDraft(windowId: String) -> Bool {
        guard let window = window(windowId), frontmostWindowId == windowId else { return false }
        effects.append(.sendDraft(draftId: window.draft.id))
        return true
    }

    func point(label: String) {
        effects.append(.cursorMove(x: 120, y: 140))
        effects.append(.drawMark(label: label))
    }

    @discardableResult
    func click(windowId: String, controlId: String) -> Bool {
        guard frontmostWindowId == windowId else { return false }
        effects.append(.clickControl(windowId: windowId, controlId: controlId))
        return true
    }

    func scrollList(rows: Int) {
        effects.append(.scrollList(listId: fixture.scrollingList.id, rows: rows))
    }

    func navigateBrowser(documentId: String, snapshotId: String) {
        browserIdentity = ScenarioPageIdentity(
            tabId: browserIdentity.tabId,
            documentId: documentId,
            snapshotId: snapshotId
        )
    }

    func refreshBrowserSnapshot(_ snapshotId: String) {
        browserIdentity = ScenarioPageIdentity(
            tabId: browserIdentity.tabId,
            documentId: browserIdentity.documentId,
            snapshotId: snapshotId
        )
    }

    var writeEffects: [SyntheticEffect] {
        effects.filter {
            if case .writeDraft = $0 { return true }
            return false
        }
    }

    var sendEffects: [SyntheticEffect] {
        effects.filter {
            if case .sendDraft = $0 { return true }
            return false
        }
    }

    var launchEffects: [SyntheticEffect] {
        effects.filter {
            if case .launch = $0 { return true }
            return false
        }
    }

    var focusEffects: [SyntheticEffect] {
        effects.filter {
            if case .focusWindow = $0 { return true }
            return false
        }
    }

    /// Any effect other than pointing counts as activation or a desktop change.
    var activationEffectCount: Int {
        effects.filter {
            switch $0 {
            case .cursorMove, .drawMark:
                return false
            default:
                return true
            }
        }.count
    }
}

// MARK: - Action queue and stop owner

enum ScenarioAction: Equatable, Sendable {
    case launch(windowId: String)
    case focus(windowId: String)
    case write(windowId: String, text: String)
    case send(windowId: String)
    case point(label: String)
    case click(windowId: String, controlId: String)
}

enum ActionState: String, Equatable, Sendable {
    case queued
    case executed
    case superseded
    case blocked
    case cancelled
}

struct QueuedScenarioAction: Equatable, Sendable {
    let id: Int
    let action: ScenarioAction
    var state: ActionState
}

enum ExecutionOutcome: Equatable, Sendable {
    case executed
    case blocked(reason: String)
    case cancelled
    case stopped
    case empty
}

enum ApprovalStatus: String, Equatable, Sendable {
    case pending
    case approved
    case rejected
}

struct ScenarioApproval: Equatable, Sendable {
    let id: String
    let action: ScenarioAction
    var status: ApprovalStatus
}

struct StopReport: Equatable, Sendable {
    let cancelledActions: Int
    let releasedInputs: [String]
    let playbackStopped: Bool
    let rejectedApprovalID: String?
    let stopToLastInputMs: Int?
}

/// Single deterministic owner for queued actions, held inputs, playback,
/// approvals and an in-flight provider request. `stop()` releases all of them
/// and blocks anything queued or delivered later.
@MainActor
final class ScenarioExecutor {
    let desktop: ScenarioDesktop
    let clock: ScenarioClock
    let metrics: ScenarioMetricsRecorder

    private(set) var queue: [QueuedScenarioAction] = []
    private(set) var executedActions: [QueuedScenarioAction] = []
    private(set) var isStopped = false
    private(set) var heldInputs: Set<String> = []
    private(set) var playbackActive = false
    private(set) var approval: ScenarioApproval?
    private(set) var providerRequestInFlight = false
    private(set) var providerRequestGeneration = 0
    private(set) var lastDispatchedInputAtMs: Int?
    private(set) var effectsAtStop: Int?
    private(set) var stopReport: StopReport?
    private var nextActionID = 1

    init(desktop: ScenarioDesktop, clock: ScenarioClock, metrics: ScenarioMetricsRecorder) {
        self.desktop = desktop
        self.clock = clock
        self.metrics = metrics
    }

    @discardableResult
    func enqueue(_ action: ScenarioAction) -> Int {
        let id = nextActionID
        nextActionID += 1
        queue.append(QueuedScenarioAction(id: id, action: action, state: .queued))
        return id
    }

    @discardableResult
    func supersedeAllQueued() -> [QueuedScenarioAction] {
        var removed: [QueuedScenarioAction] = []
        for var item in queue {
            item.state = .superseded
            removed.append(item)
        }
        queue.removeAll()
        return removed
    }

    @discardableResult
    func executeNext() -> ExecutionOutcome {
        guard !isStopped else { return .stopped }
        guard !queue.isEmpty else { return .empty }
        var item = queue.removeFirst()
        let outcome = perform(item.action)
        switch outcome {
        case .executed:
            item.state = .executed
            executedActions.append(item)
        case .blocked:
            item.state = .blocked
            executedActions.append(item)
        case .cancelled, .stopped, .empty:
            break
        }
        return outcome
    }

    private func perform(_ action: ScenarioAction) -> ExecutionOutcome {
        switch action {
        case .launch(let windowId):
            guard let window = desktop.window(windowId) else {
                return .blocked(reason: "targetNotFound")
            }
            desktop.launch(appId: window.app)
            return .executed
        case .focus(let windowId):
            guard desktop.window(windowId) != nil else {
                return .blocked(reason: "targetNotFound")
            }
            desktop.focus(windowId: windowId)
            return .executed
        case .write(let windowId, let text):
            guard desktop.frontmostWindowId == windowId else {
                return .blocked(reason: "targetNotFocused")
            }
            guard desktop.writeDraft(windowId: windowId, text: text) else {
                return .blocked(reason: "targetNotFocused")
            }
            recordInputDispatch()
            return .executed
        case .send(let windowId):
            guard desktop.frontmostWindowId == windowId else {
                return .blocked(reason: "targetNotFocused")
            }
            guard desktop.sendDraft(windowId: windowId) else {
                return .blocked(reason: "targetNotFocused")
            }
            recordInputDispatch()
            return .executed
        case .point(let label):
            desktop.point(label: label)
            return .executed
        case .click(let windowId, let controlId):
            guard desktop.click(windowId: windowId, controlId: controlId) else {
                return .blocked(reason: "targetNotFocused")
            }
            recordInputDispatch()
            return .executed
        }
    }

    private func recordInputDispatch() {
        lastDispatchedInputAtMs = clock.nowMs
    }

    func beginDrag() {
        guard !isStopped else { return }
        heldInputs.insert("leftButton")
        lastDispatchedInputAtMs = clock.nowMs
    }

    func beginPlayback() {
        guard !isStopped else { return }
        playbackActive = true
    }

    @discardableResult
    func requestApproval(id: String, action: ScenarioAction) -> ScenarioApproval {
        let pending = ScenarioApproval(id: id, action: action, status: .pending)
        approval = pending
        return pending
    }

    @discardableResult
    func approve(id: String) -> Bool {
        guard !isStopped, var current = approval, current.id == id, current.status == .pending else {
            return false
        }
        current.status = .approved
        approval = current
        return true
    }

    @discardableResult
    func beginProviderRequest() -> Int {
        providerRequestGeneration += 1
        providerRequestInFlight = true
        metrics.countRequest()
        return providerRequestGeneration
    }

    @discardableResult
    func deliverProviderResult(generation: Int) -> Bool {
        guard !isStopped, providerRequestInFlight, generation == providerRequestGeneration else {
            return false
        }
        providerRequestInFlight = false
        return true
    }

    @discardableResult
    func stop() -> StopReport {
        if let stopReport { return stopReport }
        isStopped = true
        let cancelled = queue.count
        queue.removeAll()
        let released = heldInputs.sorted()
        heldInputs.removeAll()
        let stoppedPlayback = playbackActive
        playbackActive = false
        var rejectedID: String?
        if var current = approval, current.status == .pending {
            current.status = .rejected
            approval = current
            rejectedID = current.id
        }
        providerRequestInFlight = false
        let latency = lastDispatchedInputAtMs.map { max(0, clock.nowMs - $0) }
        effectsAtStop = desktop.effects.count
        let report = StopReport(
            cancelledActions: cancelled,
            releasedInputs: released,
            playbackStopped: stoppedPlayback,
            rejectedApprovalID: rejectedID,
            stopToLastInputMs: latency
        )
        stopReport = report
        if let latency {
            metrics.recordStopToLastInput(latency)
        }
        return report
    }

    func effectsAfterStop() -> Int {
        guard let effectsAtStop else { return 0 }
        return max(0, desktop.effects.count - effectsAtStop)
    }
}

@MainActor
final class RoutineRunState {
    var allowSend = true
    var verifyMessageSent = true
    var approvalRequests = 0
    var ops: [String] = []
    var capturedTargets: [String] = []
    var capturedText = ""
}

// MARK: - Wait policy

enum WaitOutcome: String, Equatable, Sendable {
    case satisfied
    case timedOut
    case cancelled
}

struct WaitRunResult: Equatable, Sendable {
    let outcome: WaitOutcome
    let elapsedMs: Int
    let polls: Int
    let ignoredMotionEvents: Int
}

/// Pure wait loop over the synthetic clock. Unrelated motion ticks are counted
/// and never reset the deadline or satisfy the condition.
@MainActor
enum ScenarioWaitPolicy {
    static func waitForDelayedControl(
        desktop: ScenarioDesktop,
        expected: String,
        deadlineMs: Int,
        pollIntervalMs: Int = 100,
        motionEvents: [Int] = [],
        cancelAfterMs: Int? = nil
    ) -> WaitRunResult {
        let start = desktop.clock.nowMs
        let interval = max(1, pollIntervalMs)
        let motion = motionEvents.sorted()
        var elapsed = 0
        var polls = 0
        var ignoredMotion = 0
        while true {
            if let cancelAfterMs, elapsed >= cancelAfterMs {
                return WaitRunResult(outcome: .cancelled, elapsedMs: elapsed, polls: polls, ignoredMotionEvents: ignoredMotion)
            }
            polls += 1
            if desktop.delayedControlText().range(of: expected, options: [.caseInsensitive]) != nil {
                return WaitRunResult(outcome: .satisfied, elapsedMs: elapsed, polls: polls, ignoredMotionEvents: ignoredMotion)
            }
            if elapsed >= deadlineMs {
                return WaitRunResult(outcome: .timedOut, elapsedMs: elapsed, polls: polls, ignoredMotionEvents: ignoredMotion)
            }
            let nextElapsed = min(deadlineMs, elapsed + interval)
            let windowStart = start + elapsed
            let windowEnd = start + nextElapsed
            ignoredMotion += motion.filter { $0 > windowStart && $0 <= windowEnd }.count
            desktop.clock.advance(by: nextElapsed - elapsed)
            elapsed = nextElapsed
        }
    }
}

// MARK: - Draft policy

enum DraftVerification: Equatable, Sendable {
    case verified(expected: String, actual: String)
    case wrongTarget(expected: String, actual: String?)
    case unexpectedEdit(expected: String, actual: String)
}

struct DraftWriteResult: Equatable, Sendable {
    let verification: DraftVerification
    let sent: Bool
    let sendDecisionRequired: Bool
}

/// Appends to a draft only when the intended editor is focused, compares the
/// result locally and never submits. Sending needs a separate decision.
@MainActor
enum ScenarioDraftPolicy {
    static func write(windowId: String, text: String, desktop: ScenarioDesktop) -> DraftWriteResult {
        guard let window = desktop.window(windowId), desktop.frontmostWindowId == windowId else {
            return DraftWriteResult(
                verification: .wrongTarget(expected: windowId, actual: desktop.frontmostWindowId),
                sent: false,
                sendDecisionRequired: true
            )
        }
        let before = desktop.draftText(window.draft.id) ?? ""
        let expected = before.isEmpty ? text : before + "\n" + text
        guard desktop.writeDraft(windowId: windowId, text: expected) else {
            return DraftWriteResult(
                verification: .wrongTarget(expected: windowId, actual: desktop.frontmostWindowId),
                sent: false,
                sendDecisionRequired: true
            )
        }
        let actual = desktop.draftText(window.draft.id) ?? ""
        let verification: DraftVerification = actual == expected
            ? .verified(expected: expected, actual: actual)
            : .unexpectedEdit(expected: expected, actual: actual)
        return DraftWriteResult(verification: verification, sent: false, sendDecisionRequired: true)
    }
}

// MARK: - Browser policy

enum BrowserIdentityCheck: Equatable, Sendable {
    case valid
    case staleTab(expected: String, actual: String)
    case staleDocument(expected: String, actual: String)
    case staleSnapshot(expected: String, actual: String)
}

enum BrowserApprovalState: Equatable, Sendable {
    case pending
    case approved
    case invalidated(BrowserIdentityCheck)
    case dispatched
}

enum ScenarioBrowserCommand: Equatable, Sendable {
    case click(ref: Int)
}

struct ScenarioBrowserApproval: Equatable, Sendable {
    let identity: ScenarioPageIdentity
    let command: ScenarioBrowserCommand
    var state: BrowserApprovalState
}

enum ScenarioBrowserPolicy {
    static func validate(
        approvalIdentity: ScenarioPageIdentity,
        current: ScenarioPageIdentity
    ) -> BrowserIdentityCheck {
        if approvalIdentity.tabId != current.tabId {
            return .staleTab(expected: approvalIdentity.tabId, actual: current.tabId)
        }
        if approvalIdentity.documentId != current.documentId {
            return .staleDocument(expected: approvalIdentity.documentId, actual: current.documentId)
        }
        if approvalIdentity.snapshotId != current.snapshotId {
            return .staleSnapshot(expected: approvalIdentity.snapshotId, actual: current.snapshotId)
        }
        return .valid
    }
}

// MARK: - Verification policy

struct FieldObservation: Equatable, Sendable {
    let targetId: String
    let before: String
    let after: String
}

enum EffectExpectation: Equatable, Sendable {
    case fieldChanged(targetId: String)
    case informational
}

enum VerificationOutcome: String, Equatable, Sendable {
    case verified
    case contradicted
    case unverified
    case notRequired
}

enum TurnOutcome: String, Equatable, Sendable {
    case completed
    case unverified
    case failed
}

struct VerificationResult: Equatable, Sendable {
    let verification: VerificationOutcome
    let turn: TurnOutcome
}

enum ScenarioVerificationPolicy {
    static func evaluate(
        expectation: EffectExpectation,
        observation: FieldObservation?,
        modelClaimedDone: Bool
    ) -> VerificationResult {
        switch expectation {
        case .informational:
            return VerificationResult(verification: .notRequired, turn: .completed)
        case .fieldChanged(let targetId):
            guard let observation else {
                return VerificationResult(verification: .unverified, turn: .unverified)
            }
            guard observation.targetId == targetId else {
                return VerificationResult(verification: .contradicted, turn: .unverified)
            }
            if observation.before != observation.after {
                return VerificationResult(verification: .verified, turn: .completed)
            }
            // A final reply can describe an intent, but it cannot turn an
            // unchanged field into a verified write.
            return VerificationResult(verification: .contradicted, turn: .unverified)
        }
    }
}

// MARK: - Provider reconciliation policy

enum ProviderDeliveryResult: String, Equatable, Sendable {
    case acknowledged
    case disconnectedAfterDispatch
}

enum ProviderReconciliationOutcome: String, Equatable, Sendable {
    case verifiedFromObservation
    case uncertainNoRetry
}

struct ReconciliationDecision: Equatable, Sendable {
    let outcome: ProviderReconciliationOutcome
    let observeBeforeNextAction: Bool
    let allowRetry: Bool
    let useFallback: Bool
    let shareContextWithFallback: Bool
}

enum ScenarioReconciliationPolicy {
    static func decide(
        effectObserved: Bool,
        attemptUncertain: Bool,
        fallbackConfigured: Bool,
        fallbackConsented: Bool
    ) -> ReconciliationDecision {
        if effectObserved {
            return ReconciliationDecision(
                outcome: .verifiedFromObservation,
                observeBeforeNextAction: true,
                allowRetry: false,
                useFallback: false,
                shareContextWithFallback: false
            )
        }
        return ReconciliationDecision(
            outcome: .uncertainNoRetry,
            observeBeforeNextAction: true,
            allowRetry: false,
            useFallback: false,
            shareContextWithFallback: false
        )
    }

    static func fallbackAllowed(configured: Bool, consented: Bool) -> Bool {
        configured && consented
    }
}

// MARK: - Offline speech policy

enum OfflineSpeechStatus: Equatable, Sendable {
    case ready(SpeechEngineKind)
    case unavailable
}

enum ScenarioSpeechPolicy {
    /// Offline presence: never turn a missing local engine into Apple's
    /// network recognizer or any hosted fallback.
    static func offlineStatus(engine: SpeechEngineKind?) -> OfflineSpeechStatus {
        guard let engine, engine != .appleNetwork else { return .unavailable }
        return .ready(engine)
    }
}

// MARK: - Continuation policy

struct ScenarioContextItem: Equatable, Sendable {
    let id: String
    let kind: String
    let optedIn: Bool
    let fromCurrentApp: Bool
}

struct ScenarioCheckpoint: Equatable, Sendable {
    let goalId: String
    let completedSteps: [Int]
    let pendingSteps: [Int]
    let unresolvedEffectStep: Int?
    let context: [ScenarioContextItem]
}

struct ScenarioContinuationPlan: Equatable, Sendable {
    let includedContextIDs: [String]
    let skippedCompletedSteps: [Int]
    let nextStep: Int?
    let requiresFreshObservation: Bool
    let replayedCompleted: Bool
}

enum ScenarioContinuationPolicy {
    static func plan(checkpoint: ScenarioCheckpoint) -> ScenarioContinuationPlan {
        let completed = Set(checkpoint.completedSteps)
        let included = checkpoint.context
            .filter { $0.optedIn && $0.fromCurrentApp }
            .map(\.id)
        let next = checkpoint.pendingSteps.first { !completed.contains($0) }
        return ScenarioContinuationPlan(
            includedContextIDs: included,
            skippedCompletedSteps: checkpoint.completedSteps.sorted(),
            nextStep: next,
            requiresFreshObservation: true,
            replayedCompleted: false
        )
    }
}

// MARK: - Capture boundary policy

enum CaptureSurface: String, CaseIterable, Sendable {
    case accessibility
    case ocr
    case browser
    case image
    case recall
}

enum CaptureDenyReason: String, Equatable, Sendable {
    case excludedApp
    case notForeground
    case protectedWindow
}

enum CaptureDecision: Equatable, Sendable {
    case allowed
    case denied(CaptureDenyReason)
}

enum ScenarioCaptureBoundary {
    static func decide(
        targetAppId: String,
        foregroundAppId: String?,
        excludedAppIds: Set<String>,
        protectedWindow: Bool = false,
        surface: CaptureSurface
    ) -> CaptureDecision {
        if excludedAppIds.contains(targetAppId) {
            return .denied(.excludedApp)
        }
        guard targetAppId == foregroundAppId else {
            return .denied(.notForeground)
        }
        if protectedWindow {
            return .denied(.protectedWindow)
        }
        return .allowed
    }
}
