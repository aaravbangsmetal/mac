import Foundation
import MacKit

/// Deterministic update checks: no network, no Sparkle updater start, no real bundle.
enum UpdatesChecks {
    @MainActor
    static func register() {
        check("updates appcast parser reads items") {
            let xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel>
                <title>Mac</title>
                <item>
                  <title>Version 1.2.0</title>
                  <pubDate>Thu, 01 Jan 2026 00:00:00 +0000</pubDate>
                  <enclosure url="https://example.com/Mac-1.2.0.zip" length="12345" type="application/octet-stream" sparkle:version="120" sparkle:shortVersionString="1.2.0" sparkle:minimumSystemVersion="26.0"/>
                </item>
                <item>
                  <title>Version 1.1.0</title>
                  <enclosure url="https://example.com/Mac-1.1.0.zip" length="1000" type="application/octet-stream" sparkle:version="110" sparkle:shortVersionString="1.1.0"/>
                </item>
              </channel>
            </rss>
            """
            let items = try AppcastParser.parse(Data(xml.utf8))
            try expectEqual(items.count, 2, "appcast item count")

            let first = items[0]
            try expectEqual(first.version, "120", "first build number")
            try expectEqual(first.shortVersion, "1.2.0", "first short version")
            try expectEqual(first.downloadURL.absoluteString, "https://example.com/Mac-1.2.0.zip", "first download URL")
            try expectEqual(first.length, 12345, "first length")
            try expectEqual(first.minSystemVersion, "26.0", "first minimum system version")
            try expectEqual(first.pubDate, Date(timeIntervalSince1970: 1_767_225_600), "first pub date")

            let second = items[1]
            try expectEqual(second.version, "110", "second build number")
            try expectEqual(second.shortVersion, "1.1.0", "second short version")
            try expectEqual(second.downloadURL.absoluteString, "https://example.com/Mac-1.1.0.zip", "second download URL")
            try expectEqual(second.length, 1000, "second length")
            try expectEqual(second.minSystemVersion, nil, "second minimum system version")
            try expectEqual(second.pubDate, nil, "second pub date")
        }

        check("updates appcast parser rejects bad feeds") {
            let insecure = """
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel>
                <item>
                  <enclosure url="http://example.com/Mac.zip" length="10" sparkle:version="2" sparkle:shortVersionString="2.0.0"/>
                </item>
              </channel>
            </rss>
            """
            try expectEqual(Self.parseError(insecure), .insecureDownloadURL, "http remote URL rejected")
            try expectEqual(Self.parseError(""), .emptyFeed, "empty data rejected")
            try expectEqual(Self.parseError("<rss><channel></channel></rss>"), .emptyFeed, "feed without items rejected")
            try expectEqual(Self.parseError("<rss><channel>"), .malformedXML, "malformed xml rejected")

            let missingVersion = """
            <rss version="2.0"><channel><item>
              <enclosure url="https://example.com/Mac.zip" length="10"/>
            </item></channel></rss>
            """
            try expectEqual(Self.parseError(missingVersion), .missingVersion, "missing version rejected")

            let fileURL = """
            <rss version="2.0"><channel><item>
              <enclosure url="file:///tmp/Mac.zip" length="10" sparkle:version="2"/>
            </item></channel></rss>
            """
            try expectEqual(Self.parseError(fileURL), .insecureDownloadURL, "file URL rejected")

            // Loopback HTTP is accepted by the parser for local development feeds only.
            let loopback = """
            <rss version="2.0"><channel><item>
              <enclosure url="http://localhost:8080/Mac.zip" length="10" sparkle:version="2"/>
            </item></channel></rss>
            """
            let items = try AppcastParser.parse(Data(loopback.utf8))
            try expectEqual(items.count, 1, "loopback feed parses")
        }

        check("updates version order") {
            try expect(VersionOrder.isNewer("1.10.0", than: "1.9.3"), "1.10.0 > 1.9.3")
            try expect(VersionOrder.isNewer("0.2.0", than: "0.1.9"), "0.2.0 > 0.1.9")
            try expect(!VersionOrder.isNewer("1.2.3", than: "1.2.3"), "equal is not newer")
            try expect(!VersionOrder.isNewer("1.2.3", than: "1.2.4"), "older is not newer")
            try expect(!VersionOrder.isNewer("1.2.0", than: "1.2"), "trailing zero matches shorter version")
            try expect(!VersionOrder.isNewer("1.2.3+7", than: "1.2.3+9"), "build metadata ignored for equality")
            try expect(VersionOrder.isNewer("1.2.4+1", than: "1.2.3+9"), "build metadata ignored for ordering")
            try expect(VersionOrder.isNewer("120", than: "119"), "build numbers compare numerically")
            try expect(!VersionOrder.isNewer("120", than: "120"), "equal build numbers are not newer")
            try expect(VersionOrder.isNewer("2.0.0", than: "2.0.0-beta.1"), "release is newer than pre-release")
            try expect(!VersionOrder.isNewer("2.0.0-beta.1", than: "2.0.0"), "pre-release is older than release")
            try expect(VersionOrder.isNewer("2.0.0-beta.2", than: "2.0.0-beta.1"), "later pre-release is newer")
            try expect(VersionOrder.isNewer("2.0.0-rc.1", than: "2.0.0-beta.9"), "pre-release falls back lexically")
            try expect(!VersionOrder.isNewer("2.0.0-beta.1", than: "2.0.0-beta.1"), "equal pre-releases are not newer")
        }

        check("updates policy shouldCheck") {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let sixHours: TimeInterval = 6 * 3600
            try expect(
                UpdatePolicy.shouldCheck(now: now, lastCheck: nil, interval: sixHours, automaticallyChecks: true),
                "never checked is due"
            )
            try expect(
                !UpdatePolicy.shouldCheck(now: now, lastCheck: nil, interval: sixHours, automaticallyChecks: false),
                "automatic checks off is never due"
            )
            try expect(
                UpdatePolicy.shouldCheck(now: now, lastCheck: now.addingTimeInterval(-sixHours), interval: sixHours, automaticallyChecks: true),
                "exactly one interval is due"
            )
            try expect(
                !UpdatePolicy.shouldCheck(now: now, lastCheck: now.addingTimeInterval(-sixHours + 1), interval: sixHours, automaticallyChecks: true),
                "before interval is not due"
            )
            try expect(
                !UpdatePolicy.shouldCheck(now: now, lastCheck: now.addingTimeInterval(60), interval: sixHours, automaticallyChecks: true),
                "future last check is not due"
            )
            try expect(
                !UpdatePolicy.shouldCheck(now: now, lastCheck: now.addingTimeInterval(-5 * 3600), automaticallyChecks: true),
                "default interval is six hours"
            )
            try expect(
                UpdatePolicy.shouldCheck(now: now, lastCheck: now.addingTimeInterval(-6 * 3600), automaticallyChecks: true),
                "default interval is due at six hours"
            )
            try expect(
                !UpdatePolicy.shouldCheck(now: now, lastCheck: now.addingTimeInterval(-60), interval: 120, automaticallyChecks: true),
                "custom interval respected"
            )
        }

        check("updates policy eligible") {
            let os25 = OperatingSystemVersion(majorVersion: 25, minorVersion: 6, patchVersion: 0)
            let os26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
            let os27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
            let httpsURL = try Self.url("https://example.com/Mac-1.2.0.zip")
            let item = AppcastItem(
                version: "120",
                shortVersion: "1.2.0",
                downloadURL: httpsURL,
                length: 100,
                minSystemVersion: "26.0",
                pubDate: nil
            )

            try expect(
                UpdatePolicy.eligible(item: item, currentVersion: "1.1.0", currentBuild: "110", minimumOS: os26, osVersion: os26),
                "newer version is eligible"
            )
            try expect(
                UpdatePolicy.eligible(item: item, currentVersion: "1.2.0", currentBuild: "119", minimumOS: os26, osVersion: os26),
                "newer build is eligible"
            )
            try expect(
                !UpdatePolicy.eligible(item: item, currentVersion: "1.2.0", currentBuild: "120", minimumOS: os26, osVersion: os26),
                "same version and build is not eligible"
            )
            try expect(
                !UpdatePolicy.eligible(item: item, currentVersion: "1.3.0", currentBuild: "130", minimumOS: os26, osVersion: os26),
                "older feed item is not eligible"
            )
            try expect(
                !UpdatePolicy.eligible(item: item, currentVersion: "1.1.0", currentBuild: "110", minimumOS: os26, osVersion: os25),
                "OS below item minimum is not eligible"
            )

            let min27 = AppcastItem(
                version: "120",
                shortVersion: "1.2.0",
                downloadURL: httpsURL,
                minSystemVersion: "27.0"
            )
            try expect(
                !UpdatePolicy.eligible(item: min27, currentVersion: "1.1.0", currentBuild: "110", minimumOS: os26, osVersion: os26),
                "higher item minimum OS is not eligible"
            )
            try expect(
                UpdatePolicy.eligible(item: min27, currentVersion: "1.1.0", currentBuild: "110", minimumOS: os26, osVersion: os27),
                "higher item minimum OS is eligible on newer OS"
            )

            let noMinimum = AppcastItem(version: "120", shortVersion: "1.2.0", downloadURL: httpsURL)
            try expect(
                UpdatePolicy.eligible(item: noMinimum, currentVersion: "1.1.0", currentBuild: "110", minimumOS: os26, osVersion: os26),
                "missing item minimum falls back to app minimum"
            )
            try expect(
                !UpdatePolicy.eligible(item: noMinimum, currentVersion: "1.1.0", currentBuild: "110", minimumOS: os26, osVersion: os25),
                "OS below app minimum is not eligible"
            )

            let malformedMinimum = AppcastItem(
                version: "120",
                shortVersion: "1.2.0",
                downloadURL: httpsURL,
                minSystemVersion: "future"
            )
            try expect(
                !UpdatePolicy.eligible(item: malformedMinimum, currentVersion: "1.1.0", currentBuild: "110", minimumOS: os26, osVersion: os27),
                "unparseable minimum OS is rejected"
            )

            let insecure = AppcastItem(
                version: "120",
                shortVersion: "1.2.0",
                downloadURL: try Self.url("http://localhost:8080/Mac.zip")
            )
            try expect(
                !UpdatePolicy.eligible(item: insecure, currentVersion: "1.1.0", currentBuild: "110", minimumOS: os26, osVersion: os26),
                "http download is not eligible"
            )

            let noShortVersion = AppcastItem(version: "121", shortVersion: nil, downloadURL: httpsURL)
            try expect(
                UpdatePolicy.eligible(item: noShortVersion, currentVersion: "1.2.0", currentBuild: "120", minimumOS: os26, osVersion: os26),
                "build-only update is eligible"
            )

            try expectEqual(InstallChannel.direct.rawValue, "direct", "direct channel raw value")
            try expectEqual(InstallChannel.mas.rawValue, "mas", "mas channel raw value")
            try expect(UpdatePolicy.updatesAllowed(for: .direct), "direct channel updates")
            try expect(!UpdatePolicy.updatesAllowed(for: .mas), "mas channel does not self-update")
        }

        check("updates release notes") {
            let changelog = """
            # Changelog

            ## [Unreleased]
            - Work in progress.

            ## [1.2.0] - 2026-01-01
            ### Added
            - Faster **startup** and [docs](https://example.com/docs).
            - Crash fixes.

            ## [1.1.0] - 2025-12-01
            - Older note.
            """
            try expectEqual(
                ReleaseNotes.changelogSection(for: "1.2.0", from: changelog),
                """
                ### Added
                - Faster **startup** and [docs](https://example.com/docs).
                - Crash fixes.
                """,
                "bracketed version section"
            )
            try expectEqual(
                ReleaseNotes.changelogSection(for: "1.1.0", from: changelog),
                "- Older note.",
                "second version section"
            )
            try expectEqual(ReleaseNotes.changelogSection(for: "9.9.9", from: changelog), nil, "missing version")
            try expectEqual(ReleaseNotes.changelogSection(for: "1.2", from: changelog), nil, "partial version does not match")
            try expectEqual(
                ReleaseNotes.changelogSection(for: "2.0.0", from: "# Changelog\n\n## 2.0.0\n- Plain heading."),
                "- Plain heading.",
                "unbracketed version section"
            )

            let longBody = "## [3.0.0]\n" + String(repeating: "a", count: 2500)
            let bounded = ReleaseNotes.changelogSection(for: "3.0.0", from: longBody)
            try expect(bounded != nil, "long section exists")
            if let bounded {
                try expect(bounded.count <= 2000, "changelog section is bounded to 2000 characters")
                try expect(bounded.hasSuffix("…"), "truncated section ends with ellipsis")
            }

            let markdown = """
            ## Fixed
            - Fixed **crash** on [login](https://example.com/login)
            - Faster start (`10 ms` saved)
            1. One item
            [Raw link](https://example.com)
            <https://example.com/auto>
            """
            try expectEqual(
                ReleaseNotes.plainText(fromMarkdown: markdown),
                "Fixed\nFixed crash on login\nFaster start (10 ms saved)\nOne item\nRaw link",
                "markdown flattened to plain text"
            )
            try expectEqual(ReleaseNotes.plainText(fromMarkdown: ""), "", "empty markdown gives empty text")

            let longText = String(repeating: "b", count: 1000)
            let short = ReleaseNotes.plainText(fromMarkdown: longText)
            try expect(short.count <= 600, "plain text is bounded to 600 characters")
            try expect(short.hasSuffix("…"), "truncated plain text ends with ellipsis")
        }
    }

    private static func parseError(_ xml: String) -> AppcastParseError? {
        do {
            _ = try AppcastParser.parse(Data(xml.utf8))
            return nil
        } catch let error as AppcastParseError {
            return error
        } catch {
            return nil
        }
    }

    private static func url(_ string: String) throws -> URL {
        guard let url = URL(string: string) else {
            throw CheckFailure("invalid test URL")
        }
        return url
    }
}
