import SwiftUI

/// The top-level sections shown in the Settings sidebar.
public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case brains
    case voice
    case permissions
    case about

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: "General"
        case .brains: "Brains"
        case .voice: "Voice"
        case .permissions: "Permissions"
        case .about: "About"
        }
    }

    var titleKey: L10nKey {
        switch self {
        case .general: .settingsTabGeneral
        case .brains: .settingsTabBrains
        case .voice: .settingsTabVoice
        case .permissions: .settingsTabPermissions
        case .about: .settingsTabAbout
        }
    }

    public var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .brains: "brain"
        case .voice: "waveform"
        case .permissions: "lock.shield"
        case .about: "info.circle"
        }
    }

    /// System colour used for the sidebar tile because these tabs have no
    /// single asset-catalog icon.
    public var tint: Color {
        switch self {
        case .general: .gray
        case .brains: .blue
        case .voice: .pink
        case .permissions: .green
        case .about: .indigo
        }
    }
}
