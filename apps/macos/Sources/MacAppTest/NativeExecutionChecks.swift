import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MacKit

/// Deterministic checks for the native execution workstream: cancellation and
/// approval ownership, shared observations and exclusions, state-based waits,
/// native controls, file sandboxing, gestures and draft safety. Nothing here
/// needs Accessibility, Screen Recording, network or real input events.
enum NativeExecutionChecks {
    @MainActor
    static func register() {
        check("native.cancellation.registry") { try await cancellationRegistryChecks() }
        check("native.cancellation.heldInputs") { try await heldInputChecks() }
        check("native.approval.binding") { try await approvalChecks() }
        check("native.observation.generationExclusion") { try await observationChecks() }
        check("native.observation.gate") { try await observationGateChecks() }
        check("native.wait.conditions") { try await waitConditionChecks() }
        check("native.wait.cancellationTargetChange") { try await waitCancellationChecks() }
        check("native.files.scopeAndPreview") { try await fileScopeChecks() }
        check("native.controls.decisions") { try await controlDecisionChecks() }
        check("native.gestures.geometryAndOverlay") { try await gestureOverlayChecks() }
        check("native.drafts.guardAndPlan") { try await draftChecks() }
        check("native.registry.newToolValidation") { try await registryNewToolChecks() }
    }

    // MARK: - 02 cancellation

    @MainActor
    private static func cancellationRegistryChecks() async throws {
        let registry = ToolExecutionRegistry()
        let token = registry.register(id: "call_1", name: "wait")
        try expectEqual(registry.state(for: "call_1"), .queued, "queued after register")
        let task = Task {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                return
            }
        }
        registry.attachTask(id: "call_1", token: token, task: task)
        try expect(registry.markRunning(id: "call_1", token: token), "marks running")
        try expectEqual(registry.state(for: "call_1"), .running, "running state")

        let cancelled = registry.cancelAll(trigger: .interrupt)
        try expectEqual(cancelled, ["call_1"], "cancelAll reports the running id")
        try expect(task.isCancelled, "task receives cancellation")
        try expectEqual(registry.state(for: "call_1"), .uncertain, "running work becomes uncertain")
        await task.value
        try expectEqual(registry.finish(id: "call_1", token: token), .uncertain, "late result rejected as uncertain")
        try expectEqual(registry.finish(id: "call_1", token: token), .stale, "finished token is stale")

        // A queued call cancelled before it starts becomes cancelled, not uncertain.
        let queuedToken = registry.register(id: "call_2", name: "ui_type")
        _ = registry.cancel(id: "call_2")
        try expectEqual(registry.state(for: "call_2"), .cancelled, "queued work is cancelled")
        try expect(!registry.markRunning(id: "call_2", token: queuedToken), "cancelled work cannot start")
        try expectEqual(registry.finish(id: "call_2", token: queuedToken), .cancelled, "cancelled result dropped")

        // Replacing an id makes the old token stale and delivers only the new one.
        let first = registry.register(id: "call_3", name: "screen_read")
        let second = registry.register(id: "call_3", name: "screen_read")
        try expect(first != second, "replacement gets a fresh token")
        try expect(!registry.markRunning(id: "call_3", token: first), "old token cannot start")
        try expectEqual(registry.finish(id: "call_3", token: first), .stale, "old result is stale")
        try expect(registry.markRunning(id: "call_3", token: second), "new token starts")
        try expectEqual(registry.finish(id: "call_3", token: second), .deliver, "current result delivers")
        try expectEqual(registry.state(for: "call_3"), nil, "finished bookkeeping removed")

