import Foundation
import Observation
import Sparkle

/// Owns the Sparkle updater and exposes a small, observable surface to the app.
///
/// The controller only starts when the main bundle declares an HTTPS `SUFeedURL`.
/// Development and test bundles have no feed, so `start()` is a safe no-op there.
@MainActor
@Observable
public final class UpdaterController: NSObject, SPUUpdaterDelegate {
    public static let shared = UpdaterController()

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var isStarted = false

    /// Short version string of the update Sparkle found, if any.
    public private(set) var availableUpdateVersion: String?
    /// When the last update cycle finished.
    public private(set) var lastCheckedAt: Date?
    /// Stable error code from the last update cycle; never a message or URL.
    public private(set) var lastError: String?
    /// True when a check was requested while Sparkle could not start one.
    public private(set) var lastCheckBlocked = false

    /// Whether Sparkle may check on its own schedule. Defaults to true.
    public var automaticallyChecksForUpdates: Bool = true {
        didSet {
            guard isStarted, let controller else { return }
            controller.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }

    private override init() {
        super.init()
    }

    /// The validated HTTPS feed URL from the main bundle, or nil when unset or insecure.
    public var feedURL: URL? {
        let raw = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
        return Self.validatedFeedURL(raw)
    }

    /// Starts Sparkle once. Does nothing when the bundle has no valid feed URL.
    public func start() {
        guard !isStarted else { return }
        // Tests and unbundled runs have no feed; stay off instead of showing a misconfiguration alert.
        guard feedURL != nil else { return }
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        updaterController.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        controller = updaterController
        isStarted = true
    }

    /// Asks Sparkle to check now, or records that the updater was not ready.
    public func checkForUpdates() {
        guard let controller, controller.updater.canCheckForUpdates else {
            lastCheckBlocked = true
            return
        }
        lastCheckBlocked = false
        controller.checkForUpdates(nil)
    }

    /// Releases the updater and stops automatic checks.
    public func stop() {
        guard isStarted else { return }
        controller?.updater.automaticallyChecksForUpdates = false
        controller = nil
        isStarted = false
    }

    /// Stable code for an update cycle outcome: "ok" or "domain(code)".
    public nonisolated static func outcomeCode(for error: (any Error)?) -> String {
        guard let error else { return "ok" }
        let nsError = error as NSError
        return "\(nsError.domain)(\(nsError.code))"
    }

    private static func validatedFeedURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        guard DownloadURLPolicy.isHTTPS(url) else { return nil }
        return url
    }
}

// MARK: - SPUUpdaterDelegate

extension UpdaterController {
    public func feedURLString(for updater: SPUUpdater) -> String? {
        feedURL?.absoluteString
    }

    public func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableUpdateVersion = item.displayVersionString
    }

    public func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        lastCheckedAt = Date()
        lastError = error.map { Self.outcomeCode(for: $0) }
    }
}

/// Pure mapping from updater state to the localized status shown in
/// Settings › About. Kept separate from Sparkle so it can be checked without
/// starting an updater.
public enum UpdatePresentation {
    public struct Status: Equatable, Sendable {
        public let key: L10nKey
        public let argument: String?

        public init(key: L10nKey, argument: String? = nil) {
            self.key = key
            self.argument = argument
        }
    }

    /// A manual check needs a validated feed URL; release builds configure one.
    public static func canCheck(feedURL: URL?) -> Bool {
        feedURL != nil
    }

    /// The status line to show, or nil before a configured updater has run.
    public static func status(
        feedURL: URL?,
        lastCheckedAt: Date?,
        lastError: String?,
        availableUpdateVersion: String?,
        lastCheckBlocked: Bool
    ) -> Status? {
        guard feedURL != nil else {
            return Status(key: .aboutUpdatesUnavailable)
        }
        if lastCheckBlocked {
            return Status(key: .aboutUpdatesBlocked)
        }
        if let lastError, !lastError.isEmpty {
            return Status(key: .aboutUpdatesError, argument: lastError)
        }
        if let availableUpdateVersion, !availableUpdateVersion.isEmpty {
            return Status(key: .aboutUpdatesAvailable, argument: availableUpdateVersion)
        }
        if lastCheckedAt != nil {
            return Status(key: .aboutUpdatesUpToDate)
        }
        return nil
    }
}
