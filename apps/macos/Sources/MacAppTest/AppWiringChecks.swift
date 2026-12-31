import Foundation
import MacKit

/// Pure checks for the coordinator's wiring helpers. They never create
/// windows, start the engine, touch files or request audio/Accessibility.
enum AppWiringChecks {
    @MainActor
    static func register() {
        check("app-wiring.skill-recording.state") {
            var state = SkillRecordingState()
            try expect(!state.isRecording, "idle before begin")
            try expect(state.session == nil, "no session before begin")
            try expectEqual(state.recordedSteps, 0, "zero steps before begin")

            let first = state.begin()
            try expect(state.isRecording, "recording after begin")
            try expectEqual(state.session, first, "session is stored")
            try expectEqual(state.recordedSteps, 0, "begins at zero")

            state.noteStep(recorded: true)
            state.noteStep(recorded: true)
            state.noteStep(recorded: false)
            try expectEqual(state.recordedSteps, 2, "only appended steps count")

            let second = state.begin()
            try expect(first != second, "each begin makes a new session")
            try expectEqual(state.session, second, "new session replaces old")
            try expectEqual(state.recordedSteps, 0, "restart resets the count")

            state.noteStep(recorded: true)
            state.cancel()
            try expect(!state.isRecording, "idle after cancel")
            try expect(state.session == nil, "cancel clears the session")
            try expectEqual(state.recordedSteps, 0, "cancel resets the count")

            let third = state.begin()
            state.noteStep(recorded: true)
            try expectEqual(state.end(), third, "end returns the active session")
            try expect(!state.isRecording, "idle after end")
            try expectEqual(state.recordedSteps, 0, "end resets the count")
            try expect(state.end() == nil, "ending while idle returns nil")
        }

        check("app-wiring.skill-recording.validation") {
            let step = SkillStep(
                op: "app_open",
                label: "Open app",
                arguments: ["name": "{{app_1}}"]
            )

            let valid = try SkillRecordingState.makeSkill(
                name: "  Morning Setup  ",
                summary: "opens apps",
                steps: [step]
            )
            try expectEqual(valid.name, "Morning Setup", "name is trimmed")
            try expectEqual(valid.summary, "opens apps", "summary is kept")
            try expectEqual(valid.steps, [step], "steps are kept")

            let trimmed = try SkillRecordingState.makeSkill(
                name: "\tDash_1 - ok\n",
                steps: [step]
            )
            try expectEqual(trimmed.name, "Dash_1 - ok", "letters digits dash underscore")

            try expectSkillError(.invalidName, {
                _ = try SkillRecordingState.makeSkill(name: "", steps: [step])
            }, "empty name")
            try expectSkillError(.invalidName, {
                _ = try SkillRecordingState.makeSkill(name: "   ", steps: [step])
            }, "blank name")
            try expectSkillError(.invalidName, {
                _ = try SkillRecordingState.makeSkill(name: "Bad/Name", steps: [step])
            }, "slash in name")
            try expectSkillError(.invalidName, {
                _ = try SkillRecordingState.makeSkill(name: "bad!", steps: [step])
            }, "symbol in name")
            try expectSkillError(.invalidName, {
                _ = try SkillRecordingState.makeSkill(
                    name: String(repeating: "a", count: SkillStore.maxNameLength + 1),
                    steps: [step]
                )
            }, "overlong name")
            try expectSkillError(.emptySteps, {
                _ = try SkillRecordingState.makeSkill(name: "Empty Draft", steps: [])
            }, "empty steps")
            try expectSkillError(.invalidName, {
                _ = try SkillRecordingState.makeSkill(name: "", steps: [])
            }, "invalid name wins over empty steps")
        }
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
}
