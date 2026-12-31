import AppKit
import Combine
import SwiftUI

@MainActor
struct PermissionsSettingsPane: View {
    @State private var states: [PermissionsCenter.PermissionKind: PermissionsCenter.PermissionState] = [:]
    @State private var isRefreshing = false
    @State private var requestingKind: PermissionsCenter.PermissionKind?

    var body: some View {
        Form {
            Section {
                ForEach(PermissionsCenter.PermissionKind.allCases) { kind in
                    PermissionRow(
                        kind: kind,
                        state: states[kind] ?? .notDetermined,
                        isBusy: requestingKind == kind,
                        onRequest: { request(kind) },
                        onOpenSettings: { PermissionsCenter.openSettings(kind) }
                    )
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("Mac reads these states from macOS. Granting access happens in System Settings; Mac never clicks security prompts or enters passwords for you.")
            }

            Section {
                HStack {
                    Spacer()
                    Button {
                        Task {
                            await refresh()
                        }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(isRefreshing)
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .task {
            await refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                await refresh()
            }
        }
    }

    private func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        var updated: [PermissionsCenter.PermissionKind: PermissionsCenter.PermissionState] = [:]
        for kind in PermissionsCenter.PermissionKind.allCases {
            updated[kind] = await PermissionsCenter.state(for: kind)
        }
        states = updated
    }

    private func request(_ kind: PermissionsCenter.PermissionKind) {
        requestingKind = kind
        Task {
            _ = await PermissionsCenter.request(kind)
            await refresh()
            requestingKind = nil
        }
    }
}
