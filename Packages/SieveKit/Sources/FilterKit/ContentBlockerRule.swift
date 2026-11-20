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
            case blockCookies = "block-cookies"
            case makeHTTPS = "make-https"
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

    public static func encode(_ rules: [ContentBlockerRule]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return try encoder.encode(rules)
    }
}
