import Foundation

/// One entry of a Safari content blocker JSON list (WebKit `WKContentRuleList` format).
public struct ContentBlockerRule: Codable, Hashable, Sendable {
    public struct Trigger: Codable, Hashable, Sendable {
        public var urlFilter: String
        public var urlFilterIsCaseSensitive: Bool?
        public var ifDomain: [String]?
        public var unlessDomain: [String]?
        public var resourceType: [String]?
        public var loadType: [String]?
        public var loadContext: [String]?

        public init(urlFilter: String) { self.urlFilter = urlFilter }

        enum CodingKeys: String, CodingKey {
            case urlFilter = "url-filter"
            case urlFilterIsCaseSensitive = "url-filter-is-case-sensitive"
            case ifDomain = "if-domain"
            case unlessDomain = "unless-domain"
            case resourceType = "resource-type"
            case loadType = "load-type"
            case loadContext = "load-context"
        }
    }

    public struct Action: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case block
            case cssDisplayNone = "css-display-none"
            case ignorePreviousRules = "ignore-previous-rules"
        }
        public var type: Kind
        public var selector: String?

        public init(type: Kind, selector: String? = nil) {
            self.type = type
            self.selector = selector
        }
    }

    public var trigger: Trigger
    public var action: Action

    public init(trigger: Trigger, action: Action) {
        self.trigger = trigger
        self.action = action
    }

    /// Safari matches `if-domain` entries exactly unless prefixed with `*`.
    public static func safariDomains(_ domains: [String]) -> [String] {
        domains.map { "*" + $0 }
    }

    /// Rules that disable all blocking on the given sites. Appended to every shard
    /// at load time so allowlist changes never require re-converting filter lists.
    public static func allowlistRules(for domains: [String]) -> [ContentBlockerRule] {
        let valid = domains.map(Domain.normalize).filter(Domain.isValidHostname)
        guard !valid.isEmpty else { return [] }
        var trigger = Trigger(urlFilter: ".*")
        trigger.ifDomain = safariDomains(Array(Set(valid)).sorted())
        return [ContentBlockerRule(trigger: trigger, action: Action(type: .ignorePreviousRules))]
    }

    /// The rules as compact JSON with sorted keys and unescaped slashes: byte for byte what
    /// `JSONEncoder` with `[.withoutEscapingSlashes, .sortedKeys]` writes, several times faster.
    public static func encode(_ rules: [ContentBlockerRule]) throws -> Data {
        // Large lists are written in parallel pieces, then joined.
        let pieces = concurrentPieces(count: rules.count, pieceSize: 8192) { range in
            var out: [UInt8] = []
            out.reserveCapacity(range.count * 128)
            for i in range {
                if i > 0 { out.append(UInt8(ascii: ",")) }
                rules[i].writeJSON(to: &out)
            }
            return out
        }
        var data = Data(capacity: pieces.reduce(2) { $0 + $1.count })
        data.append(UInt8(ascii: "["))
        for piece in pieces { data.append(contentsOf: piece) }
        data.append(UInt8(ascii: "]"))
        return data
    }

    /// Keys in sorted order, as `.sortedKeys` emits them; nil fields are left out.
    private func writeJSON(to out: inout [UInt8]) {
        out.append(contentsOf: #"{"action":{"#.utf8)
        if let selector = action.selector {
            out.append(contentsOf: #""selector":"#.utf8)
            JSONText.appendString(selector, to: &out)
            out.append(UInt8(ascii: ","))
        }
        out.append(contentsOf: #""type":"#.utf8)
        JSONText.appendString(action.type.rawValue, to: &out)
        out.append(contentsOf: #"},"trigger":{"#.utf8)
        var first = true
        func key(_ name: StaticString) {
            if !first { out.append(UInt8(ascii: ",")) }
            first = false
            out.append(UInt8(ascii: "\""))
            out.append(contentsOf: UnsafeBufferPointer(start: name.utf8Start, count: name.utf8CodeUnitCount))
            out.append(contentsOf: #"":"#.utf8)
        }
        func array(_ name: StaticString, _ values: [String]?) {
            guard let values else { return }
            key(name)
            JSONText.appendStrings(values, to: &out)
        }
        array("if-domain", trigger.ifDomain)
        array("load-context", trigger.loadContext)
        array("load-type", trigger.loadType)
        array("resource-type", trigger.resourceType)
        array("unless-domain", trigger.unlessDomain)
        key("url-filter")
        JSONText.appendString(trigger.urlFilter, to: &out)
        if let caseSensitive = trigger.urlFilterIsCaseSensitive {
            key("url-filter-is-case-sensitive")
            out.append(contentsOf: (caseSensitive ? "true" : "false").utf8)
        }
        out.append(contentsOf: "}}".utf8)
    }
}

enum JSONText {
    private static let hex: [UInt8] = Array("0123456789abcdef".utf8)

    /// Appends `values` as a JSON array of strings.
    static func appendStrings(_ values: [String], to out: inout [UInt8]) {
        out.append(UInt8(ascii: "["))
        for (i, value) in values.enumerated() {
            if i > 0 { out.append(UInt8(ascii: ",")) }
            appendString(value, to: &out)
        }
        out.append(UInt8(ascii: "]"))
    }

    /// Appends `string` as a JSON string literal, escaped as `JSONEncoder` escapes it with
    /// `.withoutEscapingSlashes`: quote, backslash and control characters only.
    static func appendString(_ string: String, to out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        var string = string
        string.withUTF8 { bytes in
            var start = 0
            for (i, byte) in bytes.enumerated() where byte < 0x20 || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") {
                out.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[start..<i]))
                start = i + 1
                out.append(UInt8(ascii: "\\"))
                switch byte {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"): out.append(byte)
                case 0x08: out.append(UInt8(ascii: "b"))
                case 0x0C: out.append(UInt8(ascii: "f"))
                case 0x0A: out.append(UInt8(ascii: "n"))
                case 0x0D: out.append(UInt8(ascii: "r"))
                case 0x09: out.append(UInt8(ascii: "t"))
                default:
                    out.append(contentsOf: "u00".utf8)
                    out.append(hex[Int(byte >> 4)])
                    out.append(hex[Int(byte & 0xF)])
                }
            }
            out.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[start...]))
        }
        out.append(UInt8(ascii: "\""))
    }
}
