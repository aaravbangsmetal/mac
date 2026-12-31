import Foundation

/// The local speech engines Mac knows how to run.
public enum SpeechEngineKind: String, Codable, CaseIterable, Sendable {
    /// Apple's on-device `SFSpeechRecognizer`. Default; audio stays on the Mac.
    case appleOnDevice
    /// Apple's server-backed recognition. Only used when the policy allows it.
    case appleNetwork
    /// A downloadable local model pack managed by `SpeechModelInstaller`.
    case modelPack
}

/// User-facing speech routing preferences plus the pure decision function that
/// turns them into one engine (or none).
public struct SpeechEnginePolicy: Equatable, Sendable {
    public var preferred: SpeechEngineKind
    public var allowNetworkFallback: Bool
    public var locale: String

    public init(
        preferred: SpeechEngineKind = .appleOnDevice,
        allowNetworkFallback: Bool = false,
        locale: String = "en-US"
    ) {
        self.preferred = preferred
        self.allowNetworkFallback = allowNetworkFallback
        self.locale = locale
    }

    /// Decides which engine to use without touching any framework.
    ///
    /// Rules, in order:
    /// 1. The preferred engine is tried first.
    /// 2. Local fallbacks come before Apple's network engine (`.modelPack`
    ///    before `.appleNetwork` when on-device was preferred, and vice versa
    ///    when a pack was preferred but missing).
    /// 3. `.appleNetwork` is only eligible when `requestedOnDeviceOnly` is
    ///    false and either `allowNetworkFallback` is true or the user explicitly
    ///    preferred `.appleNetwork`.
    /// 4. `requestedOnDeviceOnly` is a hard privacy override: it removes the
    ///    network engine even if the policy would allow it.
    ///
    /// Returns nil when no candidate is available.
    public static func choose(
        policy: SpeechEnginePolicy,
        requestedOnDeviceOnly: Bool,
        hasModelPack: Bool,
        appleOnDeviceAvailable: Bool
    ) -> SpeechEngineKind? {
        let order: [SpeechEngineKind]
        switch policy.preferred {
        case .appleOnDevice:
            order = [.appleOnDevice, .modelPack, .appleNetwork]
        case .modelPack:
            order = [.modelPack, .appleOnDevice, .appleNetwork]
        case .appleNetwork:
            order = [.appleNetwork, .appleOnDevice, .modelPack]
        }

        for kind in order {
            switch kind {
            case .appleOnDevice:
                if appleOnDeviceAvailable { return .appleOnDevice }
            case .modelPack:
                if hasModelPack { return .modelPack }
            case .appleNetwork:
                let networkAllowed = !requestedOnDeviceOnly && (policy.allowNetworkFallback || policy.preferred == .appleNetwork)
                if networkAllowed { return .appleNetwork }
            }
        }
        return nil
    }

    /// True when a model pack's optional language tag matches the locale.
    /// A pack without a language is treated as language-neutral.
    public static func pack(_ pack: SpeechModelPack, supportsLocale locale: String) -> Bool {
        guard let language = pack.language?.trimmingCharacters(in: .whitespacesAndNewlines), !language.isEmpty else {
            return true
        }
        let normalizedLocale = locale.lowercased().replacingOccurrences(of: "_", with: "-")
        let normalizedLanguage = language.lowercased().replacingOccurrences(of: "_", with: "-")
        return normalizedLocale == normalizedLanguage || normalizedLocale.hasPrefix(normalizedLanguage + "-")
    }

    /// First installed pack compatible with `locale`, preferring an exact tag.
    public static func matchingPack(for locale: String, in packs: [SpeechModelPack]) -> SpeechModelPack? {
        let compatible = packs.filter { pack($0, supportsLocale: locale) }
        let normalizedLocale = locale.lowercased().replacingOccurrences(of: "_", with: "-")
        if let exact = compatible.first(where: {
            $0.language?.lowercased().replacingOccurrences(of: "_", with: "-") == normalizedLocale
        }) {
            return exact
        }
        return compatible.first
    }
}

/// Small composition root for local speech: holds policy, installer and the
/// on-device recognizer, and decides which engine to start.
///
/// It never starts microphone capture; the voice layer feeds buffers into
/// `recognizer` after `startEngine()` picks `.appleOnDevice`.
@MainActor
public final class LocalSpeechCoordinator {
    public var policy: SpeechEnginePolicy
    public var installer: SpeechModelInstaller
    public var recognizer: OnDeviceSpeechRecognizer
    public private(set) var activeEngine: SpeechEngineKind?

    public init(
        policy: SpeechEnginePolicy = SpeechEnginePolicy(),
        installer: SpeechModelInstaller = SpeechModelInstaller(),
        recognizer: OnDeviceSpeechRecognizer = OnDeviceSpeechRecognizer()
    ) {
        self.policy = policy
        self.installer = installer
        self.recognizer = recognizer
    }

    /// The installed pack matching `policy.locale`, if any.
    public func installedModelPack() -> SpeechModelPack? {
        SpeechEnginePolicy.matchingPack(for: policy.locale, in: installer.installed())
    }

    /// Whether the policy currently resolves to an engine. Apple's network
    /// engine is treated as available whenever the policy allows it, since its
    /// reachability cannot be checked synchronously.
    public func engineAvailable() -> Bool {
        let onDevice = recognizer.supportsOnDevice(localeIdentifier: policy.locale)
        return SpeechEnginePolicy.choose(
            policy: policy,
            requestedOnDeviceOnly: false,
            hasModelPack: installedModelPack() != nil,
            appleOnDeviceAvailable: onDevice
        ) != nil
    }

    /// Resolves the policy, requests Speech permission only when the on-device
    /// Apple engine would actually be used, and returns the chosen engine.
    /// Returns nil when nothing is usable.
    public func startEngine() async -> SpeechEngineKind? {
        let hasPack = installedModelPack() != nil
        let onDeviceSupported = recognizer.supportsOnDevice(localeIdentifier: policy.locale)
        guard let kind = SpeechEnginePolicy.choose(
            policy: policy,
            requestedOnDeviceOnly: false,
            hasModelPack: hasPack,
            appleOnDeviceAvailable: onDeviceSupported
        ) else {
            activeEngine = nil
            return nil
        }

        switch kind {
        case .appleOnDevice:
            if recognizer.authorization == .notDetermined {
                _ = await recognizer.requestAuthorization()
            } else {
                _ = recognizer.refreshAuthorization()
            }
            guard recognizer.authorization == .authorized, recognizer.prepare(localeIdentifier: policy.locale) else {
                // Permission denied or preparation failed: fall back according
                // to policy with on-device Apple recognition removed.
                let fallback = SpeechEnginePolicy.choose(
                    policy: policy,
                    requestedOnDeviceOnly: false,
                    hasModelPack: hasPack,
                    appleOnDeviceAvailable: false
                )
                activeEngine = fallback
                return fallback
            }
            activeEngine = .appleOnDevice
            return .appleOnDevice
        case .modelPack:
            activeEngine = hasPack ? .modelPack : nil
            return activeEngine
        case .appleNetwork:
            activeEngine = .appleNetwork
            return .appleNetwork
        }
    }

    /// Clears the selected engine. Does not stop the recognizer; call
    /// `recognizer.stop()` from the voice layer when capture ends.
    public func reset() {
        activeEngine = nil
    }
}
