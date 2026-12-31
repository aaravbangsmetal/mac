import Foundation
import MacKit

enum MemoryChecks {
    @MainActor
    static func register() {
        check("memory.skillstore.lifecycle") { try await skillStoreLifecycle() }
        check("memory.skillstore.validation") { try await skillStoreValidation() }
        check("memory.skillstore.corrupt-and-collisions") { try await skillStoreCorruptAndCollisions() }
        check("memory.skillrecorder.projection") { try await skillRecorderProjection() }
        check("memory.skillrecorder.consent-and-cap") { try await skillRecorderConsentAndCap() }
        check("memory.skillrunner.run") { try await skillRunnerRun() }
        check("memory.skillrunner.failures") { try await skillRunnerFailures() }
        check("memory.tracestore.ring-and-exports") { try await traceStoreChecks() }
        check("memory.tooltrace.dispatch-and-result") { try await toolTraceChecks() }
        check("memory.tooltrace.consent") { try await toolTraceConsentChecks() }
        check("memory.timelinestore.ring") { try await timelineStoreChecks() }
        check("memory.notesstore.persistence-and-caps") { try await notesStoreChecks() }
        check("memory.mcp.jsonrpc-framing") { try await jsonRPCFramingChecks() }
        check("memory.mcp.child-environment") { try await mcpChildEnvironment() }
        check("memory.mcp.start-cancellation") { try await mcpStartCancellation() }
        check("memory.mcp.closed-stdin") { try await mcpClosedStdin() }
    }

    // MARK: - Temporary directories

