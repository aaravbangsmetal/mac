import SwiftUI

/// Lists saved skills and records new ones through `AppCoordinator`.
///
/// Recording and replay stay in the coordinator and engine; this pane only
/// sends the user's explicit start, save and cancel intents.
@MainActor
struct SkillsSettingsPane: View {
    private let store: SkillStore
    @State private var skills: [Skill] = []
    @State private var skillName = ""
    @State private var errorKey: L10nKey?
    @State private var savedNotice = false

    init(store: SkillStore = .shared) {
        self.store = store
    }

    var body: some View {
        @Bindable var l10n = L10n.shared

        Form {
            recordingSection(l10n)
            savedSkillsSection(l10n)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            reload()
        }
    }

    // MARK: Recording

    @ViewBuilder
    private func recordingSection(_ l10n: L10n) -> some View {
        let coordinator = AppCoordinator.shared

        Section {
            if coordinator.isRecordingSkill {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Label(l10n.t(.skillsRecordingTitle), systemImage: "record.circle")
                        .foregroundStyle(DesignTokens.Palette.danger)
                    Spacer()
                    Text(l10n.t(.skillsRecordedSteps, coordinator.recordedStepCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                TextField(l10n.t(.skillsNameLabel), text: $skillName)
                    .disabled(savedNotice)
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button(l10n.t(.skillsSaveSkill)) {
                        saveSkill()
                    }
                    Button(l10n.t(.actionCancel)) {
                        cancelRecording()
                    }
                }
            } else {
                Button(l10n.t(.skillsStartRecording)) {
                    startRecording()
                }
            }
            if let errorKey {
                Text(l10n.t(errorKey))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if savedNotice {
                Label(l10n.t(.skillsSaved), systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            }
            Text(l10n.t(.skillsRecordExplanation))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text(l10n.t(.skillsRecordSection))
        }
    }

    // MARK: Saved skills

    @ViewBuilder
    private func savedSkillsSection(_ l10n: L10n) -> some View {
        Section {
            if skills.isEmpty {
                Text(l10n.t(.skillsEmpty))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(skills) { skill in
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            Text(skill.name)
                                .font(.body.weight(.medium))
                            if !skill.summary.isEmpty {
                                Text(skill.summary)
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(l10n.t(.skillsStepsCount, skill.steps.count))
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                            Text(l10n.t(.skillsUpdated, LocalizedFormat.date(skill.updatedAt)))
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                        }
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        Button(l10n.t(.actionDelete), role: .destructive) {
                            delete(skill)
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text(l10n.t(.skillsSavedSection))
        }
    }

    // MARK: Actions

    private func reload() {
        skills = store.list()
    }

    private func startRecording() {
        AppCoordinator.shared.beginSkillRecording()
        skillName = ""
        errorKey = nil
        savedNotice = false
    }

    private func cancelRecording() {
        AppCoordinator.shared.cancelSkillRecording()
        skillName = ""
        errorKey = nil
        savedNotice = false
    }

    private func saveSkill() {
        let trimmed = skillName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try AppCoordinator.shared.finishSkillRecording(named: trimmed)
            skillName = ""
            errorKey = nil
            savedNotice = true
            reload()
        } catch let error as SkillError {
            savedNotice = false
            errorKey = Self.key(for: error)
        } catch {
            savedNotice = false
            errorKey = .skillsErrorGeneric
        }
    }

    private func delete(_ skill: Skill) {
        do {
            try store.delete(id: skill.id)
            errorKey = nil
        } catch {
            errorKey = .skillsErrorDelete
        }
        reload()
    }

    private static func key(for error: SkillError) -> L10nKey {
        switch error {
        case .invalidName: .skillsErrorInvalidName
        case .tooManySteps: .skillsErrorTooManySteps
        case .emptySteps: .skillsErrorEmptySteps
        case .tooLarge: .skillsErrorTooLarge
        case .notFound: .skillsErrorNotFound
        case .ioFailed: .skillsErrorGeneric
        }
    }
}
