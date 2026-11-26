import Foundation

public enum Domain {
    /// Lowercases, trims whitespace and a trailing dot.
    public static func normalize(_ raw: String) -> String {
        if raw.utf8.last != UInt8(ascii: "."), raw.utf8.allSatisfy(isNormalHostByte) { return raw }
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix(".") { s.removeLast() }
        return s
    }

    /// Bytes that neither trimming nor lowercasing changes.
    @inline(__always)
    private static func isNormalHostByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"):
            return true
        default:
            return false
        }
    }

    /// ASCII hostname check: letters, digits, `-`, `_` and dots; no empty labels.
    public static func isValidHostname(_ host: String) -> Bool {
        isValidHostname(utf8: host.utf8)
    }

    static func isValidHostname(utf8 host: some Collection<UInt8>) -> Bool {
        guard !host.isEmpty, host.count <= 253 else { return false }
        var labelLength = 0
        for byte in host {
            switch byte {
            case UInt8(ascii: "."):
                if labelLength == 0 { return false }
                labelLength = 0
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"):
                labelLength += 1
                if labelLength > 63 { return false }
            default:
                return false
            }
        }
        return labelLength > 0
    }

    public static func host(_ host: String, isOrIsSubdomainOf domain: String) -> Bool {
        if host == domain { return true }
        return host.hasSuffix(domain) && host.utf8.count > domain.utf8.count
            && host.utf8[host.utf8.index(host.utf8.endIndex, offsetBy: -domain.utf8.count - 1)] == UInt8(ascii: ".")
    }

    /// `a.b.example.com` → [`a.b.example.com`, `b.example.com`, `example.com`, `com`].
    public static func suffixes(of host: String) -> [Substring] {
        var result: [Substring] = [Substring(host)]
        var idx = host.startIndex
        while let dot = host[idx...].firstIndex(of: ".") {
            idx = host.index(after: dot)
            result.append(host[idx...])
        }
        return result
    }

    /// Parses `a.com,~b.com` (cosmetic) or `a.com|~b.com` (`$domain=`).
    /// Returns nil if the list contains entries we cannot represent (e.g. `example.*`, regexes).
    public static func parseList(_ raw: String, separator: Character) -> DomainConstraint? {
        var constraint = DomainConstraint()
        for part in raw.split(separator: separator) {
            var item = part.trimmingWhitespace()
            var negated = false
            if item.hasPrefix("~") { negated = true; item.removeFirst() }
            item = normalize(item)
            if item.isEmpty { continue }
            guard isValidHostname(item) else { return nil }
            if negated { constraint.exclude.append(item) } else { constraint.include.append(item) }
        }
        return constraint
    }
}
