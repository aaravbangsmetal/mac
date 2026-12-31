import SwiftUI

/// Settings for local memory: opt-in screen recall, user-authored app notes
/// and opt-in task checkpoints. Each store is separate and only its own
/// preference controls capture, storage and retrieval.
@MainActor
struct MemorySettingsPane: View {
    private let notesStore: NotesStore
    private let checkpointStore: TaskCheckpointStore

    @State private var settings = ScreenMemorySettings()
    @State private var isLoaded = false
    @State private var isBusy = false
    @State private var errorKey: L10nKey?
    @State private var isConfirmingForget = false

    @State private var notes: [WorkingNote] = []
    @State private var noteSearch = ""
    @State private var noteApp = ""
    @State private var noteText = ""
    @State private var isEditingNote = false
    @State private var notesRetrieval = true
    @State private var notesExpiryDays = NotesStore.defaultExpiryDays
    @State private var notesErrorKey: L10nKey?

    @State private var checkpoints: [TaskCheckpoint] = []
    @State private var checkpointsEnabled = false
    @State private var checkpointsErrorKey: L10nKey?
    @State private var isConfirmingClearCheckpoints = false

    init(notesStore: NotesStore = .shared, checkpointStore: TaskCheckpointStore = .shared) {
        self.notesStore = notesStore
        self.checkpointStore = checkpointStore
    }

    var body: some View {
        @Bindable var l10n = L10n.shared

        Form {
            screenMemorySection(l10n)
            notesSection(l10n)
            checkpointsSection(l10n)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            await reload()
            reloadNotes()
            reloadCheckpoints()
        }
        .alert(l10n.t(.memoryForgetAlertTitle), isPresented: $isConfirmingForget) {
            Button(l10n.t(.memoryForgetConfirm), role: .destructive) {
                Task { await forgetAll() }
            }
            Button(l10n.t(.actionCancel), role: .cancel) {}
        } message: {
            Text(l10n.t(.memoryForgetAlertMessage))
        }
        .alert(l10n.t(.memoryCheckpointsClearTitle), isPresented: $isConfirmingClearCheckpoints) {
            Button(l10n.t(.actionDelete), role: .destructive) {
                checkpointStore.clear()
                reloadCheckpoints()
            }
            Button(l10n.t(.actionCancel), role: .cancel) {}
        } message: {
            Text(l10n.t(.memoryCheckpointsClearMessage))
        }
    }

    // MARK: - Screen memory

    @ViewBuilder
    private func screenMemorySection(_ l10n: L10n) -> some View {
        Section {
            Toggle(l10n.t(.memoryRememberText), isOn: enabledBinding)
                .toggleStyle(.switch)
                .disabled(!isLoaded || isBusy)
            Picker(l10n.t(.memoryKeepFor), selection: retentionBinding) {
                ForEach(ScreenMemoryRetentionInterval.allCases) { option in
                    Text(l10n.t(option.titleKey)).tag(option)
                }
            }
            .pickerStyle(.menu)
            .disabled(!isLoaded || isBusy)
            LabeledContent(l10n.t(.memoryStatus)) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(settings.enabled ? DesignTokens.Palette.success : DesignTokens.Palette.tertiaryLabel)
                        .frame(width: 8, height: 8)
                    Text(l10n.t(settings.enabled ? .memoryStatusEnabled : .memoryStatusDisabled))
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                .accessibilityElement(children: .combine)
            }
            if let errorKey {
                Text(l10n.t(errorKey))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(l10n.t(.memoryScreenTitle))
        } footer: {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(l10n.t(.memoryScreenDescription))
                Text(l10n.t(.memoryMaxEntriesNote, settings.maxEntries))
            }
            .font(.caption)
            .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            .fixedSize(horizontal: false, vertical: true)
        }

