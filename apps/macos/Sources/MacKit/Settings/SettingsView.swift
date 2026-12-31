import Observation
import SwiftUI

/// Observable selection shared by the window controller and the hosting view
/// so `SettingsWindowController.show(tab:)` can jump to any pane.
@MainActor
@Observable
final class SettingsSelection {
    var tab: SettingsTab

    init(tab: SettingsTab) {
        self.tab = tab
    }
}

struct SettingsView: View {
    @Bindable var selection: SettingsSelection

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: tabSelection) {
                ForEach(SettingsTab.allCases) { tab in
                    SidebarRow(tab: tab)
                        .tag(tab)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle(L10n.shared.t(.menuSettings))
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 640, minHeight: 480)
        .task {
            L10n.shared.adoptLanguageIfUnset(fromReplyLanguage: SettingsStore.shared.language)
        }
    }

    private var tabSelection: Binding<SettingsTab?> {
        Binding(
            get: { selection.tab },
            set: { newValue in
                if let newValue {
                    selection.tab = newValue
                }
            }
        )
    }

    @ViewBuilder
    private var detailPane: some View {
        switch selection.tab {
        case .general:
            GeneralSettingsPane()
        case .brains:
            BrainsSettingsPane()
        case .voice:
            VoiceSettingsPane()
        case .memory:
            MemorySettingsPane()
        case .skills:
            SkillsSettingsPane()
        case .connections:
            ConnectionsSettingsPane()
        case .permissions:
            PermissionsSettingsPane()
        case .about:
            AboutSettingsPane()
        }
    }
}

private struct SidebarRow: View {
    let tab: SettingsTab

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            SymbolTile(systemName: tab.systemImage, tint: tab.tint)
            Text(L10n.shared.t(tab.titleKey))
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
