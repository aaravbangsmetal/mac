import Foundation

/// A rectangle in viewport CSS pixels.
public struct DOMRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(x: Double = 0, y: Double = 0, w: Double = 0, h: Double = 0) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

/// One actionable element from a DOM snapshot.
///
/// Decoding accepts the extension's nested `rect` shape as well as flat
/// `x`/`y`/`w`/`h` fields so tests and future producers can use either.
public struct DOMElement: Codable, Equatable, Sendable {
    public var ref: Int
    public var role: String
    public var name: String
    public var value: String?
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double
    public var visible: Bool
    public var disabled: Bool
    public var tag: String
    public var type: String?
    /// Set for fields whose value must never be read or typed into (passwords).
    public var secure: Bool?
    /// Set for password, one-time-code and other fields actions must not touch.
    public var protectedField: Bool?

    public init(
        ref: Int,
        role: String,
        name: String = "",
        value: String? = nil,
        x: Double = 0,
        y: Double = 0,
        w: Double = 0,
        h: Double = 0,
        visible: Bool = true,
        disabled: Bool = false,
        tag: String = "",
        type: String? = nil,
        secure: Bool? = nil,
        protectedField: Bool? = nil
    ) {
        self.ref = ref
        self.role = role
        self.name = name
        self.value = value
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.visible = visible
        self.disabled = disabled
        self.tag = tag
        self.type = type
        self.secure = secure
        self.protectedField = protectedField
    }

    /// True when the field must never be read or acted on by a page action.
    public var isProtected: Bool {
        secure == true || protectedField == true
    }

    public var rect: DOMRect {
        DOMRect(x: x, y: y, w: w, h: h)
    }

    private enum CodingKeys: String, CodingKey {
        case ref
        case role
        case name
        case value
        case rect
        case x
        case y
        case w
        case h
        case visible
        case disabled
        case tag
        case type
        case secure
        case protectedField = "protected"
        case enabled
    }

    private enum RectKeys: String, CodingKey {
        case x
        case y
        case w
        case h
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ref = try container.decode(Int.self, forKey: .ref)
        role = try container.decodeIfPresent(String.self, forKey: .role) ?? "control"
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        value = try container.decodeIfPresent(String.self, forKey: .value)
        visible = try container.decodeIfPresent(Bool.self, forKey: .visible) ?? true
        if let rawDisabled = try container.decodeIfPresent(Bool.self, forKey: .disabled) {
            disabled = rawDisabled
        } else if let enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) {
            disabled = !enabled
        } else {
            disabled = false
        }
        tag = try container.decodeIfPresent(String.self, forKey: .tag) ?? ""
        type = try container.decodeIfPresent(String.self, forKey: .type)
        secure = try container.decodeIfPresent(Bool.self, forKey: .secure)
        protectedField = try container.decodeIfPresent(Bool.self, forKey: .protectedField)
        if let nested = try? container.nestedContainer(keyedBy: RectKeys.self, forKey: .rect) {
            x = try nested.decodeIfPresent(Double.self, forKey: .x) ?? 0
            y = try nested.decodeIfPresent(Double.self, forKey: .y) ?? 0
            w = try nested.decodeIfPresent(Double.self, forKey: .w) ?? 0
            h = try nested.decodeIfPresent(Double.self, forKey: .h) ?? 0
        } else {
            x = try container.decodeIfPresent(Double.self, forKey: .x) ?? 0
            y = try container.decodeIfPresent(Double.self, forKey: .y) ?? 0
            w = try container.decodeIfPresent(Double.self, forKey: .w) ?? 0
            h = try container.decodeIfPresent(Double.self, forKey: .h) ?? 0
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ref, forKey: .ref)
        try container.encode(role, forKey: .role)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(value, forKey: .value)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        try container.encode(w, forKey: .w)
        try container.encode(h, forKey: .h)
        try container.encode(visible, forKey: .visible)
        try container.encode(disabled, forKey: .disabled)
        try container.encode(tag, forKey: .tag)
        try container.encodeIfPresent(type, forKey: .type)
        try container.encodeIfPresent(secure, forKey: .secure)
        try container.encodeIfPresent(protectedField, forKey: .protectedField)
    }
}

