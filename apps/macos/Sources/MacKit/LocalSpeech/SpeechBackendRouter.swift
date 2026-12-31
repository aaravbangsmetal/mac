import Foundation

/// What the user asked the speech engine picker to prefer.
public enum SpeechBackendPreference: String, CaseIterable, Equatable, Sendable {
    /// Apple on-device when available, otherwise a compatible installed pack.
    case automatic
    /// Apple on-device recognition only; never silently switches to a pack.
    case appleOnDevice
    /// An installed local model pack only; never silently switches to Apple.
    case modelPack
}

/// Why a backend could not be selected. Stable identifiers shown with a
/// localized explanation; never transcript or audio content.
public enum SpeechBackendReason: String, Equatable, Sendable, CaseIterable {
    case appleOnDeviceUnavailable = "apple_on_device_unavailable"
    case noCompatiblePack = "no_compatible_pack"
    case packRuntimeMissing = "pack_runtime_missing"
    case packRuntimeNotExecutable = "pack_runtime_not_executable"
    case packUnsupportedProtocol = "pack_unsupported_protocol"
    case packInvalidSampleRate = "pack_invalid_sample_rate"
    case unavailable = "unavailable"

    /// Matching code for `SpeechBackendError`.
    public var errorCode: String {
        switch self {
        case .appleOnDeviceUnavailable: SpeechBackendErrorCode.onDeviceUnsupported.rawValue
        case .noCompatiblePack: SpeechBackendErrorCode.packUnavailable.rawValue
        case .packRuntimeMissing: SpeechBackendErrorCode.packRuntimeMissing.rawValue
        case .packRuntimeNotExecutable: SpeechBackendErrorCode.packRuntimeNotExecutable.rawValue
        case .packUnsupportedProtocol: SpeechBackendErrorCode.packUnsupportedProtocol.rawValue
        case .packInvalidSampleRate: SpeechBackendErrorCode.packInvalidSampleRate.rawValue
        case .unavailable: SpeechBackendErrorCode.recognizerUnavailable.rawValue
        }
    }
}

/// Installed, compatible, loaded and active are reported separately so the
/// settings pane never presents an installable file as a running engine.
public struct SpeechBackendStatus: Equatable, Sendable {
    public var preference: SpeechBackendPreference
    /// Every pack in the installed index.
    public var installedPackIDs: [String]
    /// Installed packs whose language matches the current locale.
    public var compatiblePackIDs: [String]
    /// The backend whose runtime validated and can be started now.
    public var loadedBackend: SpeechEngineKind?
    /// The backend currently producing transcripts for a session, if any.
    public var activeBackend: SpeechEngineKind?
    /// Why nothing (or a fallback) was selected.
    public var reason: SpeechBackendReason?

    public init(
        preference: SpeechBackendPreference = .automatic,
        installedPackIDs: [String] = [],
        compatiblePackIDs: [String] = [],
        loadedBackend: SpeechEngineKind? = nil,
        activeBackend: SpeechEngineKind? = nil,
        reason: SpeechBackendReason? = nil
    ) {
        self.preference = preference
        self.installedPackIDs = installedPackIDs
        self.compatiblePackIDs = compatiblePackIDs
        self.loadedBackend = loadedBackend
        self.activeBackend = activeBackend
        self.reason = reason
    }
}

/// Result of a backend selection pass.
public struct SpeechBackendSelection: Equatable, Sendable {
    public var backend: SpeechEngineKind?
    public var pack: SpeechModelPack?
    public var reason: SpeechBackendReason?

    public init(backend: SpeechEngineKind? = nil, pack: SpeechModelPack? = nil, reason: SpeechBackendReason? = nil) {
        self.backend = backend
        self.pack = pack
        self.reason = reason
    }
}

/// Validates that an installed pack directory contains a runnable runner.
public enum SpeechPackRuntime {
    /// Resolves the manifest's runner path inside the pack directory. Returns
    /// nil when the path is invalid, escapes the directory (including through
    /// symlinks) or the manifest has no streaming contract.
    public static func runnerURL(
        for pack: SpeechModelPack,
        in directory: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        guard pack.runtime == "command" else { return nil }
        guard let runner = pack.runner, SpeechModelPack.isValidRunnerPath(runner) else { return nil }
        let base = directory.appendingPathComponent(pack.id, isDirectory: true).standardizedFileURL
        let candidate = base.appendingPathComponent(runner).standardizedFileURL
        let resolvedBase = base.resolvingSymlinksInPath().path
        let resolvedCandidate = candidate.resolvingSymlinksInPath().path
        let prefix = resolvedBase.hasSuffix("/") ? resolvedBase : resolvedBase + "/"
        guard resolvedCandidate.hasPrefix(prefix) else { return nil }
        guard fileManager.fileExists(atPath: candidate.path) else { return nil }
        return candidate
    }

