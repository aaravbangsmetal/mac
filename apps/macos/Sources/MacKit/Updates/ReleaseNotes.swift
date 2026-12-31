import Foundation

/// Reads release notes from the changelog and prepares short plain text for dialogs.
public enum ReleaseNotes {
    public static let maxChangelogLength = 2000
    public static let maxPlainTextLength = 600

    /// Returns the body under `## [version]` or `## version`, bounded to 2000 characters.
    public static func changelogSection(for version: String, from markdown: String) -> String? {
        let target = normalizeVersion(version)
        guard !target.isEmpty else { return nil }

        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var collecting = false
        var collected: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let heading = levelTwoHeading(trimmed) {
                if collecting { break }
                if headingVersion(heading) == target {
                    collecting = true
                }
                continue
            }
            guard collecting else { continue }
            if trimmed.hasPrefix("# ") { break }
            collected.append(line)
        }

        guard collecting else { return nil }
        while let first = collected.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            collected.removeFirst()
        }
        while let last = collected.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            collected.removeLast()
        }
        let section = collected.joined(separator: "\n")
        guard !section.isEmpty else { return nil }
        return truncate(section, limit: maxChangelogLength)
    }

    /// Flattens markdown into short plain text for the update dialog.
    public static func plainText(fromMarkdown markdown: String) -> String {
        var lines: [String] = []
        for rawLine in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            while line.hasPrefix("#") {
                line.removeFirst()
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if let stripped = stripBullet(line) { line = stripped }
            line = stripLinks(in: line)
            for marker in ["**", "__", "`"] {
                line = line.replacingOccurrences(of: marker, with: "")
            }
            line = stripAutolinks(in: line)
            line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !isHorizontalRule(line) else { continue }
            lines.append(line)
        }
        let text = lines.joined(separator: "\n")
        return truncate(text, limit: maxPlainTextLength)
    }

    private static func normalizeVersion(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            text = String(text[text.index(after: text.startIndex)..<close])
        }
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        return text
    }

    private static func levelTwoHeading(_ trimmedLine: String) -> String? {
        guard trimmedLine.hasPrefix("## ") else { return nil }
        return String(trimmedLine.dropFirst(3)).trimmingCharacters(in: .whitespaces)
    }

    private static func headingVersion(_ heading: String) -> String {
        let trimmed = heading.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[") {
            if let close = trimmed.firstIndex(of: "]") {
                let start = trimmed.index(after: trimmed.startIndex)
                return normalizeVersion(String(trimmed[start..<close]))
            }
        }
        let token = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? trimmed
        return normalizeVersion(token)
    }

    private static func stripBullet(_ line: String) -> String? {
        for prefix in ["- ", "* ", "+ "] where line.hasPrefix(prefix) {
            return String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        var index = line.startIndex
        while index < line.endIndex, line[index].isNumber {
            index = line.index(after: index)
        }
        if index > line.startIndex, index < line.endIndex, line[index] == "." || line[index] == ")" {
            let afterMarker = line.index(after: index)
            if afterMarker < line.endIndex, line[afterMarker] == " " {
                return String(line[line.index(after: afterMarker)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func stripLinks(in line: String) -> String {
        var result = ""
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            let isImage = character == "!"
            let bracketIndex: String.Index
            if isImage {
                let after = line.index(after: index)
                if after < line.endIndex, line[after] == "[" {
                    bracketIndex = after
                } else {
                    result.append(character)
                    index = line.index(after: index)
                    continue
                }
            } else if character == "[" {
                bracketIndex = index
            } else {
                result.append(character)
                index = line.index(after: index)
                continue
            }

            guard let closeBracket = line[bracketIndex...].firstIndex(of: "]") else {
                result.append(character)
                index = line.index(after: index)
                continue
            }
            let afterBracket = line.index(after: closeBracket)
            guard afterBracket < line.endIndex, line[afterBracket] == "(",
                  let closeParen = line[afterBracket...].firstIndex(of: ")") else {
                result.append(character)
                index = line.index(after: index)
                continue
            }

            let label = String(line[line.index(after: bracketIndex)..<closeBracket])
                .trimmingCharacters(in: .whitespaces)
            let lowered = label.lowercased()
            let isBareURL = lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
            if !isImage, !label.isEmpty, !isBareURL {
                result += label
            }
            index = line.index(after: closeParen)
        }
        return result
    }

    private static func stripAutolinks(in line: String) -> String {
        var result = ""
        var index = line.startIndex
        while index < line.endIndex {
            if line[index] == "<", let close = line[index...].firstIndex(of: ">") {
                let start = line.index(after: index)
                let inner = String(line[start..<close]).lowercased()
                if inner.hasPrefix("http://") || inner.hasPrefix("https://") || inner.hasPrefix("mailto:") {
                    index = line.index(after: close)
                    continue
                }
            }
            result.append(line[index])
            index = line.index(after: index)
        }
        return result
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let stripped = line.filter { $0 != " " && $0 != "\t" }
        guard !stripped.isEmpty else { return false }
        return stripped.allSatisfy { $0 == "-" || $0 == "*" || $0 == "_" }
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        let hardEnd = text.index(text.startIndex, offsetBy: limit - 1)
        var cut = text[..<hardEnd]
        if let boundary = cut.lastIndex(where: { $0 == "\n" || $0 == " " }), boundary > cut.startIndex {
            cut = cut[..<boundary]
        }
        let trimmed = cut.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(text.prefix(limit - 1)) + "…" : trimmed + "…"
    }
}
