import SwiftUI

/// The top-level sections shown in the Settings sidebar.
public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case brains
    case voice
    case memory
    case skills
    case connections
    case permissions
    case about

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: "General"
        case .brains: "Brains"
        case .voice: "Voice"
        case .memory: "Memory"
        case .skills: "Skills"
        case .connections: "Connections"
        case .permissions: "Permissions"
        case .about: "About"
        }
    }

    public var titleKey: L10nKey {
        switch self {
        case .general: .settingsTabGeneral
        case .brains: .settingsTabBrains
        case .voice: .settingsTabVoice
        case .memory: .settingsTabMemory
        case .skills: .settingsTabSkills
        case .connections: .settingsTabConnections
        case .permissions: .settingsTabPermissions
        case .about: .settingsTabAbout
        }
    }

    public var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .brains: "brain"
        case .voice: "waveform"
        case .memory: "clock.arrow.circlepath"
        case .skills: "wand.and.stars"
        case .connections: "link"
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
        case .memory: .teal
        case .skills: .orange
        case .connections: .cyan
        case .permissions: .green
        case .about: .indigo
        }
    }
}