        Section {
            HStack {
                Button(l10n.t(.memoryForgetEverything), role: .destructive) {
                    isConfirmingForget = true
                }
                .disabled(!isLoaded || isBusy || !settings.enabled)
                Spacer()
            }
        } footer: {
            Text(l10n.t(.memoryForgetFooter))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - App notes

    @ViewBuilder
    private func notesSection(_ l10n: L10n) -> some View {
        let visible = filteredNotes
        Section {
            Toggle(l10n.t(.memoryUseNotes), isOn: useNotesBinding)
                .toggleStyle(.switch)
            Picker(l10n.t(.memoryNoteExpiry), selection: notesExpiryBinding) {
                ForEach([7, 30, 90, 0], id: \.self) { days in
                    Text(l10n.t(expiryKey(for: days))).tag(days)
                }
            }
            .pickerStyle(.menu)

            TextField(l10n.t(.memoryNotesSearch), text: $noteSearch)
                .onChange(of: noteSearch) { _, _ in
                    reloadNotes()
                }

            if visible.isEmpty {
                Text(l10n.t(.memoryNotesEmpty))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            } else {
                ForEach(visible, id: \.app) { note in
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            Text(note.app)
                                .font(.body.weight(.medium))
                            Text(note.note)
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(l10n.t(.memoryNotesUpdated, LocalizedFormat.date(note.updatedAt)))
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                        }
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        Button(l10n.t(.memoryNotesEdit)) {
                            noteApp = note.app
                            noteText = note.note
                            isEditingNote = true
                            notesErrorKey = nil
                        }
                        .controlSize(.small)
                        Button(l10n.t(.actionDelete), role: .destructive) {
                            notesStore.remove(app: note.app)
                            if noteApp.caseInsensitiveCompare(note.app) == .orderedSame, isEditingNote {
                                clearEditor()
                            }
                            reloadNotes()
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            }

            TextField(l10n.t(.memoryNotesApp), text: $noteApp)
            TextField(l10n.t(.memoryNotesNote), text: $noteText)
            HStack(spacing: DesignTokens.Spacing.sm) {
                Button(l10n.t(.memoryNotesSave)) {
                    saveNote()
                }
                if isEditingNote {
                    Button(l10n.t(.actionCancel)) {
                        clearEditor()
                    }
                }
                Spacer()
            }
            if let notesErrorKey {
                Text(l10n.t(notesErrorKey))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(l10n.t(.memoryNotesSection))
        } footer: {
            Text(l10n.t(.memoryNotesDescription))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var filteredNotes: [WorkingNote] {
        let tokens = noteSearch.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return notes }
        return notes.filter { note in
            let haystack = (note.app + "\n" + note.note).lowercased()
            return tokens.allSatisfy { haystack.contains($0) }
        }
    }

    private var useNotesBinding: Binding<Bool> {
        Binding(
            get: { notesRetrieval },
            set: { newValue in
                notesRetrieval = newValue
                notesStore.setRetrievalEnabled(newValue)
            }
        )
    }

    private var notesExpiryBinding: Binding<Int> {
        Binding(
            get: { notesExpiryDays },
            set: { newValue in
                notesExpiryDays = newValue
                do {
                    try notesStore.setExpiryDays(newValue)
                    notesErrorKey = nil
                } catch {
                    notesErrorKey = .memoryNotesError
                }
                reloadNotes()
            }
        )
    }

    private func expiryKey(for days: Int) -> L10nKey {
        switch days {
        case 7: .memoryNotesExpiry7Days
        case 30: .memoryNotesExpiry30Days
        case 90: .memoryNotesExpiry90Days
        default: .memoryNotesExpiryNever
        }
    }

    // MARK: - Task checkpoints

    @ViewBuilder
    private func checkpointsSection(_ l10n: L10n) -> some View {
        Section {
            Toggle(l10n.t(.memoryCheckpointsToggle), isOn: checkpointsBinding)
                .toggleStyle(.switch)
            LabeledContent(l10n.t(.memoryStatus)) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(checkpointsEnabled ? DesignTokens.Palette.success : DesignTokens.Palette.tertiaryLabel)
                        .frame(width: 8, height: 8)
                    Text(l10n.t(checkpointsEnabled ? .memoryStatusEnabled : .memoryStatusDisabled))
                        .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                }
                .accessibilityElement(children: .combine)
            }
            if checkpoints.isEmpty {
                Text(l10n.t(.memoryCheckpointsEmpty))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
            } else {
                ForEach(checkpoints) { checkpoint in
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            Text(checkpoint.goal)
                                .font(.body.weight(.medium))
                            if !checkpoint.targetApp.isEmpty {
                                Text(checkpoint.targetApp)
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                            }
                            if !checkpoint.completedSteps.isEmpty {
                                Text(l10n.t(.memoryCheckpointsCompleted, checkpoint.completedSteps.joined(separator: ", ")))
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                                    .lineLimit(2)
                            }
                            if !checkpoint.remainingSteps.isEmpty {
                                Text(l10n.t(.memoryCheckpointsRemaining, checkpoint.remainingSteps.joined(separator: ", ")))
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                                    .lineLimit(2)
                            }
                            Text(l10n.t(.memoryNotesUpdated, LocalizedFormat.date(checkpoint.updatedAt)))
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                        }
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        Button(l10n.t(.memoryCheckpointsResume)) {
                            resume(checkpoint)
                        }
                        .controlSize(.small)
                        .disabled(!checkpointsEnabled)
                        Button(l10n.t(.actionDelete), role: .destructive) {
                            deleteCheckpoint(checkpoint)
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
                Button(l10n.t(.memoryCheckpointsClear), role: .destructive) {
                    isConfirmingClearCheckpoints = true
                }
                .controlSize(.small)
            }
            if let checkpointsErrorKey {
                Text(l10n.t(checkpointsErrorKey))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(l10n.t(.memoryCheckpointsSection))
        } footer: {
            Text(l10n.t(.memoryCheckpointsDescription))
                .font(.caption)
                .foregroundStyle(DesignTokens.Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var checkpointsBinding: Binding<Bool> {
        Binding(
            get: { checkpointsEnabled },
            set: { newValue in
                checkpointsEnabled = newValue
                checkpointStore.setEnabled(newValue)
            }
        )
    }

    // MARK: - Bindings

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { settings.enabled },
            set: { newValue in
                settings.enabled = newValue
                Task { await setEnabled(newValue) }
            }
        )
    }

    private var retentionBinding: Binding<ScreenMemoryRetentionInterval> {
        Binding(
            get: { ScreenMemoryRetentionInterval.matching(minutes: settings.retentionMinutes) },
            set: { option in
                settings.retentionMinutes = option.minutes
                Task { await setRetention(option.minutes) }
            }
        )
    }

    // MARK: - Actions

    private func reload() async {
        let current = await ScreenMemoryManager.shared.settings
        settings = current
        isLoaded = true
    }

    private func reloadNotes() {
        notes = notesStore.all()
        notesRetrieval = notesStore.retrievalEnabled
        notesExpiryDays = notesStore.expiryDays
    }

    private func reloadCheckpoints() {
        checkpoints = checkpointStore.list()
        checkpointsEnabled = checkpointStore.isEnabled
    }

    private func saveNote() {
        let app = noteApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !app.isEmpty else {
            notesErrorKey = .memoryNotesError
            return
        }
        do {
            try notesStore.setNote(app: app, note: noteText)
            notesErrorKey = nil
            clearEditor()
            reloadNotes()
        } catch {
            notesErrorKey = .memoryNotesError
        }
    }

    private func clearEditor() {
        noteApp = ""
        noteText = ""
        isEditingNote = false
    }

    private func resume(_ checkpoint: TaskCheckpoint) {
        if AppCoordinator.shared.resumeCheckpoint(id: checkpoint.id) {
            checkpointsErrorKey = nil
        } else {
            checkpointsErrorKey = .memoryCheckpointsError
        }
    }

    private func deleteCheckpoint(_ checkpoint: TaskCheckpoint) {
        do {
            try checkpointStore.delete(id: checkpoint.id)
            checkpointsErrorKey = nil
        } catch {
            checkpointsErrorKey = .memoryCheckpointsError
        }
        reloadCheckpoints()
    }

    private func setEnabled(_ enabled: Bool) async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await ScreenMemoryManager.shared.setEnabled(enabled)
            errorKey = nil
        } catch {
            errorKey = .memoryUpdateFailed
        }
        await reload()
    }

    private func setRetention(_ minutes: Int) async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await ScreenMemoryManager.shared.setRetentionMinutes(minutes)
            errorKey = nil
        } catch {
            errorKey = .memoryRetentionFailed
        }
        await reload()
    }

    private func forgetAll() async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await ScreenMemoryManager.shared.clear()
            errorKey = nil
        } catch {
            errorKey = .memoryForgetFailed
        }
        await reload()
    }
}
