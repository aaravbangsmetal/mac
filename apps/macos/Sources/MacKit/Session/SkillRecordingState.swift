import Foundation

/// Pure state machine for an explicit skill recording draft. The coordinator
/// mirrors these fields into observable properties so transitions can be
/// checked without windows, an engine or the filesystem.
public struct SkillRecordingState: Equatable, Sendable {
    public private(set) var session: UUID?
    public private(set) var recordedSteps: Int

    public var isRecording: Bool { session != nil }

    public init(session: UUID? = nil, recordedSteps: Int = 0) {
        self.session = session
        self.recordedSteps = recordedSteps
    }

    /// Starts a new draft, replacing any active one.
    @discardableResult
    public mutating func begin(session: UUID = UUID()) -> UUID {
        self.session = session
        recordedSteps = 0
        return session
    }

    public mutating func cancel() {
        session = nil
        recordedSteps = 0
    }

    /// Counts only steps the recorder actually appended.
    public mutating func noteStep(recorded: Bool) {
        if recorded {
            recordedSteps += 1
        }
    }

    /// Ends the active draft and returns the session it belonged to.
    public mutating func end() -> UUID? {
        let active = session
        session = nil
        recordedSteps = 0
        return active
    }

    /// Validates the draft fields and builds the skill to save. The name is
    /// trimmed before checking the store's name rules.
    @MainActor
    public static func makeSkill(name: String, summary: String = "", steps: [SkillStep]) throws -> Skill {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SkillStore.isValidName(trimmed) else {
            throw SkillError.invalidName
        }
        guard !steps.isEmpty else {
            throw SkillError.emptySteps
        }
        return Skill(name: trimmed, summary: summary, steps: steps)
    }
}
