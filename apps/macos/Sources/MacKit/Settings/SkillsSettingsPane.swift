import SwiftUI

/// Lists saved skills, records new ones and replays them through the engine.
///
/// Recording and replay stay in the coordinator and engine; this pane only
/// sends the user's explicit start, save, run, stop and cancel intents. A
/// missing parameter disables Run so nothing runs before every value is set.
@MainActor
struct SkillsSettingsPane: View {
    private let store: SkillStore
    @State private var skills: [Skill] = []
    @State private var skillName = ""
    @State private var errorKey: L10nKey?
    @State private var savedNotice = false
    @State private var previewSkill: Skill?
    @State private var selectedSkillID: UUID?
    @State private var parameterValues: [String: String] = [:]
    @State private var runStartFailed = false

    init(store: SkillStore = .shared) {
        self.store = store
    }

    var body: some View {
        @Bindable var l10n = L10n.shared
        let coordinator = AppCoordinator.shared

        Form {
            recordingSection(l10n)
            runSection(l10n, coordinator: coordinator)
            savedSkillsSection(l10n)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            reload()
        }
        .onChange(of: selectedSkillID) { _, _ in
            parameterValues = [:]
            runStartFailed = false
        }
        .onChange(of: coordinator.isSkillRunning) { _, _ in
            reload()
        }
        .sheet(item: $previewSkill) { skill in
            SkillPreviewSheet(skill: skill)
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

    // MARK: Run

    @ViewBuilder
    private func runSection(_ l10n: L10n, coordinator: AppCoordinator) -> some View {
        let selected = selectedSkill
        let placeholders = selected.map { SkillParameters.placeholders(in: $0) } ?? []
        let missing = selected.map { SkillParameters.missing(in: $0, values: parameterValues) } ?? []
        let canRun = selected != nil && missing.isEmpty && !coordinator.isSkillRunning

        Section {
            if skills.isEmpty {
                Text(l10n.t(.skillsEmpty))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker(l10n.t(.skillsRunChoose), selection: $selectedSkillID) {
                    ForEach(skills) { skill in
                        Text(skill.name).tag(Optional(skill.id))
                    }
                }
                .pickerStyle(.menu)
                .disabled(coordinator.isSkillRunning)

                if let selected {
                    if placeholders.isEmpty {
                        Text(l10n.t(.skillsRunNoParameters))
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                    } else {
                        ForEach(placeholders, id: \.self) { key in
                            TextField(
                                l10n.t(.skillsRunParameterPlaceholder, key),
                                text: binding(for: key)
                            )
                            .disabled(coordinator.isSkillRunning)
                        }
                        if !missing.isEmpty {
                            Text(l10n.t(.skillsRunMissing))
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Button(l10n.t(.skillsRunButton)) {
                            run(selected)
                        }
                        .disabled(!canRun)
                        if coordinator.isSkillRunning {
                            Button(l10n.t(.actionStop)) {
                                coordinator.interrupt()
                            }
                        }
                        Spacer()
                        if coordinator.isSkillRunning, let active = coordinator.activeSkillName {
                            Text(l10n.t(.skillsRunRunning, active))
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                        }
                    }

                    if runStartFailed {
                        Text(l10n.t(.skillsRunStartFailed))
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Palette.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let notice = coordinator.lastSkillNotice {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    if let key = SkillRunState.explanationKey(for: notice.code) {
                        Text(l10n.t(key))
                            .font(.callout)
                            .foregroundStyle(noticeTint(for: notice.code))
                    }
                    if !notice.message.isEmpty {
                        Text(notice.message)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text(l10n.t(.skillsRunSection))
        } footer: {
            Text(l10n.t(.skillsRunExplanation))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var selectedSkill: Skill? {
        guard let selectedSkillID else { return nil }
        return skills.first(where: { $0.id == selectedSkillID })
    }

    private func binding(for key: String) -> Binding<String> {
        Binding(
            get: { parameterValues[key] ?? "" },
            set: { newValue in
                parameterValues[key] = newValue
                runStartFailed = false
            }
        )
    }

    private func noticeTint(for code: String) -> Color {
        switch code {
        case "skill_blocked", "skill_declined", "skill_failed":
            return DesignTokens.Palette.danger
        default:
            return DesignTokens.Palette.secondaryLabel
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
                        Button(l10n.t(.skillsPreview)) {
                            previewSkill = skill
                        }
                        .controlSize(.small)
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
        if let selectedSkillID, skills.contains(where: { $0.id == selectedSkillID }) {
            // Keep the current choice.
        } else {
            selectedSkillID = skills.first?.id
        }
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

    private func run(_ skill: Skill) {
        let started = AppCoordinator.shared.invokeSkill(name: skill.name, parameters: parameterValues)
        runStartFailed = !started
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

/// Read-only preview of one saved skill's steps. Nothing here executes.
@MainActor
private struct SkillPreviewSheet: View {
    let skill: Skill
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var l10n = L10n.shared
        let steps = SkillParameters.preview(skill: skill)

        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text(l10n.t(.skillsPreviewTitle))
                        .font(.headline)
                    Text(skill.name)
                        .font(.subheadline)
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                Spacer()
                Button(l10n.t(.actionClose)) {
                    dismiss()
                }
            }
            Divider()
            if steps.isEmpty {
                Text(l10n.t(.skillsEmpty))
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                        ForEach(steps) { step in
                            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                                Text(l10n.t(.skillsStepNumber, step.number))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                                Text(step.label.isEmpty ? step.op : "\(step.label) — \(step.op)")
                                    .font(.body.weight(.medium))
                                ForEach(step.arguments, id: \.key) { argument in
                                    Text("\(argument.key) = \(argument.value)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                                        .textSelection(.enabled)
                                }
                                if let expect = step.expect, !expect.isEmpty {
                                    Text(l10n.t(.skillsStepExpect, expect))
                                        .font(.caption)
                                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                }
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(minWidth: 420, minHeight: 320)
    }
}