    /// First problem that prevents the pack from running, or nil when ready.
    public static func issue(
        pack: SpeechModelPack,
        in directory: URL,
        fileManager: FileManager = .default
    ) -> SpeechBackendReason? {
        if let wire = pack.wireProtocol, wire != SpeechModelPack.supportedWireProtocol {
            return .packUnsupportedProtocol
        }
        guard pack.runtime == "command", let runner = pack.runner, SpeechModelPack.isValidRunnerPath(runner) else {
            return .packRuntimeMissing
        }
        guard (SpeechModelPack.minimumSampleRate...SpeechModelPack.maximumSampleRate).contains(pack.effectiveSampleRate) else {
            return .packInvalidSampleRate
        }
        guard let url = runnerURL(for: pack, in: directory, fileManager: fileManager) else {
            return .packRuntimeMissing
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return .packRuntimeMissing
        }
        guard fileManager.isExecutableFile(atPath: url.path) else {
            return .packRuntimeNotExecutable
        }
        return nil
    }
}

/// Decides which streaming backend to start for a locale and keeps the
/// installed/compatible/loaded/active distinction for the settings UI.
@MainActor
public final class SpeechBackendRouter {
    public var preference: SpeechBackendPreference
    public var installer: SpeechModelInstaller
    public var locale: String
    public var appleOnDeviceAvailable: Bool
    public private(set) var loadedBackend: SpeechEngineKind?
    public private(set) var activeBackend: SpeechEngineKind?
    public private(set) var reason: SpeechBackendReason?

    public init(
        installer: SpeechModelInstaller = SpeechModelInstaller(),
        preference: SpeechBackendPreference = .automatic,
        locale: String = "en-US",
        appleOnDeviceAvailable: Bool = false
    ) {
        self.installer = installer
        self.preference = preference
        self.locale = locale
        self.appleOnDeviceAvailable = appleOnDeviceAvailable
        self.loadedBackend = nil
        self.activeBackend = nil
        self.reason = nil
    }

    /// Pure selection rules. Automatic prefers Apple on-device, falls back to
    /// the first compatible runnable pack, then reports why nothing works.
    /// Explicit preferences never silently switch to the other backend.
    public static func select(
        preference: SpeechBackendPreference,
        locale: String,
        appleOnDeviceAvailable: Bool,
        packs: [SpeechModelPack],
        directory: URL,
        fileManager: FileManager = .default
    ) -> SpeechBackendSelection {
        let compatible = packs.filter { SpeechEnginePolicy.pack($0, supportsLocale: locale) }

        func runnablePack() -> (pack: SpeechModelPack?, issue: SpeechBackendReason?) {
            var firstIssue: SpeechBackendReason?
            for pack in compatible {
                if let issue = SpeechPackRuntime.issue(pack: pack, in: directory, fileManager: fileManager) {
                    if firstIssue == nil { firstIssue = issue }
                    continue
                }
                return (pack, nil)
            }
            if let firstIssue {
                return (nil, firstIssue)
            }
            return (nil, packs.isEmpty ? nil : .noCompatiblePack)
        }

        switch preference {
        case .automatic:
            if appleOnDeviceAvailable {
                return SpeechBackendSelection(backend: .appleOnDevice)
            }
            let candidate = runnablePack()
            if let pack = candidate.pack {
                return SpeechBackendSelection(backend: .modelPack, pack: pack)
            }
            return SpeechBackendSelection(backend: nil, reason: candidate.issue ?? .appleOnDeviceUnavailable)
        case .appleOnDevice:
            if appleOnDeviceAvailable {
                return SpeechBackendSelection(backend: .appleOnDevice)
            }
            return SpeechBackendSelection(backend: nil, reason: .appleOnDeviceUnavailable)
        case .modelPack:
            let candidate = runnablePack()
            if let pack = candidate.pack {
                return SpeechBackendSelection(backend: .modelPack, pack: pack)
            }
            return SpeechBackendSelection(backend: nil, reason: candidate.issue ?? .noCompatiblePack)
        }
    }

    /// Runs selection against the installer and records the loaded backend.
    public func select() -> SpeechBackendSelection {
        let selection = Self.select(
            preference: preference,
            locale: locale,
            appleOnDeviceAvailable: appleOnDeviceAvailable,
            packs: installer.installed(),
            directory: installer.directory
        )
        loadedBackend = selection.backend
        reason = selection.reason
        return selection
    }

    /// Records the backend that actually started (or nil when stopped).
    public func markActive(_ backend: SpeechEngineKind?) {
        activeBackend = backend
    }

    /// Records a runtime fallback reason without changing the active backend.
    public func noteReason(_ reason: SpeechBackendReason?) {
        self.reason = reason
    }

    /// Snapshot for the settings pane. Reads the installed index without
    /// mutating `loadedBackend` so it is safe to call from view refreshes.
    public func status() -> SpeechBackendStatus {
        let packs = installer.installed()
        let compatible = packs.filter { SpeechEnginePolicy.pack($0, supportsLocale: locale) }
        let selection = Self.select(
            preference: preference,
            locale: locale,
            appleOnDeviceAvailable: appleOnDeviceAvailable,
            packs: packs,
            directory: installer.directory
        )
        return SpeechBackendStatus(
            preference: preference,
            installedPackIDs: packs.map(\.id),
            compatiblePackIDs: compatible.map(\.id),
            loadedBackend: selection.backend,
            activeBackend: activeBackend,
            reason: selection.reason ?? reason
        )
    }
}
