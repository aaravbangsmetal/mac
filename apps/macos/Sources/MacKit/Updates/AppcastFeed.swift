import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// One update entry from a Sparkle appcast feed.
public struct AppcastItem: Equatable, Sendable {
    /// Sparkle build number (`sparkle:version`, usually `CFBundleVersion`).
    public let version: String
    /// User-facing version (`sparkle:shortVersionString`), when present.
    public let shortVersion: String?
    /// HTTPS location of the update archive.
    public let downloadURL: URL
    /// Archive size in bytes, when declared.
    public let length: Int?
    /// Minimum macOS version string (`sparkle:minimumSystemVersion`), when declared.
    public let minSystemVersion: String?
    /// Publication date from `<pubDate>`, when parseable.
    public let pubDate: Date?

    public init(
        version: String,
        shortVersion: String? = nil,
        downloadURL: URL,
        length: Int? = nil,
        minSystemVersion: String? = nil,
        pubDate: Date? = nil
    ) {
        self.version = version
        self.shortVersion = shortVersion
        self.downloadURL = downloadURL
        self.length = length
        self.minSystemVersion = minSystemVersion
        self.pubDate = pubDate
    }
}

/// Failures from reading an appcast. Descriptions are stable codes with no feed content.
public enum AppcastParseError: Error, Equatable, CustomStringConvertible {
    case malformedXML
    case emptyFeed
    case missingVersion
    case missingDownloadURL
    case invalidDownloadURL
    case insecureDownloadURL

    public var description: String {
        switch self {
        case .malformedXML: return "malformed_xml"
        case .emptyFeed: return "empty_feed"
        case .missingVersion: return "missing_version"
        case .missingDownloadURL: return "missing_download_url"
        case .invalidDownloadURL: return "invalid_download_url"
        case .insecureDownloadURL: return "insecure_download_url"
        }
    }
}

/// Download URL rules shared by the feed parser and the install policy.
public enum DownloadURLPolicy {
    /// Remote downloads must be HTTPS. HTTP is accepted for loopback hosts only.
    public static func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if scheme == "https" { return true }
        if scheme == "http" {
            return host == "localhost" || host == "127.0.0.1" || host == "::1"
        }
        return false
    }

    /// True only for an absolute HTTPS URL with a host.
    public static func isHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && !(url.host ?? "").isEmpty
    }
}

/// Parses Sparkle appcast XML into update entries.
public enum AppcastParser {
    public static func parse(_ xml: Data) throws -> [AppcastItem] {
        guard !xml.isEmpty else { throw AppcastParseError.emptyFeed }
        let delegate = AppcastXMLDelegate()
        let parser = XMLParser(data: xml)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        let finished = parser.parse()
        if let failure = delegate.failure { throw failure }
        if !finished { throw AppcastParseError.malformedXML }
        guard !delegate.items.isEmpty else { throw AppcastParseError.emptyFeed }
        return delegate.items
    }
}

private final class AppcastXMLDelegate: NSObject, XMLParserDelegate {
    var items: [AppcastItem] = []
    var failure: AppcastParseError?

