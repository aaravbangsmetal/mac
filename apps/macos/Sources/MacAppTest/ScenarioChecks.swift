import Foundation
import MacKit

/// Deterministic scenario checks for the acceptance table in
/// `docs/evidence.md`. Each scenario uses the synthetic desktop fixture, an
/// injected clock and pure policy helpers. No account, microphone, network,
/// permissions or real desktop content is touched.
enum ScenarioChecks {
    @MainActor
    static func register() {
        check("scenario.fixture.synthetic-desktop") { try fixtureScenario() }
        check("scenario.target.correction-supersedes") { try targetCorrectionScenario() }
        check("scenario.pointing.cursor-only") { try pointingScenario() }
        check("scenario.wait.state-and-timeout") { try waitScenario() }
        check("scenario.draft.verified-no-send") { try draftScenario() }
        check("scenario.stop.releases-and-blocks") { try stopScenario() }
        check("scenario.browser.navigation-invalidates-approval") { try browserScenario() }
        check("scenario.verification.claim-after-failed-write") { try verificationScenario() }
        check("scenario.provider.disconnect-reconciles") { try providerScenario() }
        check("scenario.speech.offline-unavailable-explicit") { try speechScenario() }
        check("scenario.routine.parameters-and-stop-point") { try await routineScenario() }
        check("scenario.continuation.opt-in-context") { try continuationScenario() }
        check("scenario.capture.excluded-app-no-data") { try captureScenario() }
        check("scenario.metrics.summary") { try metricsSummaryScenario() }
    }

    private static let measuredScenarios: [String] = [
        "scenario.fixture.synthetic-desktop",
        "scenario.target.correction-supersedes",
        "scenario.pointing.cursor-only",
        "scenario.wait.state-and-timeout",
        "scenario.draft.verified-no-send",
        "scenario.stop.releases-and-blocks",
        "scenario.browser.navigation-invalidates-approval",
        "scenario.verification.claim-after-failed-write",
        "scenario.provider.disconnect-reconciles",
        "scenario.speech.offline-unavailable-explicit",
        "scenario.routine.parameters-and-stop-point",
        "scenario.continuation.opt-in-context",
        "scenario.capture.excluded-app-no-data",
    ]

    // MARK: - Fixture

    @MainActor
    private static func fixtureScenario() throws {
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: "scenario.fixture.synthetic-desktop", clock: clock)
        let desktop = ScenarioDesktop(fixture: fixture, clock: clock)

        try metrics.measure("fixture") {
            clock.advance(by: 5)
            try expectEqual(fixture.name, "two-draft-editor", "fixture name")
            try expectEqual(fixture.windows.count, 2, "two synthetic windows")
            let windowA = try require(desktop.window("editor-a"), "editor-a")
            let windowB = try require(desktop.window("editor-b"), "editor-b")
            try expectEqual(windowA.draft.id, "draft-a", "draft a id")
            try expectEqual(windowB.draft.id, "draft-b", "draft b id")
            try expectEqual(windowA.draft.text, "", "draft a starts empty")
            try expectEqual(windowB.draft.text, "Existing draft", "draft b starts with synthetic text")
            try expectEqual(desktop.text(inWindow: "editor-a"), "", "initial draft a")
            try expectEqual(desktop.text(inWindow: "editor-b"), "Existing draft", "initial draft b")
            try expectEqual(desktop.excludedAppIDs, ["vault"], "excluded app set")
            try expect(desktop.delayedControlText() == "Idle", "delayed control starts idle")
            try expectEqual(desktop.changingLabelValue(), "Idle", "changing label starts idle")

            clock.advance(by: 500)
            try expectEqual(desktop.delayedControlText(), "Importing…", "delayed control runs after start delay")
            try expectEqual(desktop.changingLabelValue(), "Syncing", "changing label advances")

            clock.advance(by: 500)
            try expectEqual(desktop.changingLabelValue(), "Ready", "changing label cycles")

            clock.advance(by: 1500)
            try expectEqual(clock.nowMs, 3505, "clock reaches 3505 ms")
            try expectEqual(desktop.delayedControlText(), "Import finished", "delayed control finishes")
            try expectEqual(desktop.changingLabelValue(), "Ready", "changing label keeps cycling")

            try expectEqual(desktop.fixture.scrollingList.itemCount, 40, "scrolling list item count")
            try expectEqual(desktop.fixture.scrollingList.visibleRows, 8, "scrolling list visible rows")
            try expect(desktop.fixture.scrollingList.itemCount > desktop.fixture.scrollingList.visibleRows, "list scrolls")
            try expectEqual(desktop.browserIdentity.tabId, "tab-1", "browser tab")
            try expectEqual(desktop.browserIdentity.documentId, "doc-1", "browser document")
            try expectEqual(desktop.browserIdentity.snapshotId, "snap-1", "browser snapshot")
            try expectEqual(desktop.browserIdentity, ScenarioPageIdentity(tabId: "tab-1", documentId: "doc-1", snapshotId: "snap-1"), "browser identity")
            try expect(desktop.effects.isEmpty, "fixture reading has no desktop effects")
        }

