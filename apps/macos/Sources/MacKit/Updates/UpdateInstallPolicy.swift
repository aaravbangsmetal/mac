import Foundation

/// How this copy of the app was distributed.
public enum InstallChannel: String, Sendable {
    case direct
    case mas
}

/// Pure rules that decide when to check and which feed entry may be installed.
public struct UpdatePolicy: Sendable {
    private init() {}

    public static let defaultCheckInterval: TimeInterval = 6 * 3600

    /// Rate limit for automatic checks. Manual checks never go through this gate.
    public static func shouldCheck(
        now: Date,
        lastCheck: Date?,
        interval: TimeInterval = 6 * 3600,
        automaticallyChecks: Bool
    ) -> Bool {
        guard automaticallyChecks else { return false }
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= max(interval, 0)
    }

    /// Whether a feed entry is a newer, installable update for this Mac.
    ///
    /// `minimumOS` is the app's own deployment floor; a feed item may raise the
    /// requirement but never lower it. The archive must be HTTPS.
    public static func eligible(
        item: AppcastItem,
        currentVersion: String,
        currentBuild: String,
        minimumOS: OperatingSystemVersion,
        osVersion: OperatingSystemVersion
    ) -> Bool {
        guard DownloadURLPolicy.isHTTPS(item.downloadURL) else { return false }

        let itemMinimum: OperatingSystemVersion
        if let raw = item.minSystemVersion {
            guard let parsed = parseSystemVersion(raw) else { return false }
            itemMinimum = parsed
        } else {
            itemMinimum = minimumOS
        }
        let required = maxSystemVersion(minimumOS, itemMinimum)
        guard compareSystemVersions(osVersion, required) >= 0 else { return false }

        let candidateVersion = item.shortVersion ?? item.version
        if VersionOrder.isNewer(candidateVersion, than: currentVersion) { return true }
        if !currentBuild.isEmpty, VersionOrder.isNewer(item.version, than: currentBuild) {
            return true
        }
        return false
    }

    /// Sparkle only updates direct-download builds; store builds update through the store.
    public static func updatesAllowed(for channel: InstallChannel) -> Bool {
        channel == .direct
    }

    static func parseSystemVersion(_ raw: String) -> OperatingSystemVersion? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(part) else {
                return nil
            }
            numbers.append(value)
        }
        return OperatingSystemVersion(
            majorVersion: numbers[0],
            minorVersion: numbers.count > 1 ? numbers[1] : 0,
            patchVersion: numbers.count > 2 ? numbers[2] : 0
        )
    }

    static func compareSystemVersions(
        _ a: OperatingSystemVersion,
        _ b: OperatingSystemVersion
    ) -> Int {
        if a.majorVersion != b.majorVersion { return a.majorVersion < b.majorVersion ? -1 : 1 }
        if a.minorVersion != b.minorVersion { return a.minorVersion < b.minorVersion ? -1 : 1 }
        if a.patchVersion != b.patchVersion { return a.patchVersion < b.patchVersion ? -1 : 1 }
        return 0
    }

    private static func maxSystemVersion(
        _ a: OperatingSystemVersion,
        _ b: OperatingSystemVersion
    ) -> OperatingSystemVersion {
        compareSystemVersions(a, b) >= 0 ? a : b
    }
}
