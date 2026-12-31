import AppKit
import Foundation

/// One installed application that the system reports as able to open a web
/// link. The list is discovered from the system; no browser is named in code.
public struct BrowserHandler: Identifiable, Hashable, Sendable {
    /// Stable value stored in preferences: the bundle identifier, or the
    /// standardized application path when a bundle has no identifier.
    public let identifier: String
    /// Name read from the application bundle or file system.
    public let name: String
    public let applicationURL: URL

    public init(identifier: String, name: String, applicationURL: URL) {
        self.identifier = identifier
        self.name = name
        self.applicationURL = applicationURL
    }

    public var id: String { identifier }
}

/// Discovers URL handlers from the system and normalizes them into a stable,
/// sorted catalog. Pure construction (`makeHandlers`) is injectable so checks
/// never touch Launch Services or open a browser.
public enum BrowserCatalog {
    /// Neutral HTTPS link used only to ask the system which applications can
    /// open web links. It is never opened by discovery.
    public static let probeURL: URL = {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "example.com"
        return components.url ?? URL(fileURLWithPath: "/")
    }()

    public static func normalize(_ identifier: String) -> String {
        identifier.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Builds the browser list from candidate application bundles in the
    /// order the system supplied, deduplicated and sorted by display name.
    /// The display name and bundle identifier come from closures so tests can
    /// provide deterministic metadata.
    public static func makeHandlers(
        applicationURLs: [URL],
        displayName: (URL) -> String?,
        bundleIdentifier: (URL) -> String?
    ) -> [BrowserHandler] {
        var unique: [String: BrowserHandler] = [:]
        for rawURL in applicationURLs {
            let url = rawURL.standardizedFileURL
            guard url.pathExtension.lowercased() == "app" else { continue }
            let bundleID = bundleIdentifier(url)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let identifier = bundleID.isEmpty ? url.path : bundleID
            guard unique[identifier] == nil else { continue }
            let discovered = displayName(url)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallback = url.deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let name = discovered.isEmpty ? fallback : discovered
            guard !name.isEmpty else { continue }
            unique[identifier] = BrowserHandler(
                identifier: identifier,
                name: name,
                applicationURL: url
            )
        }
        return unique.values.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            if order == .orderedSame {
                return lhs.identifier < rhs.identifier
            }
            return order == .orderedAscending
        }
    }

    /// Available web-link handlers reported by the running system. The order
    /// returned by the system is a suitability order; the catalog then sorts
    /// by name for a predictable picker.
    @MainActor
    public static func available(opening url: URL = BrowserCatalog.probeURL) -> [BrowserHandler] {
        let urls = NSWorkspace.shared.urlsForApplications(toOpen: url)
        return makeHandlers(
            applicationURLs: urls,
            displayName: { applicationURL in
                if let bundle = Bundle(url: applicationURL) {
                    if let display = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                       !display.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return display
                    }
                    if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
                       !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return name
                    }
                }
                let display = FileManager.default.displayName(atPath: applicationURL.path)
                return display.isEmpty ? nil : display
            },
            bundleIdentifier: { applicationURL in
                Bundle(url: applicationURL)?.bundleIdentifier
            }
        )
    }
}

/// Where a web link should be opened. Nothing here grants any new permission:
/// opening a URL in a chosen handler is the same action as opening it in the
/// system default handler, only routed to the user's preferred app.
public enum BrowserDestination: Equatable, Sendable {
    case systemDefault
    case application(BrowserHandler)
}

public enum BrowserRouter {
    /// Resolves a persisted preference against the handlers discovered right
    /// now. Empty, unknown and stale identifiers fall back to the system
    /// default instead of guessing or hardcoding an application.
    public static func destination(
        preferredIdentifier: String,
        handlers: [BrowserHandler]
    ) -> BrowserDestination {
        let wanted = BrowserCatalog.normalize(preferredIdentifier)
        guard !wanted.isEmpty,
              let handler = handlers.first(where: { $0.identifier == wanted })
        else {
            return .systemDefault
        }
        return .application(handler)
    }
}

/// Opens a URL with the resolved destination. The system default path uses
/// `NSWorkspace.open`; a preferred handler uses the same open-URL request
/// targeted at that application URL. If the preferred app refuses the link the
/// request falls back to the system default so a stale or broken handler does
/// not make URL opening fail.
@MainActor
public enum BrowserOpen {
    public static func open(
        url: URL,
        preferredIdentifier: String,
        handlers: [BrowserHandler],
        usingSystem: ((URL) -> Bool)? = nil,
        usingApplication: ((URL, URL) async -> Bool)? = nil
    ) async -> Bool {
        let openWithSystem: (URL) -> Bool = usingSystem ?? { link in
            NSWorkspace.shared.open(link)
        }
        let openWithApplication: (URL, URL) async -> Bool = usingApplication ?? { link, applicationURL in
            await openWithWorkspace(url: link, applicationURL: applicationURL)
        }
        switch BrowserRouter.destination(preferredIdentifier: preferredIdentifier, handlers: handlers) {
        case .systemDefault:
            return openWithSystem(url)
        case .application(let handler):
            if await openWithApplication(url, handler.applicationURL) {
                return true
            }
            return openWithSystem(url)
        }
    }

    private static func openWithWorkspace(url: URL, applicationURL: URL) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open(
                [url],
                withApplicationAt: applicationURL,
                configuration: configuration
            ) { app, error in
                continuation.resume(returning: app != nil && error == nil)
            }
        }
    }
}