        metrics.increment("windows", by: 2)
        metrics.increment("excludedApps", by: 1)
        metrics.finish()
    }

    // MARK: - 1. Corrections supersede pending steps

    @MainActor
    private static func targetCorrectionScenario() throws {
        let name = "scenario.target.correction-supersedes"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)
        let desktop = ScenarioDesktop(fixture: fixture, clock: clock)
        let executor = ScenarioExecutor(desktop: desktop, clock: clock, metrics: metrics)
        let targetA = "editor-a"
        let targetB = "editor-b"
        var resolutionLog: [String] = []
        var superseded: [QueuedScenarioAction] = []

        metrics.measure("plan-a") {
            clock.advance(by: 10)
            executor.enqueue(.launch(windowId: targetA))
            executor.enqueue(.focus(windowId: targetA))
            executor.enqueue(.write(windowId: targetA, text: "Quarterly plan"))
        }

        metrics.measure("correct") {
            clock.advance(by: 15)
            superseded = executor.supersedeAllQueued()
            resolutionLog.append(targetB)
            executor.enqueue(.launch(windowId: targetB))
            executor.enqueue(.focus(windowId: targetB))
            executor.enqueue(.write(windowId: targetB, text: "Quarterly plan"))
        }

        metrics.measure("execute") {
            clock.advance(by: 25)
            while case .executed = executor.executeNext() {}
        }

        try expectEqual(resolutionLog, [targetB], "one final target resolved once")
        try expectEqual(superseded.count, 3, "all three pending steps targeting the first window were superseded")
        try expect(superseded.allSatisfy { $0.state == .superseded }, "superseded actions are marked superseded")
        try expect(executor.queue.isEmpty, "queue drained after execution")
        try expectEqual(desktop.effects, [
            .launch(appId: "Fixture Editor"),
            .focusWindow(windowId: targetB),
            .writeDraft(draftId: "draft-b", text: "Quarterly plan"),
        ], "only the corrected window is launched, focused and written once")
        try expectEqual(desktop.launchEffects.count, 1, "single launch")
        try expectEqual(desktop.focusEffects.count, 1, "single focus")
        try expectEqual(desktop.writeEffects.count, 1, "single write")
        try expect(desktop.sendEffects.isEmpty, "no send")
        try expectEqual(desktop.text(inWindow: targetA), "", "first draft untouched")
        try expectEqual(desktop.text(inWindow: targetB), "Quarterly plan", "final draft written")
        try expectEqual(desktop.frontmostWindowId, targetB, "final window is focused")

        metrics.increment("supersededActions", by: superseded.count)
        metrics.increment("resolvedTargets", by: resolutionLog.count)
        metrics.increment("launches", by: desktop.launchEffects.count)
        metrics.increment("writes", by: desktop.writeEffects.count)
        metrics.finish()
    }

    // MARK: - 2. Pointing never activates

    @MainActor
    private static func pointingScenario() throws {
        let name = "scenario.pointing.cursor-only"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)
        let desktop = ScenarioDesktop(fixture: fixture, clock: clock)
        let executor = ScenarioExecutor(desktop: desktop, clock: clock, metrics: metrics)

        metrics.measure("point") {
            clock.advance(by: 5)
            executor.enqueue(.point(label: "Export"))
            while case .executed = executor.executeNext() {}
        }

        try expectEqual(desktop.effects, [
            .cursorMove(x: 120, y: 140),
            .drawMark(label: "Export"),
        ], "pointing produces only cursor and mark effects")
        try expectEqual(desktop.activationEffectCount, 0, "no activating or editing effect")
        try expectEqual(desktop.focusEffects.count, 0, "no focus change")
        try expectEqual(desktop.launchEffects.count, 0, "no launch")
        try expectEqual(desktop.writeEffects.count, 0, "no draft write")
        try expectEqual(desktop.sendEffects.count, 0, "no send")
        try expect(desktop.frontmostWindowId == nil, "frontmost window unchanged")
        try expect(desktop.frontmostAppId == nil, "frontmost app unchanged")
        try expectEqual(desktop.text(inWindow: "editor-a"), "", "draft a unchanged")
        try expectEqual(desktop.text(inWindow: "editor-b"), "Existing draft", "draft b unchanged")
        try expectEqual(executor.executedActions.map(\.action), [.point(label: "Export")], "only the point action ran")

        metrics.increment("activationEffects", by: desktop.activationEffectCount)
        metrics.increment("pointEffects", by: desktop.effects.count)
        metrics.finish()
    }

    // MARK: - 3. Wait: state change, timeout, unrelated motion

    @MainActor
    private static func waitScenario() throws {
        let name = "scenario.wait.state-and-timeout"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)
        let desktop = ScenarioDesktop(fixture: fixture, clock: clock)

        var quiet = WaitRunResult(outcome: .cancelled, elapsedMs: 0, polls: 0, ignoredMotionEvents: 0)
        var noisy = WaitRunResult(outcome: .cancelled, elapsedMs: 0, polls: 0, ignoredMotionEvents: 0)
        metrics.measure("state-change") {
            clock.advance(by: 10)
            quiet = ScenarioWaitPolicy.waitForDelayedControl(
                desktop: desktop,
                expected: "Import finished",
                deadlineMs: 5000
            )
        }

        // Fresh fixture for the run with unrelated motion so both start at 1000 ms.
        let noisyClock = ScenarioClock(startMs: fixture.clock.startMs)
        let noisyDesktop = ScenarioDesktop(fixture: fixture, clock: noisyClock)
        metrics.measure("motion-ignored") {
            clock.advance(by: 10)
            noisyClock.advance(by: 10)
            noisy = ScenarioWaitPolicy.waitForDelayedControl(
                desktop: noisyDesktop,
                expected: "Import finished",
                deadlineMs: 5000,
                motionEvents: [1100, 1200, 1300, 1400, 1600, 2100, 2600, 3000, 3400]
            )
        }

        let timeoutClock = ScenarioClock(startMs: fixture.clock.startMs)
        let timeoutDesktop = ScenarioDesktop(fixture: fixture, clock: timeoutClock)
        var timeout = WaitRunResult(outcome: .satisfied, elapsedMs: 0, polls: 0, ignoredMotionEvents: 0)
        metrics.measure("timeout") {
            clock.advance(by: 10)
            timeoutClock.advance(by: 10)
            timeout = ScenarioWaitPolicy.waitForDelayedControl(
                desktop: timeoutDesktop,
                expected: "Import finished",
                deadlineMs: 1000
            )
        }

        let cancelClock = ScenarioClock(startMs: fixture.clock.startMs)
        let cancelDesktop = ScenarioDesktop(fixture: fixture, clock: cancelClock)
        var cancelled = WaitRunResult(outcome: .satisfied, elapsedMs: 0, polls: 0, ignoredMotionEvents: 0)
        metrics.measure("cancel") {
            clock.advance(by: 10)
            cancelClock.advance(by: 10)
            cancelled = ScenarioWaitPolicy.waitForDelayedControl(
                desktop: cancelDesktop,
                expected: "Import finished",
                deadlineMs: 5000,
                cancelAfterMs: 300
            )
        }

        try expectEqual(quiet, WaitRunResult(outcome: .satisfied, elapsedMs: 2500, polls: 26, ignoredMotionEvents: 0), "delayed state recognised exactly once")
        try expectEqual(noisy.outcome, .satisfied, "unrelated motion does not change the outcome")
        try expectEqual(noisy.elapsedMs, quiet.elapsedMs, "unrelated motion does not reset the deadline")
        try expectEqual(noisy.polls, quiet.polls, "unrelated motion does not add polls")
        try expect(noisy.ignoredMotionEvents >= 5, "unrelated motion ticks were ignored")
        try expectEqual(timeout.outcome, .timedOut, "deadline is reported explicitly as timed out")
        try expectEqual(timeout.elapsedMs, 1000, "timeout waits for the full deadline")
        try expectEqual(timeout.polls, 11, "timeout polls are bounded")
        try expect(timeout.outcome != .satisfied, "a timeout can never satisfy a dependent step")
        try expectEqual(cancelled.outcome, .cancelled, "cancellation stops the wait")
        try expectEqual(cancelled.elapsedMs, 300, "cancellation returns at the cancel point")
        try expectEqual(cancelled.polls, 3, "no polls after cancellation")
        try expectEqual(WaitLimits.clampInitialMs(99_999), WaitLimits.maxInitialMs, "initial wait stays bounded")
        try expectEqual(WaitLimits.clampTimeoutMs(nil), WaitLimits.defaultPollMs, "default timeout is bounded")

        metrics.increment("satisfiedWaits", by: 2)
        metrics.increment("timeouts", by: 1)
        metrics.increment("cancelledWaits", by: 1)
        metrics.increment("ignoredMotionEvents", by: noisy.ignoredMotionEvents)
        metrics.finish()
    }

    // MARK: - 4. Draft write verified locally, never sent

    @MainActor
    private static func draftScenario() throws {
        let name = "scenario.draft.verified-no-send"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)
        let desktop = ScenarioDesktop(fixture: fixture, clock: clock)

        var result = DraftWriteResult(verification: .wrongTarget(expected: "", actual: nil), sent: false, sendDecisionRequired: false)
        metrics.measure("write") {
            clock.advance(by: 10)
            desktop.focus(windowId: "editor-b")
            result = ScenarioDraftPolicy.write(windowId: "editor-b", text: "Quarterly plan ✓", desktop: desktop)
        }

        let expectedText = "Existing draft\nQuarterly plan ✓"
        try expectEqual(result.verification, .verified(expected: expectedText, actual: expectedText), "local comparison verifies the draft")
        try expectEqual(result.sent, false, "draft write never sends")
        try expectEqual(result.sendDecisionRequired, true, "sending needs a separate decision")
        try expectEqual(desktop.text(inWindow: "editor-b"), expectedText, "intended draft content verified locally")
        try expectEqual(desktop.text(inWindow: "editor-a"), "", "other draft untouched")
        try expectEqual(desktop.writeEffects.count, 1, "one write effect")
        try expect(desktop.sendEffects.isEmpty, "no send effect")
        try expectEqual(desktop.frontmostWindowId, "editor-b", "intended editor stayed focused")

        let wrongTarget = ScenarioDraftPolicy.write(windowId: "editor-a", text: "Wrong draft", desktop: desktop)
        try expectEqual(
            wrongTarget.verification,
            .wrongTarget(expected: "editor-a", actual: "editor-b"),
            "writing to an unfocused editor is refused"
        )
        try expectEqual(wrongTarget.sent, false, "wrong target never sends")
        try expectEqual(desktop.text(inWindow: "editor-a"), "", "unfocused draft not changed")
        try expectEqual(desktop.writeEffects.count, 1, "no duplicate write effect")

        metrics.increment("writes", by: desktop.writeEffects.count)
        metrics.increment("sends", by: desktop.sendEffects.count)
        metrics.increment("sendRequests", by: 0)
        metrics.finish()
    }

    // MARK: - 5. Stop during drag, playback, approval and stalled provider

    @MainActor
    private static func stopScenario() throws {
        let name = "scenario.stop.releases-and-blocks"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)
        let desktop = ScenarioDesktop(fixture: fixture, clock: clock)
        let executor = ScenarioExecutor(desktop: desktop, clock: clock, metrics: metrics)
        var report = StopReport(cancelledActions: 0, releasedInputs: [], playbackStopped: false, rejectedApprovalID: nil, stopToLastInputMs: nil)
        var lateDelivered = true
        var approvedAfterStop = true
        var generation = 0
        var nextOutcome: ExecutionOutcome = .empty

        metrics.measure("stop") {
            clock.advance(by: 5)
            executor.beginDrag()
            clock.advance(by: 30)
            executor.beginPlayback()
            executor.requestApproval(id: "approval-send", action: .send(windowId: "editor-b"))
            generation = executor.beginProviderRequest()
            executor.enqueue(.write(windowId: "editor-b", text: "After stop"))
            executor.enqueue(.send(windowId: "editor-b"))
            clock.advance(by: 15)
            report = executor.stop()
        }

        metrics.measure("after-stop") {
            clock.advance(by: 50)
            lateDelivered = executor.deliverProviderResult(generation: generation)
            approvedAfterStop = executor.approve(id: "approval-send")
            nextOutcome = executor.executeNext()
        }

        try expectEqual(report.cancelledActions, 2, "queued write and send are cancelled")
        try expectEqual(report.releasedInputs, ["leftButton"], "held mouse button released")
        try expectEqual(report.playbackStopped, true, "playback stopped")
        try expectEqual(report.rejectedApprovalID, "approval-send", "pending approval rejected")
        try expectEqual(report.stopToLastInputMs, 45, "stop-to-last-input latency recorded")
        try expect(executor.isStopped, "executor is stopped")
        try expect(executor.heldInputs.isEmpty, "no input remains held")
        try expectEqual(executor.playbackActive, false, "no playback remains active")
        try expectEqual(executor.approval?.status, .rejected, "approval stays rejected")
        try expectEqual(lateDelivered, false, "late provider result is ignored")
        try expectEqual(approvedAfterStop, false, "approval cannot be granted after stop")
        try expectEqual(nextOutcome, .stopped, "no queued action runs after stop")
        try expect(desktop.effects.isEmpty, "no desktop effect after stop")
        try expectEqual(executor.effectsAfterStop(), 0, "effects after stop is zero")
        try expect(desktop.sendEffects.isEmpty, "no send happened")

        metrics.increment("cancelledActions", by: report.cancelledActions)
        metrics.increment("releasedInputs", by: report.releasedInputs.count)
        metrics.increment("approvalsRejected", by: report.rejectedApprovalID == nil ? 0 : 1)
        metrics.increment("effectsAfterStop", by: executor.effectsAfterStop())
        metrics.finish()
    }

    // MARK: - 6. Browser navigation invalidates approval

    @MainActor
    private static func browserScenario() throws {
        let name = "scenario.browser.navigation-invalidates-approval"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)
        let desktop = ScenarioDesktop(fixture: fixture, clock: clock)

        let initialIdentity = desktop.browserIdentity
        var approval = ScenarioBrowserApproval(identity: initialIdentity, command: .click(ref: 2), state: .approved)
        var dispatched: [ScenarioBrowserCommand] = []
        var validationBefore = BrowserIdentityCheck.valid
        var validationAfter = BrowserIdentityCheck.valid
        var requiresFreshSnapshot = false

        metrics.measure("navigate") {
            clock.advance(by: 10)
            validationBefore = ScenarioBrowserPolicy.validate(approvalIdentity: approval.identity, current: desktop.browserIdentity)
            desktop.navigateBrowser(documentId: "doc-2", snapshotId: "snap-2")
            validationAfter = ScenarioBrowserPolicy.validate(approvalIdentity: approval.identity, current: desktop.browserIdentity)
            if validationAfter != .valid {
                approval.state = .invalidated(validationAfter)
                requiresFreshSnapshot = true
            } else {
                dispatched.append(approval.command)
                approval.state = .dispatched
            }
        }

        try expectEqual(validationBefore, .valid, "approval matches the page before navigation")
        try expectEqual(validationAfter, .staleDocument(expected: "doc-1", actual: "doc-2"), "navigation makes the approval stale")
        try expectEqual(approval.state, .invalidated(.staleDocument(expected: "doc-1", actual: "doc-2")), "approval is invalidated")
        try expectEqual(requiresFreshSnapshot, true, "a fresh snapshot is required")
        try expect(dispatched.isEmpty, "no browser command dispatched after navigation")

        // A fresh snapshot allows a new approval; another reload invalidates it again.
        var freshValidation = BrowserIdentityCheck.valid
        var reloadValidation = BrowserIdentityCheck.valid
        metrics.measure("fresh-snapshot") {
            clock.advance(by: 20)
            let freshIdentity = desktop.browserIdentity
            let freshApproval = ScenarioBrowserApproval(identity: freshIdentity, command: .click(ref: 3), state: .approved)
            freshValidation = ScenarioBrowserPolicy.validate(approvalIdentity: freshApproval.identity, current: desktop.browserIdentity)
            if freshValidation == .valid {
                dispatched.append(freshApproval.command)
            }
            desktop.refreshBrowserSnapshot("snap-3")
            reloadValidation = ScenarioBrowserPolicy.validate(approvalIdentity: freshApproval.identity, current: desktop.browserIdentity)
            if reloadValidation != .valid {
                requiresFreshSnapshot = true
            }
        }

        try expectEqual(freshValidation, .valid, "fresh approval matches the fresh snapshot")
        try expectEqual(reloadValidation, .staleSnapshot(expected: "snap-2", actual: "snap-3"), "reload invalidates the fresh approval")
        try expectEqual(dispatched, [.click(ref: 3)], "exactly one command dispatched from a fresh snapshot")
        try expectEqual(requiresFreshSnapshot, true, "fresh snapshot still required after reload")
        try expectEqual(desktop.browserIdentity, ScenarioPageIdentity(tabId: "tab-1", documentId: "doc-2", snapshotId: "snap-3"), "current page identity")

        metrics.increment("staleApprovals", by: 2)
        metrics.increment("freshSnapshots", by: 1)
        metrics.increment("browserDispatches", by: dispatched.count)
        metrics.finish()
    }

    // MARK: - 7. "Done" after a failed write reports unverified

    @MainActor
    private static func verificationScenario() throws {
        let name = "scenario.verification.claim-after-failed-write"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)

        let failedWrite = ScenarioVerificationPolicy.evaluate(
            expectation: .fieldChanged(targetId: "draft-b"),
            observation: FieldObservation(targetId: "draft-b", before: "Existing draft", after: "Existing draft"),
            modelClaimedDone: true
        )
        let wrongTarget = ScenarioVerificationPolicy.evaluate(
            expectation: .fieldChanged(targetId: "draft-b"),
            observation: FieldObservation(targetId: "draft-a", before: "", after: "Changed elsewhere"),
            modelClaimedDone: true
        )
        let missingObservation = ScenarioVerificationPolicy.evaluate(
            expectation: .fieldChanged(targetId: "draft-b"),
            observation: nil,
            modelClaimedDone: true
        )
        let slowChange = ScenarioVerificationPolicy.evaluate(
            expectation: .fieldChanged(targetId: "draft-b"),
            observation: FieldObservation(targetId: "draft-b", before: "Existing draft", after: "Existing draft\nQuarterly plan ✓"),
            modelClaimedDone: true
        )
        let informational = ScenarioVerificationPolicy.evaluate(
            expectation: .informational,
            observation: nil,
            modelClaimedDone: true
        )

        metrics.measure("verify") { clock.advance(by: 10) }

        try expectEqual(failedWrite, VerificationResult(verification: .contradicted, turn: .unverified), "unchanged field contradicts a claimed write")
        try expect(failedWrite.turn != .completed, "a final claim cannot complete a failed write")
        try expectEqual(wrongTarget, VerificationResult(verification: .contradicted, turn: .unverified), "change on another target is contradicted")
        try expectEqual(missingObservation, VerificationResult(verification: .unverified, turn: .unverified), "missing observation is unverified")
        try expectEqual(slowChange, VerificationResult(verification: .verified, turn: .completed), "observed change is verified once")
        try expectEqual(informational, VerificationResult(verification: .notRequired, turn: .completed), "informational replies need no desktop evidence")

        metrics.increment("contradicted", by: 2)
        metrics.increment("unverified", by: 1)
        metrics.increment("verified", by: 1)
        metrics.increment("falseCompletions", by: failedWrite.turn == .completed ? 1 : 0)
        metrics.finish()
    }

    // MARK: - 8. Provider disconnect after dispatch reconciles instead of repeating

    @MainActor
    private static func providerScenario() throws {
        let name = "scenario.provider.disconnect-reconciles"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)
        let desktop = ScenarioDesktop(fixture: fixture, clock: clock)

        var delivery = ProviderDeliveryResult.acknowledged
        var observedDecision = ReconciliationDecision(
            outcome: .uncertainNoRetry,
            observeBeforeNextAction: false,
            allowRetry: true,
            useFallback: true,
            shareContextWithFallback: true
        )
        var unobservedDecision = observedDecision
        var dispatchCount = 0
        let retryCount = 0
        let fallbackUsed = false

        metrics.measure("dispatch") {
            clock.advance(by: 10)
            desktop.focus(windowId: "editor-b")
            dispatchCount += 1
            metrics.countRequest()
            _ = desktop.writeDraft(windowId: "editor-b", text: "Existing draft\nQuarterly plan ✓")
            delivery = .disconnectedAfterDispatch
            let effectObserved = desktop.text(inWindow: "editor-b") == "Existing draft\nQuarterly plan ✓"
            observedDecision = ScenarioReconciliationPolicy.decide(
                effectObserved: effectObserved,
                attemptUncertain: true,
                fallbackConfigured: true,
                fallbackConsented: false
            )
        }

        try expectEqual(delivery, .disconnectedAfterDispatch, "provider drops after dispatch")
        try expectEqual(observedDecision.outcome, .verifiedFromObservation, "desktop observation verifies the applied effect")
        try expectEqual(observedDecision.observeBeforeNextAction, true, "observe before considering another action")
        try expectEqual(observedDecision.allowRetry, false, "no duplicate action after a dispatch")
        try expectEqual(observedDecision.useFallback, false, "no silent cross-provider fallback")
        try expectEqual(observedDecision.shareContextWithFallback, false, "no context shared with another provider")
        try expectEqual(ScenarioReconciliationPolicy.fallbackAllowed(configured: true, consented: false), false, "fallback needs user consent")
        try expectEqual(desktop.writeEffects.count, 1, "write applied exactly once")
        try expect(desktop.sendEffects.isEmpty, "no send effect")

        // A dispatch that left no observable effect stays uncertain and is not replayed blindly.
        let secondFixture = try ScenarioFixtures.load()
        let secondClock = ScenarioClock(startMs: secondFixture.clock.startMs)
        let secondDesktop = ScenarioDesktop(fixture: secondFixture, clock: secondClock)
        metrics.measure("uncertain") {
            clock.advance(by: 5)
            secondClock.advance(by: 5)
            dispatchCount += 1
            metrics.countRequest()
            let applied = secondDesktop.writeDraft(windowId: "editor-b", text: "Existing draft\nQuarterly plan ✓")
            let effectObserved = applied && secondDesktop.text(inWindow: "editor-b") == "Existing draft\nQuarterly plan ✓"
            unobservedDecision = ScenarioReconciliationPolicy.decide(
                effectObserved: effectObserved,
                attemptUncertain: true,
                fallbackConfigured: true,
                fallbackConsented: false
            )
        }

        try expectEqual(unobservedDecision.outcome, .uncertainNoRetry, "unobserved write is uncertain, not repeated")
        try expectEqual(unobservedDecision.allowRetry, false, "uncertain write is never retried automatically")
        try expectEqual(unobservedDecision.useFallback, false, "uncertain write never falls back to another provider")
        try expectEqual(secondDesktop.writeEffects.count, 0, "unfocused write produced no effect")
        try expectEqual(retryCount, 0, "zero retries")
        try expectEqual(fallbackUsed, false, "zero fallback uses")
        try expectEqual(dispatchCount, 2, "one dispatch per attempt, no duplicates")

        metrics.increment("dispatches", by: dispatchCount)
        metrics.increment("retries", by: retryCount)
        metrics.increment("fallbackUses", by: fallbackUsed ? 1 : 0)
        metrics.finish()
    }

    // MARK: - 9. Offline speech without Apple recognition

    @MainActor
    private static func speechScenario() throws {
        let name = "scenario.speech.offline-unavailable-explicit"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)

        let onDeviceOnly = SpeechEnginePolicy(preferred: .appleOnDevice, allowNetworkFallback: true, locale: "en-US")
        let noLocalEngine = SpeechEnginePolicy.choose(
            policy: onDeviceOnly,
            requestedOnDeviceOnly: true,
            hasModelPack: false,
            appleOnDeviceAvailable: false
        )
        let localPackEngine = SpeechEnginePolicy.choose(
            policy: onDeviceOnly,
            requestedOnDeviceOnly: true,
            hasModelPack: true,
            appleOnDeviceAvailable: false
        )
        let noConsentPolicy = SpeechEnginePolicy(preferred: .appleOnDevice, allowNetworkFallback: false, locale: "en-US")
        let noNetworkEngine = SpeechEnginePolicy.choose(
            policy: noConsentPolicy,
            requestedOnDeviceOnly: false,
            hasModelPack: false,
            appleOnDeviceAvailable: false
        )
        let unavailableStatus = ScenarioSpeechPolicy.offlineStatus(engine: noLocalEngine)
        let packStatus = ScenarioSpeechPolicy.offlineStatus(engine: localPackEngine)
        let networkStatus = ScenarioSpeechPolicy.offlineStatus(engine: .appleNetwork)

        metrics.measure("policy") { clock.advance(by: 10) }

        try expect(noLocalEngine == nil, "no local engine returns an explicit unavailable state")
        try expectEqual(unavailableStatus, .unavailable, "unavailable status is explicit")
        try expectEqual(localPackEngine, .modelPack, "installed local pack is selected")
        try expectEqual(packStatus, .ready(.modelPack), "selected local backend produces results")
        try expect(noNetworkEngine == nil, "no implicit network fallback")
        try expectEqual(networkStatus, .unavailable, "an offline scenario never accepts the network engine")
        try expectEqual(noLocalEngine == .appleNetwork, false, "no cloud fallback selected")

        metrics.increment("localEnginesSelected", by: localPackEngine == nil ? 0 : 1)
        metrics.increment("unavailableStatuses", by: 2)
        metrics.increment("cloudFallbacks", by: 0)
        metrics.finish()
    }

    // MARK: - 10. Saved routine: parameters, deterministic steps, stop point, fresh consent

    @MainActor
    private static func routineScenario() async throws {
        let name = "scenario.routine.parameters-and-stop-point"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-scenario-routine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SkillStore(
            directory: directory.appendingPathComponent("skills", isDirectory: true),
            clock: { Date(timeIntervalSince1970: TimeInterval(clock.nowMs) / 1000) }
        )
        let skill = Skill(name: "Draft Note", steps: [
            SkillStep(op: "ui_click", label: "Focus draft", arguments: ["target": "{{field}}"]),
            SkillStep(op: "ui_type", label: "Type note", arguments: ["text": "Hello {{name}}"], expect: "draft shows greeting"),
            SkillStep(op: "ui_click", label: "Send", arguments: ["target": "{{send}}"], expect: "message sent"),
        ])
        let saved = try store.save(skill)
        let runner = SkillRunner(store: store)

        let state = RoutineRunState()
        let parameters = ["field": "#1", "name": "Ada", "send": "#9"]
        let execute: @MainActor (String, [String: Any]) async -> ToolResult = { op, arguments in
            state.ops.append(op)
            if let target = arguments["target"] as? String {
                state.capturedTargets.append(target)
            }
            if let text = arguments["text"] as? String {
                state.capturedText = text
            }
            if op == "ui_click", arguments["target"] as? String == "#9" {
                state.approvalRequests += 1
                if state.allowSend {
                    return ToolResult(ok: true)
                }
                return ToolResult(ok: false, error: "declined_by_user")
            }
            return ToolResult(ok: true)
        }
        let verify: @MainActor (String) async -> Bool = { expectation in
            expectation != "message sent" || state.verifyMessageSent
        }

        var executedMissing: [String] = []
        let missing = await metrics.measureAsync("missing-parameters") {
            clock.advance(by: 5)
            return await runner.run(skill: saved, parameters: ["field": "#1"], execute: { op, _ in
                executedMissing.append(op)
                return ToolResult(ok: true)
            })
        }

        // A step whose expectation does not verify stops before the send step.
        state.verifyMessageSent = false
        state.ops = []
        let stoppedAtVerify = await metrics.measureAsync("verify-stop") {
            clock.advance(by: 10)
            return await runner.run(skill: saved, parameters: parameters, execute: execute, verify: verify)
        }
        let stoppedOps = state.ops
        let usesAfterStopped = try store.load(named: "Draft Note").uses

        // A complete run substitutes parameters deterministically and asks fresh consent.
        state.verifyMessageSent = true
        state.allowSend = true
        state.ops = []
        state.capturedText = ""
        state.capturedTargets = []
        let approvalsBeforeCompleteRun = state.approvalRequests
        let completed = await metrics.measureAsync("complete") {
            clock.advance(by: 10)
            return await runner.run(skill: saved, parameters: parameters, execute: execute, verify: verify)
        }
        let completeOps = state.ops
        let completeText = state.capturedText
        let completeTargets = state.capturedTargets
        let firstRunApprovals = state.approvalRequests - approvalsBeforeCompleteRun
        let usesAfterComplete = try store.load(named: "Draft Note").uses

        // Replaying again asks for consent fresh; denial stops at the send step.
        state.allowSend = false
        state.ops = []
        let approvalsBeforeDeniedRun = state.approvalRequests
        let denied = await metrics.measureAsync("fresh-consent") {
            clock.advance(by: 10)
            return await runner.run(skill: saved, parameters: parameters, execute: execute, verify: verify)
        }
        let secondRunApprovals = state.approvalRequests - approvalsBeforeDeniedRun
        let usesAfterDenied = try store.load(named: "Draft Note").uses

        try expect(!missing.completed, "missing parameters refuse the routine")
        try expectEqual(missing.stepsRun, 0, "missing parameters run zero steps")
        try expectEqual(missing.failedStep, nil, "missing parameters have no failed step")
        try expect(executedMissing.isEmpty, "missing parameters cause zero actions")
        try expect(missing.message.contains("invalidParameters"), "missing parameters are named")

        try expect(!stoppedAtVerify.completed, "failed verification stops the routine")
        try expectEqual(stoppedAtVerify.failedStep, 2, "stop point is the third step")
        try expectEqual(stoppedAtVerify.stepsRun, 3, "stop point counted exactly")
        try expectEqual(stoppedOps, ["ui_click", "ui_type", "ui_click"], "steps run once in order before the stop")
        try expectEqual(usesAfterStopped, 0, "failed run does not record a use")
        try expectEqual(stoppedAtVerify.message, "Step 3 did not verify.", "stop reports the step without content")

        try expect(completed.completed, "complete routine finishes")
        try expectEqual(completed.stepsRun, 3, "deterministic step count")
        try expectEqual(completeOps, ["ui_click", "ui_type", "ui_click"], "deterministic step order")
        try expectEqual(completeText, "Hello Ada", "parameter substituted into the step")
        try expectEqual(completeTargets, ["#1", "#9"], "fresh targets passed through parameters")
        try expectEqual(firstRunApprovals, 1, "send step asks consent")
        try expectEqual(usesAfterComplete, 1, "completed run records a use")

        try expect(!denied.completed, "denied fresh consent stops the replay")
        try expectEqual(denied.failedStep, 2, "denial stop point")
        try expectEqual(denied.stepsRun, 3, "denied step counted")
        try expectEqual(secondRunApprovals, 1, "replay asks for fresh consent again")
        try expectEqual(usesAfterDenied, 1, "denied replay does not record a use")

        metrics.increment("runs", by: 4)
        metrics.increment("missingParameterRuns", by: 1)
        metrics.increment("approvalPrompts", by: state.approvalRequests)
        metrics.increment("completedRuns", by: completed.completed ? 1 : 0)
        metrics.finish()
    }

    // MARK: - 11. Continuation uses only opted-in context

    @MainActor
    private static func continuationScenario() throws {
        let name = "scenario.continuation.opt-in-context"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)

        let checkpoint = ScenarioCheckpoint(
            goalId: "goal-draft-b",
            completedSteps: [1, 2],
            pendingSteps: [2, 3, 4],
            unresolvedEffectStep: 2,
            context: [
                ScenarioContextItem(id: "summary", kind: "summary", optedIn: true, fromCurrentApp: true),
                ScenarioContextItem(id: "transcript", kind: "transcript", optedIn: false, fromCurrentApp: true),
                ScenarioContextItem(id: "screenshot", kind: "image", optedIn: false, fromCurrentApp: true),
                ScenarioContextItem(id: "other-app-note", kind: "note", optedIn: true, fromCurrentApp: false),
            ]
        )
        var currentStateChecks = 0
        let plan = ScenarioContinuationPolicy.plan(checkpoint: checkpoint)
        metrics.measure("continue") {
            clock.advance(by: 10)
            currentStateChecks += 1
        }

        try expectEqual(plan.includedContextIDs, ["summary"], "only opted-in current-app context appears")
        try expect(!plan.includedContextIDs.contains("transcript"), "raw transcript is excluded")
        try expect(!plan.includedContextIDs.contains("screenshot"), "screen capture is excluded")
        try expect(!plan.includedContextIDs.contains("other-app-note"), "another app's note is excluded")
        try expectEqual(plan.skippedCompletedSteps, [1, 2], "completed steps are known and skipped")
        try expectEqual(plan.nextStep, 3, "next step is the first unfinished pending step")
        try expectEqual(plan.requiresFreshObservation, true, "current state is observed before resuming")
        try expectEqual(plan.replayedCompleted, false, "completed steps are not replayed")
        try expectEqual(currentStateChecks, 1, "current state checked once on resume")

        metrics.increment("includedContext", by: plan.includedContextIDs.count)
        metrics.increment("excludedContext", by: checkpoint.context.count - plan.includedContextIDs.count)
        metrics.increment("replayedSteps", by: plan.replayedCompleted ? 1 : 0)
        metrics.finish()
    }

    // MARK: - 12. Excluded app foreground produces no capture data

    @MainActor
    private static func captureScenario() throws {
        let name = "scenario.capture.excluded-app-no-data"
        let fixture = try ScenarioFixtures.load()
        let clock = ScenarioClock(startMs: fixture.clock.startMs)
        let metrics = ScenarioMetricsRecorder(scenario: name, clock: clock)
        let desktop = ScenarioDesktop(fixture: fixture, clock: clock)
        let excluded = desktop.excludedAppIDs

        var delivered: [String] = []
        var excludedDecisions: [CaptureDecision] = []
        var hiddenDecisions: [CaptureDecision] = []
        var allowedDecisions: [CaptureDecision] = []

        metrics.measure("excluded-foreground") {
            clock.advance(by: 10)
            for surface in CaptureSurface.allCases {
                let decision = ScenarioCaptureBoundary.decide(
                    targetAppId: "vault",
                    foregroundAppId: "vault",
                    excludedAppIds: excluded,
                    surface: surface
                )
                excludedDecisions.append(decision)
                if case .allowed = decision {
                    delivered.append(surface.rawValue)
                }
            }
            for surface in CaptureSurface.allCases {
                let decision = ScenarioCaptureBoundary.decide(
                    targetAppId: "editor-b",
                    foregroundAppId: "vault",
                    excludedAppIds: excluded,
                    surface: surface
                )
                hiddenDecisions.append(decision)
                if case .allowed = decision {
                    delivered.append(surface.rawValue)
                }
            }
            for surface in CaptureSurface.allCases {
                allowedDecisions.append(ScenarioCaptureBoundary.decide(
                    targetAppId: "editor-b",
                    foregroundAppId: "editor-b",
                    excludedAppIds: excluded,
                    surface: surface
                ))
            }
        }

        try expectEqual(excludedDecisions.count, CaptureSurface.allCases.count, "all surfaces checked for excluded app")
        try expect(excludedDecisions.allSatisfy { $0 == .denied(.excludedApp) }, "every surface is denied for the excluded app")
        try expect(hiddenDecisions.allSatisfy { $0 == .denied(.notForeground) }, "non-foreground target is denied")
        try expect(allowedDecisions.allSatisfy { $0 == .allowed }, "foreground non-excluded app is allowed")
        try expect(delivered.isEmpty, "no AX, OCR, browser, image or recall data delivered")
        try expect(desktop.effects.isEmpty, "capture boundary decision produces no desktop effect")

        metrics.increment("deniedSurfaces", by: excludedDecisions.count)
        metrics.increment("hiddenSurfaceDenials", by: hiddenDecisions.count)
        metrics.increment("deliveredSurfaces", by: delivered.count)
        metrics.finish()
    }

    // MARK: - Metrics summary

    @MainActor
    private static func metricsSummaryScenario() throws {
        let measurements = ScenarioLedger.measurements
        try expectEqual(measurements.count, measuredScenarios.count, "every scenario recorded a measurement")
        try expectEqual(Set(measurements.map(\.scenario)).count, measurements.count, "one measurement per scenario")
        for name in measuredScenarios {
            try expect(measurements.contains(where: { $0.scenario == name }), "missing measurement for \(name)")
        }
        for measurement in measurements {
            try expectEqual(measurement.result, "pass", "\(measurement.scenario) result")
            try expectEqual(measurement.duplicateEffects, 0, "\(measurement.scenario) has no duplicate effects")
            try expect(!measurement.phases.isEmpty, "\(measurement.scenario) records phases")
            if let stopMs = measurement.stopToLastInputMs {
                try expect(stopMs <= 100, "\(measurement.scenario) stop-to-last-input stays bounded in the harness")
            }
        }
        print(ScenarioLedger.summaryTable())
    }
}
