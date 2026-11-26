import Foundation

/// Converts ABP-style URL patterns into the restricted regex dialect accepted by
/// WebKit content blockers (no alternation, no `{n}` counts, no `\d`, ASCII only).
public enum SafariRegex {
    /// Matches `scheme://` plus any number of subdomains: the meaning of `||`.
    public static let domainAnchor = "^[^:]+://+([^/]+\\.)?"
    /// Any character ABP treats as a separator (`^`).
    public static let separator = "[^a-zA-Z0-9_.%-]"
    private static let separatorOrEnd = Array("(\(separator).*)?$".utf8)

    public static func fromPattern(_ pattern: String) -> String? {
        guard pattern.isASCIIOnly else { return nil }
        // ASCII only from here, so bytes and Characters are the same thing.
        var s = Array(pattern.utf8)[...]
        var out: [UInt8] = []
        out.reserveCapacity(s.count + 48)
        var anchoredEnd = false
        func hasSuffix(_ suffix: StaticString) -> Bool {
            out.count >= suffix.utf8CodeUnitCount
                && out.suffix(suffix.utf8CodeUnitCount).elementsEqual(UnsafeBufferPointer(start: suffix.utf8Start, count: suffix.utf8CodeUnitCount))
        }

        if s.starts(with: "||".utf8) {
            out.append(contentsOf: domainAnchor.utf8)
            s = s.dropFirst(2)
        } else if s.first == UInt8(ascii: "|") {
            out.append(UInt8(ascii: "^"))
            s = s.dropFirst()
        }
        if s.last == UInt8(ascii: "|") {
            anchoredEnd = true
            s = s.dropLast()
        }

        var idx = s.startIndex
        while idx < s.endIndex {
            let c = s[idx]
            let isLast = idx + 1 == s.endIndex
            switch c {
            case UInt8(ascii: "*"):
                if !hasSuffix(".*") { out.append(contentsOf: ".*".utf8) }
            case UInt8(ascii: "^"):
                if isLast && !anchoredEnd {
                    // Separator or end of the URL. Alternation is unavailable, so use an optional group.
                    out.append(contentsOf: separatorOrEnd)
                    anchoredEnd = true
                    idx = s.endIndex
                    continue
                }
                out.append(contentsOf: separator.utf8)
            case UInt8(ascii: "."), UInt8(ascii: "+"), UInt8(ascii: "?"), UInt8(ascii: "{"), UInt8(ascii: "}"),
                 UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: "\\"),
                 UInt8(ascii: "/"), UInt8(ascii: "$"), UInt8(ascii: "|"):
                out.append(UInt8(ascii: "\\"))
                out.append(c)
            default:
                out.append(c)
            }
            idx += 1
        }
        if anchoredEnd && !hasSuffix("$") { out.append(UInt8(ascii: "$")) }
        if out.starts(with: ".*".utf8) { out.removeFirst(2) }
        if hasSuffix(".*") { out.removeLast(2) }
        return out.isEmpty ? ".*" : String(decoding: out, as: UTF8.self)
    }

    /// Returns the regex unchanged if WebKit can compile it, otherwise nil.
    public static func validateRegex(_ regex: String) -> String? {
        guard !regex.isEmpty, regex.isASCIIOnly else { return nil }
        var escaped = false
        var inClass = false
        var previous: UInt8? = nil
        for c in regex.utf8 {
            if escaped {
                // Shorthand classes (\d, \w, \s, \b ...) and back-references are not supported.
                switch c {
                case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                    return nil
                default: break
                }
                escaped = false
                previous = c
                continue
            }
            switch c {
            case UInt8(ascii: "\\"): escaped = true
            case UInt8(ascii: "["): inClass = true
            case UInt8(ascii: "]"): inClass = false
            case UInt8(ascii: "|") where !inClass: return nil
            case UInt8(ascii: "{") where !inClass, UInt8(ascii: "}") where !inClass: return nil
            case UInt8(ascii: "?") where previous == UInt8(ascii: "("): return nil  // lookarounds / non-capturing groups
            default: break
            }
            previous = c
        }
        return escaped ? nil : regex
    }
}