    private var inItem = false
    private var version = ""
    private var shortVersion: String?
    private var downloadURLString: String?
    private var length: Int?
    private var minSystemVersion: String?
    private var capturingPubDate = false
    private var pubDateBuffer = ""
    private var pubDateString = ""

    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        return formatter
    }()

    private let fallbackDateFormatters: [DateFormatter] = {
        let formats = [
            "d MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss zzz",
            "EEE, d MMM yyyy HH:mm Z",
        ]
        return formats.map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }
    }()

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard failure == nil else { return }
        let name = localName(elementName)
        if name == "item" {
            inItem = true
            resetItem()
            return
        }
        guard inItem else { return }
        switch name {
        case "enclosure":
            if let value = trimmedAttribute("url", in: attributeDict) {
                downloadURLString = value
            }
            if let value = trimmedAttribute("version", in: attributeDict) {
                version = value
            }
            if let value = trimmedAttribute("shortVersionString", in: attributeDict), !value.isEmpty {
                shortVersion = value
            }
            if let value = trimmedAttribute("minimumSystemVersion", in: attributeDict), !value.isEmpty {
                minSystemVersion = value
            }
            if let value = trimmedAttribute("length", in: attributeDict), let parsed = Int(value), parsed >= 0 {
                length = parsed
            }
        case "pubDate":
            capturingPubDate = true
            pubDateBuffer = ""
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturingPubDate { pubDateBuffer += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard capturingPubDate, let text = String(data: CDATABlock, encoding: .utf8) else { return }
        pubDateBuffer += text
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard failure == nil else { return }
        let name = localName(elementName)
        if name == "pubDate" && capturingPubDate {
            capturingPubDate = false
            pubDateString = pubDateBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            pubDateBuffer = ""
            return
        }
        guard name == "item" && inItem else { return }
        inItem = false
        do {
            items.append(try makeItem())
        } catch let error as AppcastParseError {
            failure = error
            parser.abortParsing()
        } catch {
            failure = .malformedXML
            parser.abortParsing()
        }
    }

    private func resetItem() {
        version = ""
        shortVersion = nil
        downloadURLString = nil
        length = nil
        minSystemVersion = nil
        capturingPubDate = false
        pubDateBuffer = ""
        pubDateString = ""
    }

    private func makeItem() throws -> AppcastItem {
        guard !version.isEmpty else { throw AppcastParseError.missingVersion }
        guard let rawURL = downloadURLString, !rawURL.isEmpty else {
            throw AppcastParseError.missingDownloadURL
        }
        guard let url = URL(string: rawURL), let scheme = url.scheme, !scheme.isEmpty else {
            throw AppcastParseError.invalidDownloadURL
        }
        guard DownloadURLPolicy.isAllowed(url) else {
            throw AppcastParseError.insecureDownloadURL
        }
        return AppcastItem(
            version: version,
            shortVersion: shortVersion,
            downloadURL: url,
            length: length,
            minSystemVersion: minSystemVersion,
            pubDate: parsedPubDate()
        )
    }

    private func parsedPubDate() -> Date? {
        guard !pubDateString.isEmpty else { return nil }
        if let date = dateFormatter.date(from: pubDateString) { return date }
        for formatter in fallbackDateFormatters {
            if let date = formatter.date(from: pubDateString) { return date }
        }
        return nil
    }

    private func localName(_ name: String) -> String {
        guard let colon = name.lastIndex(of: ":") else { return name }
        return String(name[name.index(after: colon)...])
    }

    private func trimmedAttribute(_ target: String, in attributes: [String: String]) -> String? {
        for (key, value) in attributes where localName(key) == target {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
}

/// Semantic version ordering for feed and build comparisons.
public enum VersionOrder {
    /// Returns true only when `a` is strictly newer than `b`.
    ///
    /// Build metadata after `+` is ignored. Dot-separated numeric segments are
    /// compared by value. A pre-release suffix sorts before its release; numeric
    /// identifiers sort before alphanumeric ones, and other segments fall back
    /// to lexical comparison.
    public static func isNewer(_ a: String, than b: String) -> Bool {
        compare(a, b) > 0
    }

    public static func compare(_ a: String, _ b: String) -> Int {
        let left = ParsedVersion(a)
        let right = ParsedVersion(b)
        let coreOrder = compareCore(left.core, right.core)
        if coreOrder != 0 { return coreOrder }
        switch (left.prerelease.isEmpty, right.prerelease.isEmpty) {
        case (true, true): return 0
        case (true, false): return 1
        case (false, true): return -1
        default: return comparePrerelease(left.prerelease, right.prerelease)
        }
    }

    private struct ParsedVersion {
        let core: [String]
        let prerelease: [String]

        init(_ raw: String) {
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let plus = text.firstIndex(of: "+") {
                text = String(text[..<plus])
            }
            let corePart: String
            let prereleasePart: String?
            if let dash = text.firstIndex(of: "-") {
                corePart = String(text[..<dash])
                let rest = String(text[text.index(after: dash)...])
                prereleasePart = rest.isEmpty ? nil : rest
            } else {
                corePart = text
                prereleasePart = nil
            }
            core = corePart.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            prerelease = prereleasePart?
                .split(separator: ".", omittingEmptySubsequences: false)
                .map(String.init) ?? []
        }
    }

    private static func compareCore(_ a: [String], _ b: [String]) -> Int {
        let count = max(a.count, b.count)
        guard count > 0 else { return 0 }
        for index in 0..<count {
            let left = index < a.count ? a[index] : "0"
            let right = index < b.count ? b[index] : "0"
            if isNumeric(left) && isNumeric(right) {
                let order = compareNumeric(left, right)
                if order != 0 { return order }
            } else {
                let order = left.compare(right)
                if order != .orderedSame {
                    return order == .orderedAscending ? -1 : 1
                }
            }
        }
        return 0
    }

    private static func comparePrerelease(_ a: [String], _ b: [String]) -> Int {
        let count = max(a.count, b.count)
        for index in 0..<count {
            let left = index < a.count ? a[index] : nil
            let right = index < b.count ? b[index] : nil
            guard let left else { return -1 }
            guard let right else { return 1 }
            let leftNumeric = isNumeric(left)
            let rightNumeric = isNumeric(right)
            if leftNumeric && rightNumeric {
                let order = compareNumeric(left, right)
                if order != 0 { return order }
            } else if leftNumeric != rightNumeric {
                return leftNumeric ? -1 : 1
            } else {
                let order = left.compare(right)
                if order != .orderedSame {
                    return order == .orderedAscending ? -1 : 1
                }
            }
        }
        return 0
    }

    private static func isNumeric(_ segment: String) -> Bool {
        !segment.isEmpty && segment.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func compareNumeric(_ a: String, _ b: String) -> Int {
        let left = normalizedDigits(a)
        let right = normalizedDigits(b)
        if left.count != right.count {
            return left.count < right.count ? -1 : 1
        }
        if left == right { return 0 }
        return left < right ? -1 : 1
    }

    private static func normalizedDigits(_ segment: String) -> String {
        let trimmed = segment.drop { $0 == "0" }
        return trimmed.isEmpty ? "0" : String(trimmed)
    }
}