    @MainActor
    private static func withTempDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-memory-checks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await body(url)
    }

    @MainActor
    private static func expectSkillError(
        _ expected: SkillError,
        _ body: () throws -> Void,
        _ message: String
    ) throws {
        do {
            try body()
            throw CheckFailure("\(message): expected \(expected), but nothing was thrown")
        } catch let error as SkillError {
            try expectEqual(error, expected, message)
        }
    }

    // MARK: - SkillStore

    @MainActor
    private static func skillStoreLifecycle() async throws {
        try await withTempDirectory { dir in
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let skillsDir = dir.appendingPathComponent("skills", isDirectory: true)
            let store = SkillStore(directory: skillsDir, clock: { now })
            let skill = Skill(
                id: UUID(),
                name: "Open Notes",
                summary: "Opens Notes",
                steps: [
                    SkillStep(op: "app_open", label: "Open Notes", arguments: ["name": "Notes"]),
                    SkillStep(
                        op: "ui_keys",
                        label: "Press keys cmd+n",
                        arguments: ["keys": "cmd+n"],
                        expect: "a new note is visible"
                    ),
                ],
                createdAt: now,
                uses: 0
            )
            let saved = try store.save(skill)
            try expectEqual(saved.name, "Open Notes", "saved name")
            try expectEqual(saved.id, skill.id, "id preserved")
            try expectEqual(saved.uses, 0, "uses start at zero")
            try expectEqual(saved.createdAt, now, "createdAt preserved")
            try expectEqual(saved.updatedAt, now, "updatedAt comes from clock")

            let expectedFile = skillsDir.appendingPathComponent("open-notes.json")
            try expect(FileManager.default.fileExists(atPath: expectedFile.path), "slug file exists")

            let loaded = try store.load(named: "open notes")
            try expectEqual(loaded, saved, "load is case-insensitive and round-trips dates")
            try expect(store.find(named: "OPEN NOTES") == saved, "find is case-insensitive")
            try expect(store.find(named: "missing") == nil, "missing find is nil")
            try expectEqual(store.list().count, 1, "list has one")

            // A later skill sorts first.
            now = now.addingTimeInterval(60)
            let second = try store.save(Skill(
                name: "Reply",
                summary: "",
                steps: [SkillStep(op: "ui_type", label: "Type text", arguments: ["text": "hello"])],
                createdAt: now
            ))
            try expectEqual(store.list().map(\.name), ["Reply", "Open Notes"], "list sorted by updatedAt desc")
            try expectEqual(
                store.load(named: "Reply").steps,
                [SkillStep(op: "ui_type", label: "Type text", arguments: ["text": "hello"])],
                "steps round-trip"
            )

            // Saving a skill with an existing name updates that record.
            now = now.addingTimeInterval(60)
            var changed = skill
            changed.summary = "Updated"
            let resaved = try store.save(changed)
            try expectEqual(resaved.id, saved.id, "same name keeps id")
            try expectEqual(resaved.createdAt, saved.createdAt, "same name keeps createdAt")
            try expectEqual(resaved.updatedAt, now, "resave bumps updatedAt")
            try expectEqual(store.list().count, 2, "no duplicate after resave")
            try expectEqual(store.list().first?.name ?? "", "Open Notes", "resaved sorts first")
            try expectEqual(store.list().first?.summary ?? "", "Updated", "summary updated")

            // recordUse increments uses and bumps updatedAt.
            now = now.addingTimeInterval(60)
            try store.recordUse(id: saved.id)
            let used = try store.load(named: "Open Notes")
            try expectEqual(used.uses, 1, "uses incremented")
            try expectEqual(used.updatedAt, now, "recordUse bumps updatedAt")
            try expect(store.list().first?.id == saved.id, "used skill sorts first")
            now = now.addingTimeInterval(60)
            try store.recordUse(id: saved.id)
            try expectEqual(try store.load(named: "Open Notes").uses, 2, "uses incremented twice")

            // Delete and missing-record errors.
            try store.delete(id: second.id)
            try expect(store.find(named: "Reply") == nil, "deleted skill is gone")
            try expectEqual(store.list().count, 1, "one skill left")
            try expectSkillError(.notFound, { try store.delete(id: UUID()) }, "delete unknown id")
            try expectSkillError(.notFound, { try store.recordUse(id: UUID()) }, "recordUse unknown id")
            try expectSkillError(.notFound, { _ = try store.load(named: "Nope") }, "load unknown name")

            store.clear()
            try expect(store.list().isEmpty, "clear empties store")
            try expect(!FileManager.default.fileExists(atPath: expectedFile.path), "clear removes json files")
            try expect(store.find(named: "Open Notes") == nil, "find after clear")
        }
    }

    @MainActor
    private static func skillStoreValidation() async throws {
        try await withTempDirectory { dir in
            let store = SkillStore(directory: dir.appendingPathComponent("skills", isDirectory: true))
            let step = SkillStep(op: "ui_click", label: "Click #1", arguments: ["target": "#1"])

            try expectSkillError(.invalidName, { _ = try store.save(Skill(name: "", steps: [step])) }, "empty name")
            try expectSkillError(.invalidName, { _ = try store.save(Skill(name: "   ", steps: [step])) }, "blank name")
            try expectSkillError(
                .invalidName,
                { _ = try store.save(Skill(name: String(repeating: "a", count: 49), steps: [step])) },
                "name too long"
            )
            try expectSkillError(.invalidName, { _ = try store.save(Skill(name: "Bad/Name", steps: [step])) }, "slash in name")
            try expectSkillError(.invalidName, { _ = try store.save(Skill(name: "Bad\\Name", steps: [step])) }, "backslash in name")
            try expectSkillError(.invalidName, { _ = try store.save(Skill(name: "bad!", steps: [step])) }, "symbol in name")
            try expectSkillError(.invalidName, { _ = try store.save(Skill(name: "bad.name", steps: [step])) }, "dot in name")
            try expectSkillError(.invalidName, { _ = try store.save(Skill(name: "..", steps: [step])) }, "dot dot name")
            try expectSkillError(.invalidName, { _ = try store.save(Skill(name: "../escape", steps: [step])) }, "path traversal save")
            try expectSkillError(.invalidName, { _ = try store.load(named: "../escape") }, "path traversal load")
            try expect(store.find(named: "../escape") == nil, "path traversal find is nil")

            try expectSkillError(.emptySteps, { _ = try store.save(Skill(name: "Empty", steps: [])) }, "empty steps")
            let many = (0..<41).map { SkillStep(op: "ui_click", label: "Click #\($0)", arguments: ["target": "#\($0)"]) }
            try expectSkillError(.tooManySteps, { _ = try store.save(Skill(name: "Many", steps: many)) }, "too many steps")

            // Exactly 40 steps and a 48-character name are accepted.
            let savedForty = try store.save(Skill(name: "Forty Steps", steps: Array(many.prefix(40))))
            try expectEqual(savedForty.steps.count, 40, "40 steps allowed")
            let longName = String(repeating: "a", count: 48)
            let savedLong = try store.save(Skill(name: longName, steps: [step]))
            try expectEqual(savedLong.name.count, 48, "48-character name allowed")

            // Size cap: an oversized summary is rejected.
            let big = String(repeating: "x", count: 33_000)
            try expectSkillError(.tooLarge, { _ = try store.save(Skill(name: "Big", summary: big, steps: [step])) }, "size cap")
            try expect(store.find(named: "Big") == nil, "rejected oversized skill not saved")

            // Names with allowed punctuation round-trip.
            let okName = "Daily_Report-2026 v2"
            let savedOk = try store.save(Skill(name: okName, steps: [step]))
            try expectEqual(try store.load(named: okName).id, savedOk.id, "allowed punctuation round-trips")

            // Nothing escaped the skills directory.
            let children = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            try expectEqual(Set(children), ["skills"], "only the skills directory was created")
            let files = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("skills").path)
            try expect(files.allSatisfy { $0.hasSuffix(".json") }, "only json files in skills directory")
            try expect(!files.contains { $0.contains("..") || $0.contains("/") }, "no traversal file names")
            try expectEqual(files.count, 3, "three valid skills saved")
        }
    }

    @MainActor
    private static func skillStoreCorruptAndCollisions() async throws {
        try await withTempDirectory { dir in
            let skillsDir = dir.appendingPathComponent("skills", isDirectory: true)
            let store = SkillStore(directory: skillsDir, clock: { Date(timeIntervalSince1970: 1_800_000_000) })
            let step = SkillStep(op: "ui_click", label: "Click #1", arguments: ["target": "#1"])

            // "A B" and "A-B" share a naive slug; both stay reachable.
            let spaced = try store.save(Skill(name: "A B", steps: [step]))
            let dashed = try store.save(Skill(name: "A-B", steps: [step]))
            try expect(spaced.id != dashed.id, "distinct skills for colliding slugs")
            try expectEqual(try store.load(named: "A B").id, spaced.id, "spaced skill loads")
            try expectEqual(try store.load(named: "A-B").id, dashed.id, "dashed skill loads")
            try expectEqual(store.list().count, 2, "both colliding skills listed")

            let spacedAgain = try store.save(spaced)
            try expectEqual(spacedAgain.id, spaced.id, "colliding slug resave keeps id")
            try expectEqual(try store.load(named: "A B").id, spaced.id, "spaced skill still loads after resave")
            try expectEqual(try store.load(named: "A-B").id, dashed.id, "dashed skill untouched")
            let jsonFiles = try FileManager.default.contentsOfDirectory(atPath: skillsDir.path).filter { $0.hasSuffix(".json") }
            try expectEqual(jsonFiles.count, 2, "two json files for colliding names")

            // Corrupt and non-file entries are skipped without crashing.
            try Data("{ not json".utf8).write(to: skillsDir.appendingPathComponent("broken.json"))
            try Data(#"{"id":"nope","name":"Bad"}"#.utf8).write(to: skillsDir.appendingPathComponent("partial.json"))
            try FileManager.default.createDirectory(
                at: skillsDir.appendingPathComponent("folder.json"),
                withIntermediateDirectories: false
            )
            try Data("irrelevant".utf8).write(to: skillsDir.appendingPathComponent("notes.txt"))
            try expectEqual(store.list().count, 2, "corrupt files skipped")
            let listedIDs = Set(store.list().map(\.id))
            try expectEqual(listedIDs, Set([spaced.id, dashed.id]), "valid skills still listed")
            try expectEqual(try store.load(named: "A B").steps, [step], "steps round-trip with corrupt files present")

            // A file that decodes but has an invalid name is skipped too.
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let invalid = Skill(name: "Bad/Name", steps: [step])
            let invalidData = try encoder.encode(invalid)
            try invalidData.write(to: skillsDir.appendingPathComponent("invalid.json"))
            try expectEqual(store.list().count, 2, "invalid-name file skipped")

            // Corrupt files do not break saving or deleting.
            let third = try store.save(Skill(name: "Third", steps: [step]))
            try expectEqual(store.list().count, 3, "save works alongside corrupt files")
            try store.delete(id: third.id)
            try expectEqual(store.list().count, 2, "delete works alongside corrupt files")
            store.clear()
            try expectEqual(store.list().count, 0, "clear empties store with corrupt files present")
            try expectEqual(
                try FileManager.default.contentsOfDirectory(atPath: skillsDir.path).filter { $0.hasSuffix(".json") }.count,
                0,
                "clear removes json files"
            )
            try expect(
                FileManager.default.fileExists(atPath: skillsDir.appendingPathComponent("notes.txt").path),
                "non-json file left alone"
            )
        }
    }

    // MARK: - SkillRecorder

    @MainActor
    private static func skillRecorderProjection() async throws {
        try await withTempDirectory { dir in
            let recorder = SkillRecorder()
            let session = recorder.beginRecording()
            let sensitive = "private-capture-fixture"
            let result = ToolResult(ok: true, output: ["text": sensitive, "image_base64": sensitive])

            for name in [
                "screen_read", "screen_shot", "clipboard_get", "clipboard_set", "shell_run",
                "ui_type", "ui_set_value", "ui_keys", "ui_click", "ui_press", "ui_focus",
                "open_url", "draw_text", "ui_move", "unknown_tool",
            ] {
                let request = ToolCallRequest(id: name, name: name, arguments: [
                    "target": "#1", "command": sensitive, "text": sensitive, "value": sensitive,
                    "url": "https://user:\(sensitive)@example.com", "keys": sensitive,
                ])
                try expect(
                    !recorder.recordCompletedTool(request, result: result, classification: .providerAllowed, session: session),
                    "tool excluded from recording"
                )
            }

            let calls = [
                ToolCallRequest(id: "open", name: "app_open", arguments: ["name": sensitive]),
                ToolCallRequest(id: "arrange", name: "window_arrange", arguments: [
                    "app": sensitive, "title": sensitive, "position": "LEFT", "text": sensitive,
                ]),
                ToolCallRequest(id: "focus", name: "window_focus", arguments: ["title": sensitive]),
                ToolCallRequest(id: "scroll", name: "ui_scroll", arguments: [
                    "direction": "DOWN", "amount": 200, "label": sensitive,
                ]),
            ]
            for request in calls {
                try expect(
                    recorder.recordCompletedTool(request, result: result, classification: .providerAllowed, session: session),
                    "completed call recorded"
                )
            }
            let malformed = ToolCallRequest(id: "bad", name: "ui_scroll", arguments: ["direction": "up", "amount": true])
            try expect(
                !recorder.recordCompletedTool(malformed, result: result, classification: .providerAllowed, session: session),
                "malformed argument rejected"
            )

            let steps = try require(recorder.finishRecording(session: session), "recorded draft")
            try expectEqual(steps, [
                SkillStep(op: "app_open", label: "Open app", arguments: ["name": "{{app_1}}"]),
                SkillStep(op: "window_arrange", label: "Arrange window left", arguments: [
                    "app": "{{app_2}}", "title": "{{window_2}}", "position": "left",
                ]),
                SkillStep(op: "window_focus", label: "Focus window", arguments: ["title": "{{window_3}}"]),
                SkillStep(op: "ui_scroll", label: "Scroll down", arguments: ["direction": "down", "amount": "100"]),
            ], "draft contains only structural arguments and generated parameters")

            let store = SkillStore(directory: dir)
            let saved = try store.save(Skill(name: "Layout", steps: steps))
            try expectEqual(try store.load(named: "Layout"), saved, "safe draft survives persistence")
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            let file = try require(files.first, "saved skill file")
            try expect(!(try String(contentsOf: file, encoding: .utf8)).contains(sensitive), "raw content absent from disk")
        }
    }

    @MainActor
    private static func skillRecorderConsentAndCap() async throws {
        let recorder = SkillRecorder()
        let request = ToolCallRequest(id: "scroll", name: "ui_scroll", arguments: ["direction": "up"])
        let success = ToolResult(ok: true)
        try expect(recorder.activeSession == nil, "recording starts disabled")
        try expect(
            !recorder.recordCompletedTool(request, result: success, classification: .providerAllowed, session: UUID()),
            "completion without user-enabled session is ignored"
        )

        let cancelled = recorder.beginRecording()
        try expect(
            recorder.recordCompletedTool(request, result: success, classification: .providerAllowed, session: cancelled),
            "step in the cancelled draft"
        )
        recorder.cancelRecording()
        let session = recorder.beginRecording()
        try expect(recorder.finishRecording(session: cancelled) == nil, "stale finish leaves current session active")
        try expect(
            !recorder.recordCompletedTool(request, result: success, classification: .providerAllowed, session: cancelled),
            "stale completion is ignored"
        )
        for classification in [SkillRecorder.Classification.providerConfirmed, .other] {
            try expect(
                !recorder.recordCompletedTool(request, result: success, classification: classification, session: session),
                "only provider calls allowed without confirmation can enter the draft"
            )
        }
        for failure in [ToolResult(ok: false), ToolResult(ok: true, error: "cancelled")] {
            try expect(
                !recorder.recordCompletedTool(request, result: failure, classification: .providerAllowed, session: session),
                "failed or inconsistent completion is ignored"
            )
        }
        try expectEqual(recorder.finishRecording(session: session), [], "all rejected completions leave no steps")

        for count in [SkillStore.maxSteps, SkillStore.maxSteps + 5] {
            let session = recorder.beginRecording()
            for index in 0..<count {
                let call = ToolCallRequest(id: "scroll-\(index)", name: request.name, arguments: request.arguments)
                let appended = recorder.recordCompletedTool(call, result: success, classification: .providerAllowed, session: session)
                try expectEqual(appended, index < SkillStore.maxSteps, "recording cap")
            }
            let draft = try require(recorder.finishRecording(session: session), "capped draft")
            try expectEqual(draft.count, SkillStore.maxSteps, "draft has at most 40 steps")
            let last = try require(draft.last, "last recorded step")
            try expectEqual(last.label, count > SkillStore.maxSteps ? "Scroll up (truncated)" : "Scroll up", "overflow marker")
            try expect(
                !recorder.recordCompletedTool(request, result: success, classification: .providerAllowed, session: session),
                "completion after finish is ignored"
            )
        }
    }

    // MARK: - SkillRunner

    @MainActor
    private static func skillRunnerRun() async throws {
        try await withTempDirectory { dir in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let store = SkillStore(directory: dir.appendingPathComponent("skills", isDirectory: true), clock: { now })
            let skill = Skill(name: "Send Note", steps: [
                SkillStep(op: "ui_click", label: "Click #1", arguments: ["target": "{{field}}"]),
                SkillStep(op: "ui_scroll", label: "Scroll", arguments: ["direction": "down", "amount": "{{amount}}", "x": "{{px}}"]),
                SkillStep(
                    op: "ui_type",
                    label: "Type",
                    arguments: ["target": "#2", "text": "Hi {{name}}, meet {{name}}", "replace": "true", "enter": "false"],
                    expect: "note is saved"
                ),
                SkillStep(op: "ui_click", label: "Click #3", arguments: ["target": "#3", "replace": "maybe"]),
            ])
            let saved = try store.save(skill)
            var executed: [(String, [String: Any])] = []
            var verified: [String] = []
            let runner = SkillRunner(store: store)
            let result = await runner.run(
                skill: saved,
                parameters: ["field": "#1", "amount": "2.5", "px": "40", "name": "Ada"],
                execute: { name, arguments in
                    executed.append((name, arguments))
                    return ToolResult(ok: true, output: [:])
                },
                verify: { expectation in
                    verified.append(expectation)
                    return true
                }
            )
            try expectEqual(
                result,
                SkillRunner.Result(completed: true, stepsRun: 4, failedStep: nil, message: "Completed 4 steps."),
                "run result"
            )
            try expectEqual(executed.map(\.0), ["ui_click", "ui_scroll", "ui_type", "ui_click"], "ops in order")
            try expectEqual(executed[0].1["target"] as? String ?? "", "#1", "placeholder in target")
            try expectEqual(executed[1].1["direction"] as? String ?? "", "down", "direction stays string")
            try expectEqual(executed[1].1["amount"] as? Double ?? -1, 2.5, "amount converted to Double")
            try expectEqual(executed[1].1["x"] as? Int ?? -1, 40, "x converted to Int")
            try expectEqual(executed[2].1["text"] as? String ?? "", "Hi Ada, meet Ada", "repeated placeholder substituted")
            try expectEqual(executed[2].1["replace"] as? Bool ?? false, true, "replace converted to Bool")
            try expectEqual(executed[2].1["enter"] as? Bool ?? true, false, "enter converted to Bool")
            try expectEqual(verified, ["note is saved"], "verify called with expect only")
            try expectEqual(try store.load(named: "Send Note").uses, 1, "successful run records a use")
            try expectEqual(executed[3].1["replace"] as? String ?? "", "maybe", "unknown boolean stays string")
        }
    }

    @MainActor
    private static func skillRunnerFailures() async throws {
        try await withTempDirectory { dir in
            let store = SkillStore(directory: dir.appendingPathComponent("skills", isDirectory: true))
            let runner = SkillRunner(store: store)
            let twoSteps = Skill(name: "Two", steps: [
                SkillStep(op: "ui_click", label: "Click", arguments: ["target": "#1"]),
                SkillStep(op: "ui_type", label: "Type", arguments: ["text": "{{missing}}"]),
            ])

            // Missing parameter fails before any step runs.
            var calls = 0
            let missing = await runner.run(skill: twoSteps, parameters: [:], execute: { _, _ in
                calls += 1
                return ToolResult(ok: true)
            })
            try expect(!missing.completed, "missing parameter fails")
            try expectEqual(calls, 0, "no step ran when a parameter is missing")
            try expectEqual(missing.stepsRun, 0, "stepsRun zero on missing parameter")
            try expect(missing.failedStep == nil, "no failed step for parameter error")
            try expect(missing.message.contains("invalidParameters"), "message names invalidParameters")
            try expect(missing.message.contains("missing"), "message names the missing parameter key")

            // A failing step stops the skill.
            var attempted: [String] = []
            let failed = await runner.run(skill: twoSteps, parameters: ["missing": "x"], execute: { name, _ in
                attempted.append(name)
                return name == "ui_click" ? ToolResult(ok: false, error: "declined_by_user") : ToolResult(ok: true)
            })
            try expect(!failed.completed, "execute failure fails the skill")
            try expectEqual(failed.failedStep, 0, "failed step index")
            try expectEqual(failed.stepsRun, 1, "one step attempted")
            try expectEqual(attempted, ["ui_click"], "second step not attempted")
            try expect(!failed.message.contains("declined_by_user"), "message carries no tool error details")
            try expect(store.find(named: "Two") == nil, "failed ad-hoc skill not recorded")

            // Failed expectation verification stops the skill.
            let expectSkill = Skill(name: "Expect", steps: [
                SkillStep(op: "ui_click", label: "Click", arguments: ["target": "#1"], expect: "a sheet appears"),
                SkillStep(op: "ui_keys", label: "Keys", arguments: ["keys": "escape"]),
            ])
            var verified: [String] = []
            var verifyCalls = 0
            let unverified = await runner.run(skill: expectSkill, parameters: [:], execute: { _, _ in
                verifyCalls += 1
                return ToolResult(ok: true)
            }, verify: { text in
                verified.append(text)
                return false
            })
            try expect(!unverified.completed, "failed verification fails the skill")
            try expectEqual(unverified.failedStep ?? -1, 0, "verification failed step")
            try expectEqual(unverified.stepsRun, 1, "verification counted step")
            try expectEqual(verifyCalls, 1, "second step not executed after failed verify")
            try expectEqual(verified, ["a sheet appears"], "verifier saw expectation")

            // More than 40 steps is refused before running anything.
            let tooMany = Skill(name: "Big", steps: (0..<41).map { _ in
                SkillStep(op: "ui_keys", label: "Keys", arguments: ["keys": "down"])
            })
            var bigCalls = 0
            let refused = await runner.run(skill: tooMany, parameters: [:], execute: { _, _ in
                bigCalls += 1
                return ToolResult(ok: true)
            })
            try expect(!refused.completed, "more than 40 steps refused")
            try expectEqual(bigCalls, 0, "too many steps runs nothing")
            try expectEqual(refused.stepsRun, 0, "too many steps stepsRun zero")

            // Empty skills are refused.
            let empty = await runner.run(skill: Skill(name: "Empty", steps: []), parameters: [:], execute: { _, _ in
                ToolResult(ok: true)
            })
            try expect(!empty.completed, "empty skill refused")

            // Non-numeric numeric args and unknown booleans stay strings.
            var captured: [String: Any] = [:]
            let odd = Skill(name: "Odd", steps: [SkillStep(
                op: "ui_scroll",
                label: "Scroll",
                arguments: ["direction": "up", "amount": "many", "x": "left", "replace": "maybe"]
            )])
            let oddResult = await runner.run(skill: odd, parameters: [:], execute: { _, arguments in
                captured = arguments
                return ToolResult(ok: true)
            })
            try expect(oddResult.completed, "odd args still run")
            try expectEqual(captured["amount"] as? String, "many", "non-numeric amount stays string")
            try expectEqual(captured["x"] as? String, "left", "non-numeric x stays string")
            try expectEqual(captured["replace"] as? String, "maybe", "unknown boolean stays string")
            try expectEqual(captured["direction"] as? String, "up", "string arg unchanged")
        }
    }

    // MARK: - TraceStore

    @MainActor
    private static func traceStoreChecks() async throws {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let trace = TraceStore(capacity: 5, clock: { now })
        for index in 0..<8 {
            now = Date(timeIntervalSince1970: 1_800_000_000 + Double(index * 10))
            let event = trace.append(
                kind: "step",
                name: "step_\(index)",
                durationMs: index == 7 ? 42 : nil,
                code: index == 5 ? "max_steps" : nil
            )
            try expectEqual(event.timestamp, now, "clock injection")
            try expectEqual(event.kind, "step", "kind recorded")
        }
        try expectEqual(trace.count, 5, "capacity eviction")
        let recent = trace.recent()
        try expectEqual(recent.map(\.name), ["step_3", "step_4", "step_5", "step_6", "step_7"], "oldest evicted, chronological recent")
        try expectEqual(recent.last?.durationMs, 42, "duration retained")
        try expectEqual(recent[2].code, "max_steps", "code retained")
        try expectEqual(trace.recent(limit: 2).map(\.name), ["step_6", "step_7"], "recent limit")
        try expect(trace.recent(limit: 0).isEmpty, "zero limit")
        try expectEqual(trace.recent(limit: 99).count, 5, "limit above count")

        // JSON export: metadata keys only, ISO8601 dates, round-trips.
        let json = try trace.exportJSON()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([TraceEvent].self, from: json)
        try expectEqual(decoded, trace.recent(limit: 5), "json round-trip")
        let raw = try JSONSerialization.jsonObject(with: json)
        guard let array = raw as? [[String: Any]] else {
            throw CheckFailure("trace json is not an array of objects")
        }
        let allowedKeys: Set<String> = ["id", "timestamp", "kind", "name", "durationMs", "code"]
        try expectEqual(array.count, 5, "json row count")
        for object in array {
            try expect(Set(object.keys).isSubset(of: allowedKeys), "trace json carries metadata keys only")
        }
        let jsonText = String(decoding: json, as: UTF8.self)
        try expect(
            !jsonText.contains("\"text\"") && !jsonText.contains("\"arguments\"")
                && !jsonText.contains("\"content\"") && !jsonText.contains("\"output\""),
            "trace json has no content fields"
        )

        // Markdown export: table of time, kind, name, ms, code.
        let markdown = trace.exportMarkdown()
        let lines = markdown.split(separator: "\n").map(String.init)
        try expectEqual(lines.first, "# Trace", "markdown title")
        try expect(markdown.contains("| Time | Kind | Name | Ms | Code |"), "markdown header")
        let rows = lines.filter { line in
            line.hasPrefix("| ") && !line.hasPrefix("| Time") && !line.hasPrefix("| ---")
        }
        try expectEqual(rows.count, 5, "markdown row count")
        try expect(markdown.contains("| 42 |"), "markdown duration cell")
        try expect(markdown.contains("max_steps"), "markdown code cell")
        try expect(markdown.contains("| step_7 |"), "markdown name cell")
        try expect(
            !markdown.contains("content") && !markdown.contains("arguments") && !markdown.contains("text"),
            "markdown has no content columns"
        )

        trace.clear()
        try expectEqual(trace.count, 0, "clear empties trace")
        let emptyMarkdown = trace.exportMarkdown()
        try expect(emptyMarkdown.contains("| Time | Kind | Name | Ms | Code |"), "empty markdown keeps header")
        try expect(
            !emptyMarkdown.split(separator: "\n").contains(where: { $0.hasPrefix("| ") && !$0.hasPrefix("| Time") && !$0.hasPrefix("| ---") }),
            "empty markdown has no rows"
        )
    }

    // MARK: - ToolTraceRecorder

    @MainActor
    private static func toolTraceChecks() async throws {
        var now = ContinuousClock.now
        let trace = TraceStore()
        let timeline = TimelineStore()
        let recorder = ToolTraceRecorder(trace: trace, timeline: timeline, now: { now })
        recorder.isEnabled = true

        let success = await recorder.record {
            now = now.advanced(by: .milliseconds(42))
            return ToolResult(ok: true, output: ["text": "fixture-output"], error: "fixture-unexpected-code")
        }
        let failure = await recorder.record {
            now = now.advanced(by: .milliseconds(3))
            return ToolResults.failure(ToolErrorCode.secureField, "fixture-message")
        }
        let unknown = await recorder.record {
            ToolResult(ok: false, error: "fixture-untrusted-code")
        }
        _ = await recorder.record { ToolResult(ok: false) }
        try expectEqual(success.output["text"] as? String, "fixture-output", "success payload preserved")
        try expectEqual(success.error, "fixture-unexpected-code", "success result passed through")
        try expectEqual(failure.output["message"] as? String, "fixture-message", "failure payload preserved")
        try expectEqual(unknown.error, "fixture-untrusted-code", "unknown result error passed through")

        let events = trace.recent()
        try expectEqual(events.map(\.kind), Array(repeating: ["tool.call", "tool.result"], count: 4).flatMap { $0 }, "dispatch and result order")
        try expectEqual(events.map(\.durationMs), [nil, 42, nil, 3, nil, 0, nil, 0], "monotonic durations on results")
        try expectEqual(events.map(\.code), [nil, nil, nil, ToolErrorCode.secureField, nil, ToolErrorCode.failed, nil, ToolErrorCode.failed], "only stable failure codes")
        let ids = events.enumerated().compactMap { index, event in index.isMultiple(of: 2) ? event.name : nil }
        try expect(ids.allSatisfy { UUID(uuidString: $0) != nil }, "local UUIDs")
        try expectEqual(Set(ids).count, 4, "each call gets a distinct ID")
        try expectEqual(events.enumerated().compactMap { index, event in index.isMultiple(of: 2) ? nil : event.name }, ids, "results share dispatch IDs")
        try expectEqual(timeline.recent().map(\.text), [
            "tool.call \(ids[0])", "tool.result \(ids[0]) 42 ms",
            "tool.call \(ids[1])", "tool.result \(ids[1]) 3 ms secure_field",
            "tool.call \(ids[2])", "tool.result \(ids[2]) 0 ms failed",
            "tool.call \(ids[3])", "tool.result \(ids[3]) 0 ms failed",
        ], "timeline contains the same structural metadata")
        let json = String(decoding: try trace.exportJSON(), as: UTF8.self)
        try expect(!json.contains("fixture-") && !trace.exportMarkdown().contains("fixture-"), "exports omit payloads and unknown codes")
    }

    @MainActor
    private static func toolTraceConsentChecks() async throws {
        let trace = TraceStore()
        let timeline = TimelineStore()
        var clockReads = 0
        let recorder = ToolTraceRecorder(trace: trace, timeline: timeline, now: {
            clockReads += 1
            return ContinuousClock.now
        })
        try expect(!recorder.isEnabled, "recording defaults off")

        let result = await recorder.record {
            recorder.isEnabled = true
            return ToolResult(ok: true)
        }
        try expect(result.ok, "tool still executes when recording is off")
        try expectEqual(clockReads, 0, "disabled dispatch skips timing")
        try expectEqual(trace.count, 0, "enabling mid-call does not write a trace result")
        try expectEqual(timeline.count, 0, "enabling mid-call does not write a timeline result")

        _ = await recorder.record {
            recorder.isEnabled = false
            recorder.isEnabled = true
            return ToolResult(ok: false, error: ToolErrorCode.failed)
        }
        try expectEqual(trace.count, 0, "revocation clears the trace and drops the in-flight result")
        try expectEqual(timeline.count, 0, "revocation clears the timeline and drops the in-flight result")

        _ = await recorder.record { ToolResult(ok: true) }
        try expectEqual(trace.recent().map(\.kind), ["tool.call", "tool.result"], "new opt-in records new calls")
        try expectEqual(timeline.count, 2, "new opt-in records new timeline entries")
    }

    // MARK: - TimelineStore

    @MainActor
    private static func timelineStoreChecks() async throws {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let timeline = TimelineStore(capacity: 3, clock: { now })
        try expectEqual(timeline.capacity, 3, "timeline capacity")
        let kinds: [TimelineKind] = [.utterance, .step, .answer, .notice, .utterance]
        for (index, kind) in kinds.enumerated() {
            now = Date(timeIntervalSince1970: 1_800_000_000 + Double(index))
            let entry = timeline.add(kind: kind, text: "entry \(index)")
            try expectEqual(entry.kind, kind, "kind stored")
            try expectEqual(entry.date, now, "date from clock")
        }
        try expectEqual(timeline.count, 3, "timeline ring eviction")
        try expectEqual(timeline.recent(limit: 10).map(\.text), ["entry 2", "entry 3", "entry 4"], "timeline order and eviction")
        try expectEqual(timeline.recent(limit: 10).map(\.kind), [.answer, .notice, .utterance], "timeline kinds")
        try expectEqual(timeline.recent(limit: 2).map(\.text), ["entry 3", "entry 4"], "recent limit")
        try expect(timeline.recent(limit: 0).isEmpty, "zero limit empty")
        try expectEqual(Set(timeline.recent(limit: 10).map(\.id)).count, 3, "entry ids unique")

        timeline.clear()
        try expectEqual(timeline.count, 0, "timeline clear")
        try expect(timeline.recent(limit: 10).isEmpty, "recent after clear")

        let defaults = TimelineStore()
        try expectEqual(defaults.capacity, 200, "default timeline capacity")
        // Kinds encode as expected strings for any future UI serialization.
        try expectEqual(TimelineKind.utterance.rawValue, "utterance", "kind raw value")
        try expectEqual(TimelineKind.step.rawValue, "step", "kind raw value")
        try expectEqual(TimelineKind.answer.rawValue, "answer", "kind raw value")
        try expectEqual(TimelineKind.notice.rawValue, "notice", "kind raw value")
    }

    // MARK: - NotesStore

    @MainActor
    private static func notesStoreChecks() async throws {
        try await withTempDirectory { dir in
            var now = Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(0.75)
            let notesDir = dir.appendingPathComponent("notes", isDirectory: true)
            let store = NotesStore(directory: notesDir, clock: { now })
            try expect(store.note(for: "Notes") == nil, "no note initially")
            try expect(store.all().isEmpty, "all empty initially")

            try store.setNote(app: "Notes", note: "Draft reply is open")
            try expectEqual(store.note(for: "notes"), "Draft reply is open", "case-insensitive app lookup")
            let fileURL = notesDir.appendingPathComponent("notes.json")
            try expect(FileManager.default.fileExists(atPath: fileURL.path), "notes.json written")
            try expect(!FileManager.default.fileExists(atPath: notesDir.appendingPathComponent("notes.json.tmp").path), "no temp file left")

            // A fresh instance reads the same file.
            let reopened = NotesStore(directory: notesDir)
            try expectEqual(reopened.note(for: "Notes"), "Draft reply is open", "persisted across instances")
            try expectEqual(reopened.all().count, 1, "all sees one note")

            now = now.addingTimeInterval(120)
            try store.setNote(app: "Safari", note: "Checkout tab")
            now = now.addingTimeInterval(60)
            try store.setNote(app: "NOTES", note: "Updated draft")
            try expectEqual(store.all().map(\.app), ["NOTES", "Safari"], "all sorted by updatedAt desc, case-insensitive replace")
            try expectEqual(store.note(for: "Notes"), "Updated draft", "note replaced")
            try expectEqual(reopened.note(for: "Notes"), "Updated draft", "replacement persisted")
            try expectEqual(store.all().count, 2, "replace did not add a duplicate")

            // Bounds: 500 character cap.
            let long = String(repeating: "a", count: 700)
            try store.setNote(app: "Long", note: long)
            let longNote = store.note(for: "Long") ?? ""
            try expectEqual(longNote.count, NotesStore.maxNoteLength, "note truncated to 500 chars")
            try expectEqual(longNote, String(repeating: "a", count: 500), "first 500 chars kept")

            // Obvious credentials are redacted (best effort).
            try store.setNote(app: "Mail", note: "login password: hunter2 and token=abc123")
            let redacted = store.note(for: "Mail") ?? ""
            try expect(!redacted.contains("hunter2") && !redacted.contains("abc123"), "credential-looking text removed")
            try expect(redacted.contains("[redacted]"), "redaction marker present")

            // A blank note removes the entry.
            try store.setNote(app: "Long", note: "   ")
            try expect(store.note(for: "Long") == nil, "blank note removes entry")

            // remove is case-insensitive.
            store.remove(app: "safari")
            try expect(store.note(for: "Safari") == nil, "remove is case-insensitive")
            try expectEqual(store.all().map(\.app), ["Mail", "NOTES"], "remaining notes sorted")
            let onDisk = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let stored = try decoder.decode([WorkingNote].self, from: onDisk)
            try expectEqual(Set(stored.map(\.app)), ["Mail", "NOTES"], "disk file holds the same notes")

            // Invalid app names throw.
            do {
                try store.setNote(app: "   ", note: "x")
                throw CheckFailure("blank app should throw")
            } catch let error as NotesError {
                try expectEqual(error, .invalidApp, "blank app error")
            }

            // At most 100 notes; the oldest updatedAt is evicted.
            now = Date(timeIntervalSince1970: 1_900_000_000)
            let bulk = NotesStore(directory: dir.appendingPathComponent("bulk", isDirectory: true), clock: { now })
            for index in 0..<105 {
                now = Date(timeIntervalSince1970: 1_900_000_000 + Double(index))
                try bulk.setNote(app: "App \(index)", note: "note \(index)")
            }
            let all = bulk.all()
            try expectEqual(all.count, NotesStore.maxNotes, "bounded at 100 notes")
            try expect(bulk.note(for: "App 0") == nil && bulk.note(for: "App 4") == nil, "oldest notes evicted")
            try expectEqual(bulk.note(for: "App 5"), "note 5", "first surviving note")
            try expectEqual(bulk.note(for: "App 104"), "note 104", "newest note kept")
            try expectEqual(all.first?.app, "App 104", "newest first")

            now = now.addingTimeInterval(10)
            try bulk.setNote(app: "App 5", note: "refreshed")
            try expectEqual(bulk.all().count, NotesStore.maxNotes, "update keeps count at cap")
            try expectEqual(bulk.all().first?.app, "App 5", "updated note moves to top")
            let reloadedBulk = NotesStore(directory: dir.appendingPathComponent("bulk", isDirectory: true))
            try expectEqual(reloadedBulk.all().count, NotesStore.maxNotes, "cap persisted")

            // A corrupt notes file reads as empty and is replaced on write.
            let corruptDir = dir.appendingPathComponent("corrupt", isDirectory: true)
            try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
            try Data("{ not json".utf8).write(to: corruptDir.appendingPathComponent("notes.json"))
            let corruptStore = NotesStore(directory: corruptDir)
            try expect(corruptStore.all().isEmpty, "corrupt notes file reads as empty")
            try corruptStore.setNote(app: "Notes", note: "fresh")
            try expectEqual(corruptStore.note(for: "Notes"), "fresh", "corrupt file overwritten on set")
        }
    }

    // MARK: - MCP stdio

    @MainActor
    private static func writeMCPFixture(_ script: String, at url: URL) throws {
        try ("#!/bin/sh\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    @MainActor
    private static func mcpChildEnvironment() async throws {
        try await withTempDirectory { dir in
            let command = "mcp-environment-fixture"
            let ambientToken = "MAC_MCP_FIXTURE_TOKEN_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            let ambientConfig = "MAC_MCP_FIXTURE_CONFIG_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            defer {
                unsetenv(ambientToken)
                unsetenv(ambientConfig)
            }
            try expectEqual(setenv(ambientToken, "fixture-token", 1), 0, "seed ambient token")
            try expectEqual(setenv(ambientConfig, "ambient", 1), 0, "seed ambient runtime configuration")

            try writeMCPFixture(
                """
                IFS= read -r line || exit 1
                if [ "${\(ambientToken)+present}" = present ] ||
                   [ "${\(ambientConfig)}" != explicit ] ||
                   [ "$PATH" != "$1" ] || [ "$HOME" != "$2" ] || [ "$TMPDIR" != "$3" ]; then
                    printf '%s\\n' '{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"unexpected fixture environment"}}'
                else
                    printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
                fi
                while IFS= read -r line; do :; done
                """,
                at: dir.appendingPathComponent(command)
            )

            let parent = ProcessInfo.processInfo.environment
            let client = MCPClient(
                command: command,
                arguments: [dir.path, parent["HOME"] ?? "", parent["TMPDIR"] ?? ""],
                environment: ["PATH": dir.path, ambientConfig: "explicit"]
            )
            try await client.start()
            let running = await client.isRunning
            await client.stop()
            try expect(running, "fixture initialized with the expected child environment")
        }
    }

    @MainActor
    private static func mcpStartCancellation() async throws {
        try await withTempDirectory { dir in
            let fixture = dir.appendingPathComponent("mcp-cancellation-fixture")
            let firstLaunch = dir.appendingPathComponent("first-launch")
            try writeMCPFixture(
                """
                IFS= read -r line || exit 1
                if [ -f "$1" ]; then
                    printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
                else
                    : > "$1"
                fi
                while IFS= read -r line; do :; done
                """,
                at: fixture
            )
            let client = MCPClient(command: fixture.path, arguments: [firstLaunch.path])
            let startup = Task { try await client.start() }
            defer { startup.cancel() }
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(2)
            while !FileManager.default.fileExists(atPath: firstLaunch.path), clock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try expect(FileManager.default.fileExists(atPath: firstLaunch.path), "fixture received initialize")
            startup.cancel()
            do {
                try await startup.value
                throw CheckFailure("cancelled MCP startup succeeded")
            } catch is CancellationError {
                let running = await client.isRunning
                try expect(!running, "cancelled startup left the client stopped")
            }
            try await client.start()
            let running = await client.isRunning
            await client.stop()
            try expect(running, "MCP client can start again after cancellation")
        }
    }

    @MainActor
    private static func mcpClosedStdin() async throws {
        try await withTempDirectory { dir in
            let fixture = dir.appendingPathComponent("mcp-closed-stdin-fixture")
            try writeMCPFixture(
                """
                IFS= read -r line || exit 1
                exec 0<&-
                printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
                exec /bin/sleep 10
                """,
                at: fixture
            )
            let client = MCPClient(command: fixture.path, arguments: [])
            do {
                try await client.start()
                await client.stop()
                throw CheckFailure("initialization succeeded with the server's stdin closed")
            } catch let error as MCPError {
                try expectEqual(error, .processFailed, "closed stdin is a transport failure")
            }
        }
    }

    // MARK: - MCP JSON-RPC framing

    @MainActor
    private static func jsonRPCFramingChecks() async throws {
        // Request framing.
        let requestData = JSONRPC.request(id: 7, method: "tools/list", params: ["cursor": "abc"])
        try expect(!requestData.contains(0x0A), "request is a single line")
        let requestObject = try JSONSerialization.jsonObject(with: requestData)
        guard let request = requestObject as? [String: Any] else {
            throw CheckFailure("request is not a JSON object")
        }
        try expectEqual(request["jsonrpc"] as? String, "2.0", "jsonrpc version")
        try expectEqual(request["id"] as? Int, 7, "request id")
        try expectEqual(request["method"] as? String, "tools/list", "request method")
        try expectEqual((request["params"] as? [String: Any])?["cursor"] as? String, "abc", "request params")

        let bareData = JSONRPC.request(id: 1, method: "initialize", params: nil)
        let bare = try JSONSerialization.jsonObject(with: bareData) as? [String: Any] ?? [:]
        try expect(bare["params"] == nil, "nil params omitted")
        try expectEqual(bare["id"] as? Int, 1, "bare id")

        // Notifications have no id.
        let noteData = JSONRPC.notification(method: "notifications/initialized")
        let note = try JSONSerialization.jsonObject(with: noteData) as? [String: Any] ?? [:]
        try expectEqual(note["method"] as? String, "notifications/initialized", "notification method")
        try expect(note["id"] == nil, "notification has no id")
        try expectEqual(note["jsonrpc"] as? String, "2.0", "notification version")

        // Response parsing: result with nested objects and arrays.
        let resultLine = Data(
            #"{"jsonrpc":"2.0","id":4,"result":{"tools":[{"name":"ping","description":"Ping","inputSchema":{"type":"object"}}]}}"#.utf8
        )
        guard case .result(let id, let value) = JSONRPC.parseResponse(resultLine) else {
            throw CheckFailure("result response did not parse")
        }
        try expectEqual(id, 4, "result id")
        let tools = value.objectValue?["tools"]?.arrayValue
        try expectEqual(tools?.count, 1, "result payload")
        try expectEqual(tools?.first?.objectValue?["name"]?.stringValue, "ping", "nested string value")
        try expectEqual(
            tools?.first?.objectValue?["inputSchema"]?.objectValue?["type"]?.stringValue,
            "object",
            "nested object value"
        )

        // Response parsing: error, including a null id.
        let errorLine = Data(#"{"jsonrpc":"2.0","id":5,"error":{"code":-32601,"message":"Method not found"}}"#.utf8)
        guard case .error(let errorID, let code, let message) = JSONRPC.parseResponse(errorLine) else {
            throw CheckFailure("error response did not parse")
        }
        try expectEqual(errorID, 5, "error id")
        try expectEqual(code, -32601, "error code")
        try expectEqual(message, "Method not found", "error message")

        let nullIDLine = Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#.utf8)
        guard case .error(let nullID, let parseCode, _) = JSONRPC.parseResponse(nullIDLine) else {
            throw CheckFailure("null-id error did not parse")
        }
        try expect(nullID == nil, "null error id")
        try expectEqual(parseCode, -32700, "parse error code")

        // Notifications and invalid lines.
        let notificationLine = Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8)
        guard case .notification(let method, let params) = JSONRPC.parseResponse(notificationLine) else {
            throw CheckFailure("notification did not parse")
        }
        try expectEqual(method, "notifications/tools/list_changed", "notification parse")
        try expectEqual(params, .null, "notification without params")

        try expectEqual(JSONRPC.parseResponse(Data("not json".utf8)), .invalid, "garbage is invalid")
        try expectEqual(JSONRPC.parseResponse(Data()), .invalid, "empty is invalid")
        try expectEqual(JSONRPC.parseResponse(Data(#"{"jsonrpc":"1.0","id":1,"result":{}}"#.utf8)), .invalid, "wrong version is invalid")
        try expectEqual(JSONRPC.parseResponse(Data(#"{"jsonrpc":"2.0","id":1}"#.utf8)), .invalid, "missing result is invalid")
        try expectEqual(JSONRPC.parseResponse(Data(#"{"jsonrpc":"2.0","bad":true}"#.utf8)), .invalid, "missing method and result is invalid")
        try expectEqual(
            JSONRPC.parseResponse(Data(#"{"jsonrpc":"2.0","id":9,"method":"sampling/createMessage"}"#.utf8)),
            .invalid,
            "server request is not handled"
        )

        // Trailing newline and surrounding whitespace are tolerated.
        let padded = Data(("  " + String(decoding: resultLine, as: UTF8.self) + "\r\n").utf8)
        guard case .result(let paddedID, _) = JSONRPC.parseResponse(padded) else {
            throw CheckFailure("padded line did not parse")
        }
        try expectEqual(paddedID, 4, "padded id")

        // The tools/call result shape maps to a text output.
        let callLine = Data(#"{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"pong"}],"isError":false}}"#.utf8)
        try expectEqual(
            JSONRPC.parseResponse(callLine),
            .result(id: 2, value: .object([
                "content": .array([.object(["type": .string("text"), "text": .string("pong")])]),
                "isError": .bool(false),
            ])),
            "content payload parse"
        )

        // MCPTool equality is structural for schemas.
        let schemaA: [String: Any] = ["type": "object", "properties": ["q": ["type": "string"]]]
        let schemaB: [String: Any] = ["properties": ["q": ["type": "string"]], "type": "object"]
        try expectEqual(
            MCPTool(name: "search", description: "Find", inputSchema: schemaA),
            MCPTool(name: "search", description: "Find", inputSchema: schemaB),
            "MCPTool equality ignores key order"
        )
        try expect(
            MCPTool(name: "a", description: "", inputSchema: [:]) != MCPTool(name: "b", description: "", inputSchema: [:]),
            "MCPTool name difference"
        )
    }
}
