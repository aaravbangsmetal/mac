import Foundation

/// The retention windows offered by Settings › Memory. Raw values are minutes
/// and `0` means "until cleared", matching `ScreenMemoryManager`.
public enum ScreenMemoryRetentionInterval: Int, CaseIterable, Identifiable, Sendable {
    case fifteenMinutes = 15
    case oneHour = 60
    case eightHours = 480
    case untilCleared = 0

    public var id: Int { rawValue }

    public var minutes: Int { rawValue }

    public var titleKey: L10nKey {
        switch self {
        case .fifteenMinutes: .memoryRetention15Minutes
        case .oneHour: .memoryRetentionOneHour
        case .eightHours: .memoryRetentionEightHours
        case .untilCleared: .memoryRetentionUntilCleared
        }
    }

    /// Maps a stored retention value to the closest offered option. Unknown
    /// values fall back to one hour, the screen-memory default.
    public static func matching(minutes: Int) -> ScreenMemoryRetentionInterval {
        ScreenMemoryRetentionInterval(rawValue: minutes) ?? .oneHour
    }
}

/// Validation state for the browser extension ID field.
public enum ExtensionIDValidation: Equatable, Sendable {
    case empty
    case invalid
    case valid
}

/// Pure helpers for the Browser Bridge settings form so checks can exercise
/// them without touching the file system or a browser.
public enum BrowserBridgeSetup {
    public static func normalizedExtensionID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func validation(for raw: String) -> ExtensionIDValidation {
        let normalized = normalizedExtensionID(raw)
        if normalized.isEmpty { return .empty }
        return BrowserBridgeInstaller.validateExtensionID(normalized) ? .valid : .invalid
    }

    /// The trimmed ID when it is valid, otherwise `nil`.
    public static func validExtensionID(from raw: String) -> String? {
        let normalized = normalizedExtensionID(raw)
        return BrowserBridgeInstaller.validateExtensionID(normalized) ? normalized : nil
    }
}

/// HTTPS-only validation for a speech model manifest link typed into Settings.
public enum SpeechManifestURLValidator {
    public static func validate(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty
        else {
            return nil
        }
        return components.url
    }
}
