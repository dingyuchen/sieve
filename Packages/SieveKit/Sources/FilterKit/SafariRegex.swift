import Foundation

/// Converts ABP-style URL patterns into the restricted regex dialect accepted by
/// WebKit content blockers (no alternation, no `{n}` counts, no `\d`, ASCII only).
public enum SafariRegex {
    /// Matches `scheme://` plus any number of subdomains: the meaning of `||`.
    public static let domainAnchor = "^[^:]+://+([^/]+\\.)?"
    /// Any character ABP treats as a separator (`^`).
    public static let separator = "[^a-zA-Z0-9_.%-]"

    public static func fromPattern(_ pattern: String) -> String? {
        guard pattern.allSatisfy(\.isASCII) else { return nil }
        var s = Substring(pattern)
        var out = ""
        var anchoredEnd = false

        if s.hasPrefix("||") {
            out = domainAnchor
            s = s.dropFirst(2)
        } else if s.hasPrefix("|") {
            out = "^"
            s = s.dropFirst()
        }
        if s.hasSuffix("|") {
            anchoredEnd = true
            s = s.dropLast()
        }

        var idx = s.startIndex
        while idx < s.endIndex {
            let c = s[idx]
            let isLast = s.index(after: idx) == s.endIndex
            switch c {
            case "*":
                if !out.hasSuffix(".*") { out += ".*" }
            case "^":
                if isLast && !anchoredEnd {
                    // Separator or end of the URL. Alternation is unavailable, so use an optional group.
                    out += "(\(separator).*)?$"
                    anchoredEnd = true
                    idx = s.endIndex
                    continue
                }
                out += separator
            case ".", "+", "?", "{", "}", "(", ")", "[", "]", "\\", "/", "$", "|":
                out += "\\" + String(c)
            default:
                out.append(c)
            }
            idx = s.index(after: idx)
        }
        if anchoredEnd && !out.hasSuffix("$") { out += "$" }
        if out.hasPrefix(".*") { out.removeFirst(2) }
        if out.hasSuffix(".*") { out.removeLast(2) }
        return out.isEmpty ? ".*" : out
    }

    /// Returns the regex unchanged if WebKit can compile it, otherwise nil.
    public static func validateRegex(_ regex: String) -> String? {
        guard !regex.isEmpty, regex.allSatisfy(\.isASCII) else { return nil }
        var escaped = false
        var inClass = false
        var previous: Character? = nil
        for c in regex {
            if escaped {
                // Shorthand classes (\d, \w, \s, \b ...) and back-references are not supported.
                if c.isLetter || c.isNumber { return nil }
                escaped = false
                previous = c
                continue
            }
            switch c {
            case "\\": escaped = true
            case "[": inClass = true
            case "]": inClass = false
            case "|" where !inClass: return nil
            case "{" where !inClass, "}" where !inClass: return nil
            case "?" where previous == "(": return nil  // lookarounds / non-capturing groups
            default: break
            }
            previous = c
        }
        return escaped ? nil : regex
    }
}