/// The page state returned by the extension's `snapshot` command.
///
/// Decoding accepts the extension's nested `viewport` object as well as flat
/// `viewportWidth`/`viewportHeight`/`scrollX`/`scrollY`/`dpr` fields.
public struct DOMSnapshot: Codable, Equatable, Sendable {
    public var url: String
    public var title: String
    public var viewportWidth: Double
    public var viewportHeight: Double
    public var scrollX: Double
    public var scrollY: Double
    public var dpr: Double
    public var selection: String
    public var elements: [DOMElement]
    public var text: String
    /// Opaque identity of the tab this snapshot was taken on.
    public var tabId: Int?
    /// Opaque identity of the document load this snapshot came from.
    public var documentId: String?
    /// Increments per snapshot and after every action; refs belong to one value.
    public var snapshotId: Int

    public init(
        url: String = "",
        title: String = "",
        viewportWidth: Double = 0,
        viewportHeight: Double = 0,
        scrollX: Double = 0,
        scrollY: Double = 0,
        dpr: Double = 1,
        selection: String = "",
        elements: [DOMElement] = [],
        text: String = "",
        tabId: Int? = nil,
        documentId: String? = nil,
        snapshotId: Int = 0
    ) {
        self.url = url
        self.title = title
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.dpr = dpr
        self.selection = selection
        self.elements = elements
        self.text = text
        self.tabId = tabId
        self.documentId = documentId
        self.snapshotId = snapshotId
    }

    /// Identity usable for actions, present when the extension sent tab and
    /// document ids with the snapshot.
    public var identity: BrowserIdentity? {
        guard let tabId, let documentId, !documentId.isEmpty else { return nil }
        return BrowserIdentity(tabId: tabId, documentId: documentId, snapshotId: snapshotId)
    }

    private enum CodingKeys: String, CodingKey {
        case url
        case title
        case viewport
        case viewportWidth
        case viewportHeight
        case scrollX
        case scrollY
        case dpr
        case selection
        case elements
        case text
        case tabId
        case documentId
        case snapshotId
    }

    private enum ViewportKeys: String, CodingKey {
        case width
        case height
        case scrollX
        case scrollY
        case dpr
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        if let viewport = try? container.nestedContainer(keyedBy: ViewportKeys.self, forKey: .viewport) {
            viewportWidth = try viewport.decodeIfPresent(Double.self, forKey: .width) ?? 0
            viewportHeight = try viewport.decodeIfPresent(Double.self, forKey: .height) ?? 0
            scrollX = try viewport.decodeIfPresent(Double.self, forKey: .scrollX) ?? 0
            scrollY = try viewport.decodeIfPresent(Double.self, forKey: .scrollY) ?? 0
            dpr = try viewport.decodeIfPresent(Double.self, forKey: .dpr) ?? 1
        } else {
            viewportWidth = try container.decodeIfPresent(Double.self, forKey: .viewportWidth) ?? 0
            viewportHeight = try container.decodeIfPresent(Double.self, forKey: .viewportHeight) ?? 0
            scrollX = try container.decodeIfPresent(Double.self, forKey: .scrollX) ?? 0
            scrollY = try container.decodeIfPresent(Double.self, forKey: .scrollY) ?? 0
            dpr = try container.decodeIfPresent(Double.self, forKey: .dpr) ?? 1
        }
        selection = try container.decodeIfPresent(String.self, forKey: .selection) ?? ""
        elements = try container.decodeIfPresent([DOMElement].self, forKey: .elements) ?? []
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        tabId = try container.decodeIfPresent(Int.self, forKey: .tabId)
        documentId = try container.decodeIfPresent(String.self, forKey: .documentId)
        if let id = documentId, id.isEmpty {
            documentId = nil
        }
        snapshotId = try container.decodeIfPresent(Int.self, forKey: .snapshotId) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(title, forKey: .title)
        try container.encode(viewportWidth, forKey: .viewportWidth)
        try container.encode(viewportHeight, forKey: .viewportHeight)
        try container.encode(scrollX, forKey: .scrollX)
        try container.encode(scrollY, forKey: .scrollY)
        try container.encode(dpr, forKey: .dpr)
        try container.encode(selection, forKey: .selection)
        try container.encode(elements, forKey: .elements)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(tabId, forKey: .tabId)
        try container.encodeIfPresent(documentId, forKey: .documentId)
        try container.encode(snapshotId, forKey: .snapshotId)
    }
}