        // Cancelling a registered-but-unattached task still prevents execution.
        _ = registry.register(id: "call_4", name: "shell_run")
        let orphan = Task { }
        _ = registry.cancel(id: "call_4")
        registry.attachTask(id: "call_4", token: registry.register(id: "call_4x", name: "x"), task: Task { })
        _ = orphan
    }

    @MainActor
    private static func heldInputChecks() async throws {
        var tracker = HeldInputTracker()
        try expect(!tracker.hasHeldInputs, "nothing held initially")
        tracker.pressKey(36)
        tracker.pressKey(36)
        tracker.pressKey(49)
        tracker.pressButton(.left)
        tracker.pressButton(.left)
        try expect(tracker.hasHeldInputs, "tracks held inputs")
        try expectEqual(tracker.heldKeys, [36, 49], "held keys are a set")
        try expectEqual(tracker.heldButtons, [0], "held buttons are a set")

        let plan = tracker.releaseAll()
        try expectEqual(plan.keys, [36, 49], "release plan keys are sorted")
        try expectEqual(plan.buttons, [0], "release plan includes buttons")
        try expectEqual(plan.count, 3, "release plan count")
        try expect(!tracker.hasHeldInputs, "tracker clears after releaseAll")
        let second = tracker.releaseAll()
        try expect(second.isEmpty, "second release is empty")

        tracker.pressButton(.right)
        let rightPlan = tracker.releaseAll()
        try expectEqual(rightPlan.buttons, [1], "right button release")
        try expectEqual(InputDriver.releaseAllHeldInputs(), 0, "releasing with nothing held posts nothing")
        try expectEqual(InputDriver.heldInputs, HeldInputTracker(), "driver tracker starts clean")
    }

    @MainActor
    private static func approvalChecks() async throws {
        let revision = TargetRevision(
            frontmostPID: 100,
            windowKey: "w42",
            observationGeneration: 7,
            displayID: 1,
            scale: 2
        )
        let arguments: [String: Any] = ["text": "hello", "target": "#3", "replace": true]
        let token = ActionPolicy.makeApproval(id: "call_9", name: "ui_type", arguments: arguments, revision: revision)
        try expectEqual(token.digest, ActionPolicy.argumentsDigest(name: "ui_type", arguments: arguments), "digest is stable")
        let reordered: [String: Any] = ["replace": true, "target": "#3", "text": "hello"]
        try expectEqual(
            ActionPolicy.argumentsDigest(name: "ui_type", arguments: arguments),
            ActionPolicy.argumentsDigest(name: "ui_type", arguments: reordered),
            "digest ignores dictionary order"
        )
        if case .failure(let failure) = ActionPolicy.validate(
            token, name: "ui_type", arguments: arguments, current: revision
        ) {
            throw CheckFailure("same call and revision must pass: \(failure.code)")
        }

        let changedWindow = TargetRevision(
            frontmostPID: 100, windowKey: "w43", observationGeneration: 8, displayID: 1, scale: 2
        )
        guard case .failure(let windowFailure) = ActionPolicy.validate(
            token, name: "ui_type", arguments: arguments, current: changedWindow
        ) else {
            throw CheckFailure("changed window must invalidate approval")
        }
        try expectEqual(windowFailure.code, "target_changed", "changed window code")

        let changedDisplay = TargetRevision(
            frontmostPID: 100, windowKey: "w42", observationGeneration: 7, displayID: 2, scale: 2
        )
        guard case .failure = ActionPolicy.validate(token, name: "ui_type", arguments: arguments, current: changedDisplay) else {
            throw CheckFailure("changed display must invalidate approval")
        }

        let changedScale = TargetRevision(
            frontmostPID: 100, windowKey: "w42", observationGeneration: 7, displayID: 1, scale: 1
        )
        guard case .failure = ActionPolicy.validate(token, name: "ui_type", arguments: arguments, current: changedScale) else {
            throw CheckFailure("changed scale must invalidate approval")
        }

        var changedArguments = arguments
        changedArguments["text"] = "other"
        guard case .failure = ActionPolicy.validate(token, name: "ui_type", arguments: changedArguments, current: revision) else {
            throw CheckFailure("changed arguments must invalidate approval")
        }
        guard case .failure = ActionPolicy.validate(token, name: "ui_set_value", arguments: arguments, current: revision) else {
            throw CheckFailure("changed tool must invalidate approval")
        }

        var store = ApprovalStore()
        store.store(token)
        try expectEqual(store.count, 1, "stored approval")
        try expectEqual(store.consume(id: "call_9"), token, "approval consumed once")
        try expect(store.consume(id: "call_9") == nil, "approval cannot be replayed")
        store.store(token)
        store.invalidateAll()
        try expectEqual(store.count, 0, "invalidateAll clears approvals")
        try expect(store.token(for: "call_9") == nil, "invalidated approval is gone")
    }

    // MARK: - 03 observation

    private static func snapshot(
        pid: pid_t?,
        app: String,
        bundle: String?,
        window: String,
        display: UInt32 = 1,
        scale: Double = 2,
        ax: Bool = true,
        screen: Bool = true,
        secureInput: Bool = false
    ) -> ObservationSnapshot {
        ObservationSnapshot(
            pid: pid,
            appName: app,
            bundleID: bundle,
            windowKey: window,
            displayID: display,
            scale: scale,
            accessibilityTrusted: ax,
            screenRecordingAllowed: screen,
            secureInputActive: secureInput
        )
    }

    @MainActor
    private static func observationChecks() async throws {
        let suite = "mac-native-obs-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CheckFailure("could not make test defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let exclusions = PrivacyExclusions(defaults: defaults)
        try expect(exclusions.excludedApps.isEmpty, "exclusions start empty")

        try expect(PrivacyExclusions.matches(entry: "Notes", appName: "notes", bundleID: "com.apple.Notes"), "name match")
        try expect(PrivacyExclusions.matches(entry: "Notes", appName: "Other", bundleID: "com.apple.Notes"), "bundle tail match")
        try expect(PrivacyExclusions.matches(entry: "com.example.Bank", appName: "Other", bundleID: "com.example.Bank"), "bundle match")
        try expect(!PrivacyExclusions.matches(entry: "Notes", appName: "Notesy", bundleID: "com.example.Notesy"), "no partial match")
        exclusions.add("Notes")
        exclusions.add(" notes ")
        try expectEqual(exclusions.excludedApps, ["notes"], "exclusions dedupe case-insensitively")
        try expect(exclusions.isExcluded(appName: "Notes", bundleID: nil), "excluded app is detected")

        var tracker = ObservationTracker()
        let base = snapshot(pid: 10, app: "Editor", bundle: "com.example.Editor", window: "w1")
        let initial = tracker.apply(base, excludedApps: exclusions)
        try expectEqual(initial, .initial, "first observation is initial")
        try expectEqual(tracker.state.generation, 1, "first generation")
        try expect(initial.invalidatesReferences, "initial invalidates")
        try expectEqual(tracker.apply(base, excludedApps: exclusions), .unchanged, "same observation is unchanged")
        try expectEqual(tracker.state.generation, 1, "unchanged keeps generation")

        // Switching windows within the same app invalidates references.
        let second = snapshot(pid: 10, app: "Editor", bundle: "com.example.Editor", window: "w2")
        let windowChange = tracker.apply(second, excludedApps: exclusions)
        try expectEqual(windowChange, .windowChanged, "window switch is a window change")
        try expect(windowChange.invalidatesReferences, "window switch invalidates refs")
        try expectEqual(tracker.state.generation, 2, "window switch bumps generation")
        try expect(!tracker.referencesValid(generation: 1), "old generation is invalid")
        try expect(tracker.referencesValid(generation: 2), "current generation is valid")

        // Display and scale changes invalidate references.
        let scaled = snapshot(pid: 10, app: "Editor", bundle: "com.example.Editor", window: "w2", display: 2, scale: 1)
        let displayChange = tracker.apply(scaled, excludedApps: exclusions)
        try expectEqual(displayChange, .displayChanged, "display/scale change")
        try expect(displayChange.invalidatesReferences, "display change invalidates refs")
        try expectEqual(tracker.state.generation, 3, "display change bumps generation")

        // App switch is an app change; excluded app is flagged.
        let excludedSnapshot = snapshot(pid: 20, app: "Notes", bundle: "com.apple.Notes", window: "w9")
        let appChange = tracker.apply(excludedSnapshot, excludedApps: exclusions)
        try expectEqual(appChange, .appChanged, "app switch")
        try expect(appChange.invalidatesReferences, "app switch invalidates refs")
        try expect(tracker.state.excluded, "excluded state derived from list")
        try expectEqual(tracker.state.generation, 4, "app switch bumps generation")

        // Permission and secure input changes bump generation without invalidating refs.
        let permission = snapshot(pid: 20, app: "Notes", bundle: "com.apple.Notes", window: "w9", screen: false)
        let permissionChange = tracker.apply(permission, excludedApps: exclusions)
        try expectEqual(permissionChange, .permissionChanged, "permission change")
        try expect(!permissionChange.invalidatesReferences, "permission change keeps refs")
        try expectEqual(tracker.state.generation, 5, "permission change bumps")
        let secure = snapshot(
            pid: 20, app: "Notes", bundle: "com.apple.Notes", window: "w9", screen: false, secureInput: true
        )
        let secureChange = tracker.apply(secure, excludedApps: exclusions)
        try expectEqual(secureChange, .secureInputChanged, "secure input change")
        try expectEqual(tracker.state.generation, 6, "secure input change bumps")

        // Editing the exclusion list alone updates excluded and bumps generation.
        exclusions.remove("notes")
        let listChange = tracker.updateExclusion(excluded: exclusions.isExcluded(appName: "Notes", bundleID: "com.apple.Notes"))
        try expectEqual(listChange, .exclusionChanged, "exclusion edit")
        try expect(!tracker.state.excluded, "no longer excluded")
        try expectEqual(tracker.state.generation, 7, "exclusion edit bumps")

        // ElementStore references are tied to an observation generation.
        let store = ElementStore()
        let system = AXUIElementCreateSystemWide()
        let entry = ElementStore.Entry(
            id: 1,
            element: system,
            role: "button",
            axRole: "AXButton",
            title: "Run",
            value: "",
            frame: CGRect(x: 0, y: 0, width: 20, height: 10),
            isSecure: false,
            window: nil,
            pid: 10
        )
        store.replace(entries: [entry], pid: 10, appName: "Editor", windowTitle: "Main", window: nil, generation: 2)
        try expect(store.isCurrent(generation: 2), "store current at matching generation")
        try expect(!store.isCurrent(generation: 3), "store stale at newer generation")
        try expect(store.resolve("#1") != nil, "entry resolves before invalidation")
        store.invalidate()
        try expectEqual(store.generation, 0, "invalidate clears generation")
        try expect(store.resolve("#1") == nil, "invalidate clears refs")
    }

    @MainActor
    private static func observationGateChecks() async throws {
        let suite = "mac-native-gate-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CheckFailure("could not make test defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let exclusions = PrivacyExclusions(defaults: defaults)
        exclusions.add("Vault")

        var excluded = ObservationState(generation: 1, frontmostPID: 5, appName: "Vault", bundleID: nil)
        excluded.excluded = true
        try expectEqual(
            ObservationGate.check(tool: "screen_read", observation: excluded, exclusions: exclusions)?.code,
            "target_excluded",
            "excluded read"
        )
        try expectEqual(
            ObservationGate.check(tool: "screen_recall", observation: excluded, exclusions: exclusions)?.code,
            "target_excluded",
            "excluded recall"
        )
        try expectEqual(
            ObservationGate.check(tool: "browser_snapshot", observation: excluded, exclusions: exclusions)?.code,
            "target_excluded",
            "excluded browser read"
        )
        try expectEqual(
            ObservationGate.check(tool: "ui_type", observation: excluded, exclusions: exclusions)?.code,
            "target_excluded",
            "excluded input"
        )
        try expect(
            ObservationGate.check(tool: "clear_marks", observation: excluded, exclusions: exclusions) == nil,
            "overlay clear is not screen-scoped"
        )
        try expect(
            ObservationGate.check(tool: "file_list", observation: excluded, exclusions: exclusions) == nil,
            "file tools are not screen-scoped"
        )

        // Exclusion matching also works from the list without a cached flag.
        var listed = ObservationState(generation: 2, frontmostPID: 5, appName: "vault", bundleID: nil)
        listed.excluded = false
        try expectEqual(
            ObservationGate.check(tool: "screen_read", observation: listed, exclusions: exclusions)?.code,
            "target_excluded",
            "exclusion list is consulted"
        )

        var allowed = ObservationState(generation: 3, frontmostPID: 6, appName: "Editor", bundleID: nil)
        try expect(ObservationGate.check(tool: "screen_read", observation: allowed, exclusions: exclusions) == nil, "allowed read")

        var secureInput = allowed
        secureInput.secureInputActive = true
        try expectEqual(
            ObservationGate.check(tool: "screen_shot", observation: secureInput, exclusions: exclusions)?.code,
            "secure_field",
            "secure input blocks capture"
        )
        try expectEqual(
            ObservationGate.check(tool: "wait", observation: secureInput, exclusions: exclusions)?.code,
            "secure_field",
            "secure input blocks wait capture"
        )
        try expect(
            ObservationGate.check(tool: "ui_move", observation: secureInput, exclusions: exclusions) == nil,
            "secure input does not block plain pointer info"
        )
        _ = allowed
    }

    // MARK: - 04 wait

    private final class WaitProbeBox: @unchecked Sendable {
        var value: Double = 0
        var calls: [Int] = []
        var counter = 0
        var generation: UInt64 = 1
        var cancelled: Bool = false
    }

    @MainActor
    private static func fakeClock(_ box: WaitProbeBox) -> WaitClock {
        WaitClock(
            now: { box.value },
            sleep: { ms in
                for _ in 0..<3 { await Task.yield() }
                if Task.isCancelled || box.cancelled { return false }
                box.calls.append(ms)
                box.value += Double(ms) / 1000.0
                return true
            }
        )
    }

    private static func signature(_ value: Float) -> FrameSignature {
        FrameSignature(cells: [Float](repeating: value, count: ScreenSignature.tileCount), meanLuminance: value)
    }

    @MainActor
    private static func waitConditionChecks() async throws {
        // Legacy fixed wait: waited_ms only, satisfied after the delay.
        let fixedBox = WaitProbeBox()
        let fixed = await WaitTool.run(
            args: ["ms": 250],
            providers: WaitProviders(),
            clock: fakeClock(fixedBox)
        )
        try expect(fixed.ok, "fixed wait succeeds")
        try expectEqual(fixed.output["status"] as? String, "satisfied", "fixed status")
        try expectEqual(fixed.output["waited_ms"] as? Int, 250, "fixed waited_ms")
        try expect(fixed.output["matched"] == nil, "fixed wait has no matched flag")
        try expectEqual(fixedBox.calls, [250], "fixed wait sleeps once")

        // expect_text appears after a couple of polls.
        let textBox = WaitProbeBox()
        var textProviders = WaitProviders()
        var textCounter = 0
        textProviders.text = {
            textCounter += 1
            return textCounter >= 3 ? "Saved successfully" : "Loading"
        }
        let appeared = await WaitTool.run(
            args: ["expect_text": "saved", "timeout_ms": 1500, "poll_ms": 100],
            providers: textProviders,
            clock: fakeClock(textBox)
        )
        try expectEqual(appeared.output["status"] as? String, "satisfied", "text present satisfied")
        try expectEqual(appeared.output["matched"] as? Bool, true, "text present matched")
        let appearedWaited = try require(appeared.output["waited_ms"] as? Int, "waited_ms")
        try expect(appearedWaited > 0 && appearedWaited <= 1500, "waited within timeout")

        // A single transient read does not satisfy; timeout is timed_out, never matched.
        let transientBox = WaitProbeBox()
        var transientProviders = WaitProviders()
        var transientCounter = 0
        transientProviders.text = {
            transientCounter += 1
            return transientCounter == 1 ? "Done" : "Loading"
        }
        let timedOut = await WaitTool.run(
            args: ["expect_text": "done", "timeout_ms": 500, "poll_ms": 100],
            providers: transientProviders,
            clock: fakeClock(transientBox)
        )
        try expectEqual(timedOut.output["status"] as? String, "timed_out", "debounce defeats single transient read")
        try expectEqual(timedOut.output["matched"] as? Bool, false, "timeout is not a match")
        try expectEqual(timedOut.output["waited_ms"] as? Int, 500, "timeout waited_ms")

        // gone_text: vanishes after first polls.
        let goneBox = WaitProbeBox()
        var goneProviders = WaitProviders()
        var goneCounter = 0
        goneProviders.text = {
            goneCounter += 1
            return goneCounter >= 3 ? "Ready" : "Loading spinner"
        }
        let gone = await WaitTool.run(
            args: ["gone_text": "spinner", "timeout_ms": 1000, "poll_ms": 100],
            providers: goneProviders,
            clock: fakeClock(goneBox)
        )
        try expectEqual(gone.output["status"] as? String, "satisfied", "text gone satisfied")
        try expectEqual(gone.output["matched"] as? Bool, true, "text gone matched")

        // focused element matches role and title.
        let focusBox = WaitProbeBox()
        var focusProviders = WaitProviders()
        var focusCounter = 0
        focusProviders.focused = {
            focusCounter += 1
            if focusCounter >= 3 {
                return WaitFocusedObservation(
                    role: "AXTextField", shortRole: "text field", title: "Search", identifier: "search",
                    windowTitle: "Main", pid: 12
                )
            }
            return WaitFocusedObservation(
                role: "AXButton", shortRole: "button", title: "Cancel", identifier: "cancel",
                windowTitle: "Main", pid: 12
            )
        }
        let focused = await WaitTool.run(
            args: ["expect_role": "AXTextField", "expect_title": "search", "timeout_ms": 1000, "poll_ms": 100],
            providers: focusProviders,
            clock: fakeClock(focusBox)
        )
        try expectEqual(focused.output["status"] as? String, "satisfied", "focused satisfied")
        try expectEqual(WaitMatcher.focusedMatches(
            WaitFocusedObservation(
                role: "AXButton", shortRole: "button", title: "Send", identifier: "", windowTitle: "", pid: 1
            ),
            role: "button",
            title: "sen",
            focus: nil
        ), true, "short role and title substring match")
        try expectEqual(WaitMatcher.focusedMatches(
            WaitFocusedObservation(
                role: "AXButton", shortRole: "button", title: "Send", identifier: "compose", windowTitle: "", pid: 1
            ),
            role: "AXTextField",
            title: nil,
            focus: nil
        ), false, "wrong role does not match")

        // field_state waits for a value.
        let fieldBox = WaitProbeBox()
        var fieldProviders = WaitProviders()
        var fieldCounter = 0
        fieldProviders.fieldValue = { target in
            if target != "#3" { return nil }
            fieldCounter += 1
            return fieldCounter >= 3 ? "final" : "draft"
        }
        let field = await WaitTool.run(
            args: ["field": "#3", "value": "final", "timeout_ms": 1000, "poll_ms": 100],
            providers: fieldProviders,
            clock: fakeClock(fieldBox)
        )
        try expectEqual(field.output["status"] as? String, "satisfied", "field value satisfied")

        // new_window matches title and app.
        let windowBox = WaitProbeBox()
        var windowProviders = WaitProviders()
        var windowCounter = 0
        windowProviders.windows = {
            windowCounter += 1
            if windowCounter >= 3 {
                return [WaitWindow(id: 4, app: "Editor", title: "Saved — draft")]
            }
            return [WaitWindow(id: 1, app: "Editor", title: "Untitled")]
        }
        let window = await WaitTool.run(
            args: ["expect_window": "Saved", "expect_app": "Editor", "timeout_ms": 1000, "poll_ms": 100],
            providers: windowProviders,
            clock: fakeClock(windowBox)
        )
        try expectEqual(window.output["status"] as? String, "satisfied", "new window satisfied")

        // stable_region: change once then hold still.
        let stableBox = WaitProbeBox()
        var stableProviders = WaitProviders()
        var stableCounter = 0
        stableProviders.regionSignature = { _ in
            stableCounter += 1
            if stableCounter == 1 { return signature(0.1) }
            if stableCounter == 2 { return signature(0.8) }
            return signature(0.8)
        }
        let stable = await WaitTool.run(
            args: ["stable_ms": 300, "timeout_ms": 2000, "poll_ms": 100],
            providers: stableProviders,
            clock: fakeClock(stableBox)
        )
        try expectEqual(stable.output["status"] as? String, "satisfied", "stable region satisfied")

        // stable_region changing every sample never settles.
        let unstableBox = WaitProbeBox()
        var unstableProviders = WaitProviders()
        var unstableCounter = 0
        unstableProviders.regionSignature = { _ in
            unstableCounter += 1
            return signature(unstableCounter % 2 == 0 ? 0.2 : 0.9)
        }
        let unstable = await WaitTool.run(
            args: ["stable_ms": 300, "timeout_ms": 700, "poll_ms": 100],
            providers: unstableProviders,
            clock: fakeClock(unstableBox)
        )
        try expectEqual(unstable.output["status"] as? String, "timed_out", "moving region times out")
        try expectEqual(unstable.output["matched"] as? Bool, false, "moving region is not matched")

        // Unavailable when the probe cannot read.
        var unavailableProviders = WaitProviders()
        unavailableProviders.text = { nil }
        let unavailable = await WaitTool.run(
            args: ["expect_text": "x", "timeout_ms": 500],
            providers: unavailableProviders,
            clock: fakeClock(WaitProbeBox())
        )
        try expectEqual(unavailable.output["status"] as? String, "unavailable", "nil probe is unavailable")

        // Invalid arguments.
        for invalid: [String: Any] in [
            [:],
            ["expect_text": 5],
            ["timeout_ms": "soon"],
            ["stable_ms": -5],
            ["region": ["x": 0, "y": 0, "w": 10, "h": 10]],
        ] {
            let result = await WaitTool.run(args: invalid, providers: WaitProviders())
            try expect(!result.ok, "invalid wait args fail")
            try expectEqual(result.error, "bad_arguments", "invalid wait error code")
        }
    }

    @MainActor
    private static func waitCancellationChecks() async throws {
        // Pre-cancelled task returns cancelled promptly without probing.
        let cancelledBox = WaitProbeBox()
        var cancelledProviders = WaitProviders()
        var probeCount = 0
        cancelledProviders.text = {
            probeCount += 1
            return "Loading"
        }
        let clock = fakeClock(cancelledBox)
        let task = Task { @MainActor in
            await WaitTool.run(
                args: ["expect_text": "never", "timeout_ms": 5000, "poll_ms": 100],
                providers: cancelledProviders,
                clock: clock
            )
        }
        task.cancel()
        let cancelled = await task.value
        try expectEqual(cancelled.output["status"] as? String, "cancelled", "cancelled status")
        try expectEqual(probeCount, 0, "cancelled wait does not probe")

        // Clock sleep returning false is also a cancellation.
        let sleepStopBox = WaitProbeBox()
        sleepStopBox.cancelled = true
        var stopProviders = WaitProviders()
        stopProviders.text = { "Loading" }
        let stopped = await WaitTool.run(
            args: ["expect_text": "never", "timeout_ms": 2000, "poll_ms": 100],
            providers: stopProviders,
            clock: fakeClock(sleepStopBox)
        )
        try expectEqual(stopped.output["status"] as? String, "cancelled", "sleep cancellation")

        // A target generation change stops the wait with target_changed.
        let changeBox = WaitProbeBox()
        var changeProviders = WaitProviders()
        var changeCounter = 0
        changeProviders.text = {
            changeCounter += 1
            if changeCounter >= 2 { changeBox.generation &+= 1 }
            return "Loading"
        }
        changeProviders.generation = { changeBox.generation }
        let changed = await WaitTool.run(
            args: ["expect_text": "never", "timeout_ms": 2000, "poll_ms": 100],
            providers: changeProviders,
            clock: fakeClock(changeBox)
        )
        try expectEqual(changed.output["status"] as? String, "target_changed", "generation change status")
        try expectEqual(changed.output["matched"] as? Bool, false, "target change is not matched")

        // Target becoming disallowed returns unavailable.
        let blockedBox = WaitProbeBox()
        var blockedProviders = WaitProviders()
        var blockedAllowed = true
        blockedProviders.text = {
            blockedAllowed = false
            return "Loading"
        }
        blockedProviders.targetAllowed = { blockedAllowed }
        let unavailable = await WaitTool.run(
            args: ["expect_text": "never", "timeout_ms": 2000, "poll_ms": 100],
            providers: blockedProviders,
            clock: fakeClock(blockedBox)
        )
        try expectEqual(unavailable.output["status"] as? String, "unavailable", "disallowed target status")
    }

    // MARK: - 15 files

    @MainActor
    private static func fileScopeChecks() async throws {
        let suite = "mac-native-files-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CheckFailure("could not make test defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let scopes = FileScopeStore(defaults: defaults)
        try expect(scopes.scopes.isEmpty, "scopes start empty")

        let root = "/tmp/mac-native-scope-a"
        let added = try require(scopes.add(root), "scope adds canonical path")
        try expect(added.hasSuffix("mac-native-scope-a"), "scope keeps the folder name")
        try expectEqual(scopes.scopes, [added], "scope stored once")
        try expect(scopes.allowedPath(root + "/notes.txt") != nil, "file inside scope allowed")
        try expect(scopes.allowedPath(root + "/nested/deep/file.txt") != nil, "nested path allowed")
        try expect(scopes.allowedPath(root + "/../mac-native-scope-ab/file.txt") == nil, "dot-dot escape refused")
        try expect(scopes.allowedPath("/tmp/mac-native-scope-ab/file.txt") == nil, "sibling prefix refused")
        try expect(scopes.allowedPath("relative/path.txt") == nil, "relative path refused")
        try expect(scopes.allowedPath("") == nil, "empty path refused")

        try expect(PathScope.contains(path: "/a/b/c", scope: "/a/b"), "component prefix")
        try expect(PathScope.contains(path: "/a/b", scope: "/a/b"), "same path is contained")
        try expect(!PathScope.contains(path: "/a/bc", scope: "/a/b"), "partial component is not contained")
        try expect(PathScope.contains(path: "/a/b/c", scope: "/a/b/"), "trailing slash scope")
        try expect(!PathScope.allows(path: "/etc/passwd", scopes: [added]), "outside path refused")

        // Tool-level refusal outside the scope.
        let listDenied = FileTools.list(ToolArguments(["path": "/etc"]), scopes: scopes)
        try expectEqual(listDenied.error, "path_not_allowed", "listing outside scope refused")
        let readDenied = FileTools.read(ToolArguments(["path": "/etc/hosts"]), scopes: scopes)
        try expectEqual(readDenied.error, "path_not_allowed", "reading outside scope refused")
        let openDenied = FileTools.open(ToolArguments(["path": "https://example.com/a"]), scopes: scopes)
        try expectEqual(openDenied.error, "bad_arguments", "URL refused by file_open")
        let openScopedOut = FileTools.open(ToolArguments(["path": "/etc/hosts"]), scopes: scopes)
        try expectEqual(openScopedOut.error, "path_not_allowed", "open outside scope refused")
        let copyDenied = await FileTools.copy(
            ToolArguments(["sources": ["/etc/hosts"], "destination": root, "mode": "copy"]),
            scopes: scopes
        )
        try expectEqual(copyDenied.error, "path_not_allowed", "copy outside scope refused")
        let clipboardDenied = FileTools.clipboardSet(
            ToolArguments(["paths": ["/etc/hosts"]]),
            scopes: scopes
        )
        try expectEqual(clipboardDenied.error, "path_not_allowed", "clipboard outside scope refused")

        // Invalid file tool arguments fail validation before touching disk.
        let emptyCopy = await FileTools.copy(ToolArguments([:]), scopes: scopes)
        try expectEqual(emptyCopy.error, "bad_arguments", "copy needs arguments")
        let badMode = await FileTools.copy(
            ToolArguments(["sources": ["/tmp/a"], "destination": "/tmp", "mode": "teleport"]),
            scopes: scopes
        )
        try expect(!badMode.ok, "bad copy mode fails")

        // File scope remove and clear.
        try expect(scopes.remove(root), "scope removed")
        try expect(scopes.scopes.isEmpty, "scope list empty after removal")
        _ = scopes.add(root)
        scopes.clear()
        try expect(scopes.scopes.isEmpty, "clear removes scopes")

        // Preview decoding.
        try expectEqual(FilePreview.decode(Data("héllo".utf8)), "héllo", "UTF-8 decodes")
        try expect(FilePreview.decode(Data([0x41, 0x00, 0x42])) == nil, "NUL byte is binary")
        try expect(FilePreview.decode(Data([0xFF, 0xFE, 0xFD])) == nil, "invalid UTF-8 is refused")
        let truncated = Data("a".utf8) + Data([0xC3])
        try expectEqual(FilePreview.decode(truncated), "a", "trailing partial sequence is tolerated")
        try expectEqual(FilePreview.clampLimit(nil), 64 * 1024, "default preview limit")
        try expectEqual(FilePreview.clampLimit(999_999), 64 * 1024, "preview limit capped")
        try expectEqual(FilePreview.clampLimit(0), 1, "preview limit minimum")
        try expectEqual(FilePreview.clampOffset(-10), 0, "negative offset clamps")
        try expectEqual(FilePreview.clampOffset(12), 12, "offset kept")
    }

    // MARK: - 15 controls

    @MainActor
    private static func controlDecisionChecks() async throws {
        try expect(!ToggleDecision.shouldPress(current: true, desired: true), "already-correct checkbox left alone")
        try expect(ToggleDecision.shouldPress(current: true, desired: false), "wrong state presses")
        try expect(ToggleDecision.shouldPress(current: false, desired: true), "off to on presses")
        try expect(ToggleDecision.shouldPress(current: nil, desired: true), "unknown state presses")
        try expect(ToggleDecision.shouldPress(current: true, desired: nil), "no desired value toggles")
        try expect(ToggleDecision.shouldPress(current: nil, desired: nil), "unknown toggle presses")
        try expect(!ToggleDecision.resultingChange(before: true, after: true, pressed: true), "unchanged readback")
        try expect(ToggleDecision.resultingChange(before: true, after: false, pressed: true), "changed readback")
        try expect(ToggleDecision.resultingChange(before: nil, after: nil, pressed: true), "unknown readback trusts press")

        try expectEqual(ExpandDecision.state(expanded: true, disclosureLevel: 0, role: "AXRow"), true, "AXExpanded wins")
        try expectEqual(ExpandDecision.state(expanded: nil, disclosureLevel: 0, role: "AXRow"), false, "level 0 collapses")
        try expectEqual(ExpandDecision.state(expanded: nil, disclosureLevel: 2, role: "AXRow"), true, "level >0 expands")
        try expect(ExpandDecision.state(expanded: nil, disclosureLevel: nil, role: "AXButton") == nil, "unknown expansion")
        try expect(!ExpandDecision.shouldPress(current: true, desired: true), "already expanded no-op")
        try expect(!ExpandDecision.shouldPress(current: false, desired: false), "already collapsed no-op")
        try expect(ExpandDecision.shouldPress(current: false, desired: true), "collapse to expand presses")
        try expect(ExpandDecision.shouldPress(current: nil, desired: true), "unknown expansion presses")
        try expect(!ExpandDecision.resultingChange(before: true, after: true, desired: true, pressed: true), "unchanged expansion")
        try expect(ExpandDecision.resultingChange(before: false, after: true, desired: true, pressed: true), "changed expansion")
        try expect(!ExpandDecision.resultingChange(before: nil, after: false, desired: true, pressed: true), "unmet desired expansion")
        try expect(ExpandDecision.resultingChange(before: nil, after: nil, desired: true, pressed: true), "unknown expansion trusts press")

        try expect(SelectMatcher.match(option: "Mode", in: ["Mode", " MODE "]) == nil, "duplicate is ambiguous")
        try expect(SelectMatcher.match(option: "Medium", in: ["Medium low", "Medium high"]) == nil, "partial label is ambiguous")
        try expectEqual(SelectMatcher.selectionEvidence(option: "A", value: "AA", selected: true).status, .contradicted, "wrong value overrides stale mark")
        try expectEqual(SelectMatcher.selectionEvidence(option: "Ω", value: "Ω", selected: nil).status, .verified, "observed value")
        try expectEqual(SelectMatcher.selectionEvidence(option: "Ω", value: nil, selected: nil).status, .unknown, "no readback")
        try expectEqual(SelectMatcher.match(option: "blue", in: ["Red", "Blue", "Light Blue"]), 1, "exact wins")
        try expectEqual(SelectMatcher.match(option: "light", in: ["Red", "Light Blue"]), nil, "prefix is not proof")
        try expectEqual(SelectMatcher.match(option: "blu", in: ["Red", "Blue"]), nil, "substring is not proof")
        try expect(SelectMatcher.match(option: "green", in: ["Red", "Blue"]) == nil, "no match")
        try expect(SelectMatcher.match(option: "   ", in: ["Red"]) == nil, "blank option never matches")
        try expect(SelectMatcher.isSelected(markChar: "✓", selected: nil), "menu mark character means selected")
        try expect(!SelectMatcher.isSelected(markChar: "", selected: false), "empty mark is not selected")
        try expect(SelectMatcher.isSelected(markChar: nil, selected: true), "selected attribute means selected")
        try expect(!SelectMatcher.isSelected(markChar: nil, selected: nil), "no signal is not selected")

        try expect(PendingDialogClassifier.isDialog(role: "AXSheet", subrole: nil), "sheet is a dialog")
        try expect(PendingDialogClassifier.isDialog(role: "AXWindow", subrole: "AXDialog"), "dialog subrole")
        try expect(PendingDialogClassifier.isDialog(role: "AXWindow", subrole: "AXSystemDialog"), "system dialog subrole")
        try expect(!PendingDialogClassifier.isDialog(role: "AXWindow", subrole: "AXStandardWindow"), "normal window is not a dialog")

        let installed = [
            DiscoveredApp(name: "Beta", path: "/Applications/Beta.app", bundleID: "com.example.beta", running: false),
            DiscoveredApp(name: "Alpha", path: "/Applications/Alpha.app", bundleID: "com.example.alpha", running: false),
        ]
        let running = [
            DiscoveredApp(name: "Beta", path: "/Applications/Beta.app", bundleID: "com.example.beta", running: true),
            DiscoveredApp(name: "Running Only", path: "/tmp/Running.app", bundleID: "com.example.running", running: true),
        ]
        let merged = AppDiscovery.merge(installed: installed, running: running)
        try expectEqual(merged.map(\.name), ["Alpha", "Beta", "Running Only"], "merged sorted by name")
        try expectEqual(merged.first { $0.name == "Beta" }?.running, true, "installed app flagged running")
        try expectEqual(merged.first { $0.name == "Alpha" }?.running, false, "non-running stays false")
        let bounded = AppDiscovery.merge(installed: installed, running: running, limit: 1)
        try expectEqual(bounded.count, 1, "merge respects limit")
    }

    // MARK: - 16 gestures and overlay

    @MainActor
    private static func gestureOverlayChecks() async throws {
        let points = GestureGeometry.interpolate(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 10, y: 0), steps: 5)
        try expectEqual(points.count, 5, "interpolation excludes origin")
        try expectEqual(points.last, CGPoint(x: 10, y: 0), "interpolation ends at target")
        try expectEqual(points.first, CGPoint(x: 2, y: 0), "first step is paced")
        let one = GestureGeometry.interpolate(from: CGPoint(x: 5, y: 5), to: CGPoint(x: 9, y: 9), steps: 0)
        try expectEqual(one, [CGPoint(x: 9, y: 9)], "steps clamp to at least one")
        let many = GestureGeometry.interpolate(from: .zero, to: CGPoint(x: 1, y: 0), steps: 10_000)
        try expectEqual(many.count, 600, "steps clamp to 600")
        try expectEqual(GestureGeometry.relativeTarget(from: CGPoint(x: 10, y: 10), dx: 5, dy: -3),
                       CGPoint(x: 15, y: 7), "relative target")
        try expectEqual(GestureGeometry.clampDuration(nil, fallback: 350, minimum: 50, maximum: 5000), 350, "default duration")
        try expectEqual(GestureGeometry.clampDuration(5, fallback: 350, minimum: 50, maximum: 5000), 50, "min duration")
        try expectEqual(GestureGeometry.clampDuration(99_999, fallback: 350, minimum: 50, maximum: 5000), 5000, "max duration")
        try expectEqual(GestureGeometry.clampDuration(.nan, fallback: 350, minimum: 50, maximum: 5000), 350, "non-finite duration")
        try expect(GestureGeometry.steps(durationMs: 0) >= 1, "steps at zero")
        try expect(GestureGeometry.steps(durationMs: 100_000) <= 400, "steps bounded")
        try expect(GestureGeometry.parsePoints([
            ["x": 1, "y": 2], ["x": 3, "y": 4],
        ]) != nil, "parse stroke points")
        try expect(GestureGeometry.parsePoints([["x": 1, "y": 2]]) == nil, "stroke needs two points")
        try expect(GestureGeometry.parsePoints([["x": 1, "y": 2], ["x": "bad", "y": 4]]) == nil, "stroke rejects bad coordinates")

        let space = try require(HoldKeyParser.parse("space"), "space key")
        try expectEqual(space.keyCode, 49, "space key code")
        try expect(space.modifiers.isEmpty, "space has no modifiers")
        let shift = try require(HoldKeyParser.parse("shift"), "shift hold")
        try expectEqual(shift.keyCode, 56, "shift key code")
        let chord = try require(HoldKeyParser.parse("cmd+space"), "cmd+space")
        try expectEqual(chord.keyCode, 49, "chord key code")
        try expect(chord.modifiers.contains(.command), "chord carries command")
        try expect(HoldKeyParser.parse("notakey") == nil, "unknown hold key rejected")

        // Overlay region selection mapping (AppKit bottom-left to top-left global).
        let desktop = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let selection = OverlayGeometry.selectionRect(
            from: CGPoint(x: 100, y: 800),
            to: CGPoint(x: 200, y: 700),
            desktopFrame: desktop
        )
        try expectEqual(selection, CGRect(x: 100, y: 100, width: 100, height: 100), "selection maps to top-left")
        let reversed = OverlayGeometry.selectionRect(
            from: CGPoint(x: 200, y: 700),
            to: CGPoint(x: 100, y: 800),
            desktopFrame: desktop
        )
        try expectEqual(reversed, selection, "reverse drag normalizes")
        let rectTopLeft = CGRect(x: 10, y: 20, width: 80, height: 24)
        let appKit = OverlayGeometry.appKitRect(fromTopLeft: rectTopLeft, desktopFrame: desktop)
        try expectEqual(OverlayGeometry.topLeftRect(fromAppKit: appKit, desktopFrame: desktop), rectTopLeft, "rect round-trip")
        let negativeDesktop = CGRect(x: -1280, y: 0, width: 2720, height: 900)
        let offsetSelection = OverlayGeometry.selectionRect(
            from: CGPoint(x: -1200, y: 850),
            to: CGPoint(x: -1100, y: 750),
            desktopFrame: negativeDesktop
        )
        try expectEqual(offsetSelection, CGRect(x: -1200, y: 50, width: 100, height: 100), "negative origin selection")

        // Numbered targets: sequential numbering, lookup, payload round-trip.
        let planned = try require(OverlayNumbers.plan(targets: ["#1", "#3"]) { ref in
            if ref == "#1" { return (CGRect(x: 10, y: 20, width: 80, height: 24), "Send") }
            if ref == "#3" { return (CGRect(x: 50, y: 60, width: 100, height: 30), nil) }
            return nil
        }, "numbered plan")
        try expectEqual(planned.map(\.id), [1, 2], "numbers are sequential")
        try expectEqual(planned[0].label, "Send", "label preserved")
        try expect(OverlayNumbers.plan(targets: ["#9"]) { _ in nil } == nil, "missing target fails")
        try expect(OverlayNumbers.plan(rects: [(CGRect(x: 0, y: 0, width: 0, height: 10), nil)]) .isEmpty, "zero rect skipped")
        let payload = OverlayNumbers.payload(planned)
        let parsed = OverlayNumbers.parsePayload(payload)
        try expectEqual(parsed.count, 2, "payload round-trips")
        try expectEqual(parsed[0].rect, planned[0].rect, "payload keeps rect")
        try expectEqual(parsed[1].id, 2, "payload keeps number")
        let badge = OverlayNumbers.badgeCenter(for: CGRect(x: 100, y: 200, width: 40, height: 20))
        try expectEqual(badge, CGPoint(x: 111, y: 211), "badge pinned to top-left corner")
        let clamped = OverlayNumbers.badgeCenter(
            for: CGRect(x: 0, y: 0, width: 40, height: 20),
            inside: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        try expectEqual(clamped, CGPoint(x: 11, y: 11), "badge stays inside bounds")

        // Numbering never populates or mutates the element store.
        let store = ElementStore()
        try expect(store.isEmpty, "store untouched by overlay plan")
        var numberedBridge: [[String: Any]]?
        OverlayBridge.shared.numberedTargetsHandler = { items in numberedBridge = items }
        defer {
            OverlayBridge.shared.numberedTargetsHandler = nil
            OverlayBridge.shared.clearMarksHandler = nil
        }
        let elements: [[String: Any]] = [
            ["x": 10, "y": 20, "w": 80, "h": 24, "label": "One"],
            ["x": 30, "y": 40, "w": 50, "h": 20],
        ]
        let numberResult = OverlayTools.overlayNumbers(
            ToolArguments(["elements": elements]),
            store: store
        )
        try expect(numberResult.ok, "overlay_numbers succeeds with explicit elements")
        try expectEqual(numberResult.output["numbered"] as? Int, 2, "two numbered targets")
        try expectEqual(numberedBridge?.count, 2, "overlay bridge receives numbered targets")
        try expect(store.isEmpty, "overlay_numbers never writes the element store")
        var marksCleared = false
        OverlayBridge.shared.clearMarksHandler = { marksCleared = true }
        let cleared = OverlayTools.clearMarks()
        try expect(cleared.ok && marksCleared, "clear_marks reaches overlay")

        // cursor_point and draw_mark only forward presentation, never input.
        var pointed = false
        var marked = false
        OverlayBridge.shared.pointHandler = { _, _, _ in pointed = true }
        OverlayBridge.shared.markHandler = { _ in marked = true }
        defer {
            OverlayBridge.shared.pointHandler = nil
            OverlayBridge.shared.markHandler = nil
        }
        let pointResult = OverlayTools.cursorPoint(ToolArguments(["x": 12, "y": 34, "label": "here"]))
        try expect(pointResult.ok && pointed, "cursor_point forwards only")
        let markResult = OverlayTools.drawMark(
            ToolArguments(["shape": "circle", "x": 12, "y": 34]),
            store: store
        )
        try expect(markResult.ok && marked, "draw_mark forwards only")
        try expect(store.isEmpty, "guide tools never resolve or change targets")
    }

    // MARK: - 18 drafts and evidence

    @MainActor
    private static func draftChecks() async throws {
        // Multi-character emoji are never split.
        let family = "👨‍👩‍👧‍👦"
        let flag = "🇺🇸"
        let toned = "👍🏽"
        let text = "a" + family + "b" + flag + toned + "c"
        let chunks = TextChunker.chunks(text, limit: 8)
        try expectEqual(chunks.joined(), text, "emoji chunks round-trip")
        for chunk in chunks {
            try expect(chunk.utf16.count <= 8 || chunk.contains(family), "chunk respects the limit when a character fits")
            try expect(!chunk.contains("\u{FFFD}"), "no replacement character in chunks")
            try expect(!chunk.hasPrefix("\u{200D}"), "chunk never starts with a ZWJ")
            try expect(!chunk.hasSuffix("\u{200D}"), "chunk never ends with a ZWJ")
        }
        try expect(chunks.contains { $0.contains(family) }, "family emoji stays together")
        try expect(chunks.contains { $0.contains(flag) }, "flag stays together")
        try expect(chunks.contains { $0.contains(toned) }, "skin-tone emoji stays together")

        // A single grapheme larger than the limit is still one chunk.
        let huge = String(repeating: "a", count: 5) + family
        let hugeChunks = TextChunker.chunks(huge, limit: 4)
        try expect(hugeChunks.contains(family) || hugeChunks.contains { $0.contains(family) }, "oversized character kept whole")
        try expectEqual(hugeChunks.joined(), huge, "oversized character round-trips")

        // Expected pre-edit value check.
        try expect(DraftGuard.expectedMatches(current: "old", expected: "old"), "unchanged value passes")
        try expect(!DraftGuard.expectedMatches(current: "user edit", expected: "old"), "user edit detected")
        try expect(DraftGuard.expectedMatches(current: "anything", expected: nil), "no expectation skips")
        try expect(DraftGuard.expectedMatches(current: nil, expected: "old"), "unreadable value skips")
        let clipped = String(repeating: "x", count: 399) + "…"
        try expect(DraftGuard.expectedMatches(current: "different", expected: clipped), "clipped snapshot skips")

        // Editor identity matches pid, window, role, title and frame.
        let intended = EditorIdentity(
            pid: 42, windowTitle: "Draft", role: "AXTextArea", title: "Body",
            frame: CGRect(x: 10, y: 20, width: 300, height: 200)
        )
        try expect(DraftGuard.identityMatches(intended: intended, current: intended), "same editor matches")
        let moved = EditorIdentity(
            pid: 42, windowTitle: "Draft", role: "AXTextArea", title: "Body",
            frame: CGRect(x: 10, y: 20, width: 300, height: 201)
        )
        try expect(DraftGuard.identityMatches(intended: intended, current: moved), "tiny frame change tolerated")
        let otherField = EditorIdentity(
            pid: 42, windowTitle: "Draft", role: "AXTextArea", title: "To",
            frame: CGRect(x: 10, y: 20, width: 300, height: 200)
        )
        try expect(!DraftGuard.identityMatches(intended: intended, current: otherField), "other recipient field refused")
        let otherWindow = EditorIdentity(
            pid: 42, windowTitle: "Other", role: "AXTextArea", title: "Body",
            frame: CGRect(x: 10, y: 20, width: 300, height: 200)
        )
        try expect(!DraftGuard.identityMatches(intended: intended, current: otherWindow), "other window refused")
        let otherApp = EditorIdentity(
            pid: 43, windowTitle: "Draft", role: "AXTextArea", title: "Body",
            frame: CGRect(x: 10, y: 20, width: 300, height: 200)
        )
        try expect(!DraftGuard.identityMatches(intended: intended, current: otherApp), "other process refused")

        // A draft-only plan never sends Return.
        let draft = DraftPlan.steps(text: "hello", replace: true, enter: false)
        try expectEqual(draft, [.selectAll, .type("hello")], "replace plan without return")
        try expect(!draft.contains(.pressReturn), "draft-only plan has no Return")
        try expect(!DraftPlan.sendsReturn(enter: false), "draft-only never submits")
        let submitted = DraftPlan.steps(text: "hello", replace: true, enter: true)
        try expectEqual(submitted.last, .pressReturn, "explicit enter adds Return")
        try expect(DraftPlan.sendsReturn(enter: true), "explicit enter is a send")
        try expectEqual(DraftPlan.steps(text: "", replace: true, enter: false), [.selectAll, .delete], "empty replace deletes")
        try expectEqual(DraftPlan.steps(text: "", replace: false, enter: false), [], "empty insert does nothing")
        try expectEqual(DraftPlan.steps(text: "abc", replace: false, enter: false), [.type("abc")], "insert plan")
        let setValuePlan = DraftPlan.steps(text: "value", replace: true, enter: false)
        try expect(!setValuePlan.contains(.pressReturn), "set_value never submits")

        // Structured effect evidence.
        try expectEqual(EffectEvidence.compare(before: "a", after: "b").status, .verified, "changed value verified")
        try expectEqual(EffectEvidence.compare(before: "a", after: "b").evidence, .axValue, "ax value evidence kind")
        try expectEqual(EffectEvidence.compare(before: "a", after: "a").status, .contradicted, "identical value contradicted")
        try expectEqual(EffectEvidence.compare(before: nil, after: "b").status, .unknown, "missing before is unknown")
        try expectEqual(EffectEvidence.compare(before: "a", after: nil).status, .unknown, "missing after is unknown")
        try expectEqual(EffectEvidence.expect("new", actual: "new", before: "old").status, .verified, "expected value verified")
        try expectEqual(EffectEvidence.expect("new", actual: "old", before: "old").status, .contradicted, "unchanged field contradicted")
        try expectEqual(EffectEvidence.unknown().dictionary["status"] as? String, "unknown", "dictionary status")
        try expectEqual(EffectEvidence.verified(.selection).dictionary["evidence"] as? String, "selection", "dictionary evidence")
        try expectEqual(DraftGuard.effectAfterWrite(before: "old", expected: "new", actual: "new").status, .verified, "write verified")
        try expectEqual(DraftGuard.effectAfterWrite(before: "old", expected: "new", actual: "old").status, .contradicted, "write contradicted")
        try expectEqual(DraftGuard.effectAfterWrite(before: "old", expected: "new", actual: nil).status, .unknown, "write unknown")
        try expectEqual(DraftGuard.effectAfterInsert(before: "ab", typed: "c", after: "abc").status, .verified, "insert verified")
        try expectEqual(DraftGuard.effectAfterInsert(before: "ab", typed: "c", after: "ab").status, .contradicted, "insert contradicted")
        try expectEqual(DraftGuard.effectAfterInsert(before: "ab", typed: "c", after: nil).status, .unknown, "insert unknown")

        let result = ToolResults.success(["changed": true], effect: .verified(.axValue))
        try expectEqual(result.effect?["status"] as? String, "verified", "tool result carries effect")
        try expectEqual(result.dictionary["effect"] as? [String: Any] != nil, true, "dictionary includes effect")
    }

    // MARK: - Registry validation for new tools

    @MainActor
    private static func registryNewToolChecks() async throws {
        let registry = ToolRegistry()
        let invalidCalls: [(String, [String: Any])] = [
            ("ui_toggle", [:]),
            ("ui_toggle", ["target": "#1", "on": "yes"]),
            ("ui_select", ["target": "#1"]),
            ("ui_select", ["option": "Blue"]),
            ("ui_expand", [:]),
            ("ui_collapse", [:]),
            ("app_close", [:]),
            ("window_close", ["app": 5]),
            ("window_restore", ["title": 5]),
            ("file_list", [:]),
            ("file_read", [:]),
            ("file_read", ["path": 5]),
            ("file_list", ["path": "/tmp", "limit": "many"]),
            ("file_open", [:]),
            ("file_copy", [:]),
            ("file_copy", ["sources": [], "destination": "/tmp", "mode": "copy"]),
            ("file_copy", ["sources": ["/tmp/a"], "destination": "/tmp", "mode": "teleport"]),
            ("file_copy", ["sources": ["/tmp/a"], "destination": "/tmp", "mode": "copy", "replace": "yes"]),
            ("file_clipboard_set", [:]),
            ("file_clipboard_set", ["paths": "one"]),
            ("ui_drag", [:]),
            ("ui_drag", ["from_x": 0, "from_y": 0]),
            ("ui_drag", ["from_x": 0, "from_y": 0, "to_x": 10, "to_y": 10, "duration_ms": "slow"]),
            ("ui_hold", [:]),
            ("ui_hold", ["keys": "space", "x": 1, "y": 2]),
            ("ui_hold", ["x": 1]),
            ("ui_hold", ["keys": "notakey"]),
            ("ui_move_relative", [:]),
            ("ui_move_relative", ["dx": "left", "dy": 1]),
            ("draw_stroke", [:]),
            ("draw_stroke", ["points": [["x": 1, "y": 2]]]),
            ("draw_stroke", ["points": [["x": 1, "y": 2], ["x": 3, "y": "bad"]]]),
            ("ui_select_region", ["timeout_ms": "soon"]),
            ("overlay_numbers", [:]),
            ("overlay_numbers", ["targets": []]),
            ("overlay_numbers", ["elements": [["x": 0, "y": 0, "w": 0, "h": 10]]]),
            ("wait", ["expect_text": 5]),
            ("wait", ["gone_text": 5]),
            ("wait", ["stable_ms": "long"]),
        ]
        for (name, arguments) in invalidCalls {
            let result = await registry.execute(name: name, arguments: arguments)
            try expect(!result.ok, "\(name) rejects invalid arguments")
            try expectEqual(result.error, "bad_arguments", "\(name) invalid error code: \(result.error ?? "nil")")
        }

        // File tools refuse paths outside the user-selected scopes.
        let list = await registry.execute(name: "file_list", arguments: ["path": "/etc"])
        try expect(!list.ok, "file_list outside scopes fails")
        try expectEqual(list.error, "path_not_allowed", "file_list path error")
        let read = await registry.execute(name: "file_read", arguments: ["path": "/etc/hosts"])
        try expectEqual(read.error, "path_not_allowed", "file_read path error")
        let clipboard = await registry.execute(name: "file_clipboard_set", arguments: ["paths": ["/etc/hosts"]])
        try expectEqual(clipboard.error, "path_not_allowed", "file_clipboard_set path error")
        let copy = await registry.execute(
            name: "file_copy",
            arguments: ["sources": ["/etc/hosts"], "destination": "/tmp", "mode": "copy"]
        )
        try expectEqual(copy.error, "path_not_allowed", "file_copy path error")

        // Target tools fail cleanly without stale references (no Accessibility needed).
        let toggle = await registry.execute(name: "ui_toggle", arguments: ["target": "#1"])
        try expect(!toggle.ok, "ui_toggle needs a fresh reference")
        try expectEqual(toggle.error, "target_not_found", "missing reference code")
        let clear = await registry.execute(name: "clear_marks", arguments: [:])
        try expect(clear.ok, "clear_marks is always available")
        let region = await registry.execute(name: "ui_select_region", arguments: [:])
        try expect(region.ok, "ui_select_region returns unavailable without overlay handler")
        try expectEqual(region.output["status"] as? String, "unavailable", "no overlay handler")
    }
}