/// Renders a snapshot as compact text for the engine and model.
///
/// Page content is untrusted: names and values are collapsed to one line and
/// quoted, visible text lines that begin with `#` are prefixed with `\` so they
/// can never be mistaken for an element reference, and secure values are never
/// printed.
public enum DOMFormatter {
    public static func format(_ snapshot: DOMSnapshot, limit: Int = 60, textLimit: Int = 1200) -> String {
        var lines: [String] = []

        let title = singleLine(snapshot.title, limit: 160)
        let url = singleLine(snapshot.url, limit: 320)
        if title.isEmpty && url.isEmpty {
            lines.append("Page: (untitled)")
        } else if title.isEmpty {
            lines.append("Page: \(url)")
        } else if url.isEmpty {
            lines.append("Page: \(title)")
        } else {
            lines.append("Page: \(title) — \(url)")
        }

        let elementLimit = max(0, limit)
        let shown = Array(snapshot.elements.prefix(elementLimit))
        for element in shown {
            lines.append(elementLine(element))
        }
        if snapshot.elements.count > shown.count {
            let remaining = snapshot.elements.count - shown.count
            lines.append("... and \(remaining) more element\(remaining == 1 ? "" : "s")")
        }

        let textLines = visibleTextLines(snapshot.text, limit: max(0, textLimit))
        if !textLines.isEmpty {
            lines.append("Visible text:")
            lines.append(contentsOf: textLines)
        }
        return lines.joined(separator: "\n")
    }

    private static func elementLine(_ element: DOMElement) -> String {
        var line = "#\(element.ref) \(singleLine(element.role, limit: 40))"
        let name = singleLine(element.name, limit: 120)
        if !name.isEmpty {
            line += " \"\(escaped(name))\""
        }
        if element.isProtected {
            line += element.secure == true ? " (secure, value hidden)" : " (protected, value hidden)"
        } else if let value = element.value {
            let shown = singleLine(value, limit: 120)
            line += " value \"\(escaped(shown))\""
        }
        let x = Int(element.x.rounded())
        let y = Int(element.y.rounded())
        let w = Int(element.w.rounded())
        let h = Int(element.h.rounded())
        line += " @ \(x),\(y) \(w)x\(h)"
        if !element.visible {
            line += " hidden"
        }
        if element.disabled {
            line += " disabled"
        }
        return line
    }

    private static func escaped(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        for character in value {
            switch character {
            case "\\":
                result += "\\\\"
            case "\"":
                result += "\\\""
            default:
                result.append(character)
            }
        }
        return result
    }

    /// Collapses whitespace and control characters to single spaces and caps
    /// the length. `limit <= 0` returns the whole collapsed string.
    private static func singleLine(_ raw: String, limit: Int) -> String {
        var result = ""
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                if !result.isEmpty {
                    pendingSpace = true
                }
                continue
            }
            if CharacterSet.whitespaces.contains(scalar) {
                if !result.isEmpty {
                    pendingSpace = true
                }
                continue
            }
            if pendingSpace {
                result.append(" ")
                pendingSpace = false
            }
            result.unicodeScalars.append(scalar)
        }
        guard limit > 0, result.count > limit else {
            return result
        }
        let end = result.index(result.startIndex, offsetBy: max(0, limit - 3))
        return String(result[..<end]) + "..."
    }

    private static func visibleTextLines(_ raw: String, limit: Int) -> [String] {
        guard limit > 0 else {
            return []
        }
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines: [String] = []
        var budget = limit
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            if budget <= 0 {
                break
            }
            var line = singleLine(String(rawLine), limit: 0)
            if line.isEmpty {
                continue
            }
            if line.hasPrefix("#") {
                line = "\\" + line
            }
            if line.count > budget {
                if budget > 3 {
                    let end = line.index(line.startIndex, offsetBy: budget - 3)
                    line = String(line[..<end]) + "..."
                } else {
                    let end = line.index(line.startIndex, offsetBy: budget)
                    line = String(line[..<end])
                }
                budget = 0
                lines.append(line)
                break
            }
            budget -= line.count
            lines.append(line)
        }
        return lines
    }
}
