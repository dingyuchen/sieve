import Foundation

/// Intermediate representation (IR) for filter rules.
///
/// Every filter list syntax (AdGuard / uBlock Origin / Adblock Plus) is parsed
/// into these types once. Each compiler (Safari content blocker JSON, Web
/// Extension advanced rules, DNS blocklist) then takes the subset it can express.

public enum ResourceType: String, CaseIterable, Codable, Sendable {
    case document, subdocument, script, image, stylesheet, font, media, object
    case xmlhttprequest, websocket, ping, popup, other
}

/// `example.com,~sub.example.com` style domain restrictions.
public struct DomainConstraint: Equatable, Hashable, Codable, Sendable {
    public var include: [String]
    public var exclude: [String]

    public init(include: [String] = [], exclude: [String] = []) {
        self.include = include
        self.exclude = exclude
    }

    public var isEmpty: Bool { include.isEmpty && exclude.isEmpty }

    /// Whether the constraint permits `host` (subdomains of listed domains match too).
    public func permits(host: String) -> Bool {
        if exclude.contains(where: { Domain.host(host, isOrIsSubdomainOf: $0) }) { return false }
        if include.isEmpty { return true }
        return include.contains(where: { Domain.host(host, isOrIsSubdomainOf: $0) })
    }
}

/// What an exception (`@@`) rule disables in addition to (or instead of) network blocking.
public struct ExceptionScope: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Normal network exception.
    public static let network = ExceptionScope(rawValue: 1 << 0)
    /// `$elemhide`, `$generichide`, `$specifichide`: disables cosmetic filtering.
    public static let cosmetic = ExceptionScope(rawValue: 1 << 1)
    /// `$jsinject`: disables scriptlets / JS injection.
    public static let scripts = ExceptionScope(rawValue: 1 << 2)
    /// `$document`: disables everything on the page.
    public static let document: ExceptionScope = [.network, .cosmetic, .scripts, .wholePage]
    /// Marker so `$document` differs from `network|cosmetic|scripts` given separately.
    public static let wholePage = ExceptionScope(rawValue: 1 << 3)
}

public struct NetworkRule: Equatable, Hashable, Sendable {
    /// The pattern part (without `@@` and `$options`). Either ABP syntax or `/regex/`.
    public var pattern: String
    public var isRegex: Bool = false
    public var isException: Bool = false
    public var exceptionScope: ExceptionScope = .network
    public var isImportant: Bool = false
    public var matchCase: Bool = false
    /// `nil` = any party, `true` = third-party only, `false` = first-party only.
    public var thirdParty: Bool? = nil
    /// Empty = all resource types.
    public var resourceTypes: Set<ResourceType> = []
    public var excludedResourceTypes: Set<ResourceType> = []
    public var domains = DomainConstraint()

    public init(pattern: String) { self.pattern = pattern }

    /// `||example.com^` → `example.com`. Returns nil for anything more complex.
    public var plainHostPattern: String? {
        guard !isRegex, pattern.hasPrefix("||") else { return nil }
        var host = pattern.dropFirst(2)
        if host.hasSuffix("^|") { host = host.dropLast(2) }
        else if host.hasSuffix("^") || host.hasSuffix("/") { host = host.dropLast() }
        let h = String(host).lowercased()
        return Domain.isValidHostname(h) ? h : nil
    }
}

public struct CosmeticRule: Equatable, Hashable, Sendable {
    public var selector: String
    public var domains = DomainConstraint()
    public var isException = false

    public init(selector: String, domains: DomainConstraint = .init(), isException: Bool = false) {
        self.selector = selector
        self.domains = domains
        self.isException = isException
    }
}

/// Rules that Safari content blockers cannot express. Executed by the Web Extension.
public struct AdvancedRule: Equatable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// `#$#selector { style }` and uBO `##selector:style(...)`.
        case css
        /// `#?#` procedural selectors such as `:has-text()`, `:upward()`, `:remove()`.
        case procedural
        /// `#%#//scriptlet('name', 'arg')` and uBO `##+js(name, arg)`.
        case scriptlet
        /// Raw `#%#javascript`. Only accepted from trusted (user) lists.
        case script
    }

    public var kind: Kind
    /// CSS text, procedural selector, scriptlet name or JS source.
    public var value: String
    public var args: [String]
    public var domains: DomainConstraint
    public var isException: Bool

    public init(kind: Kind, value: String, args: [String] = [], domains: DomainConstraint = .init(), isException: Bool = false) {
        self.kind = kind
        self.value = value
        self.args = args
        self.domains = domains
        self.isException = isException
    }

    /// Identity used to pair exceptions with the rules they cancel.
    public var matchKey: String { "\(kind.rawValue)\u{1}\(value)\u{1}\(args.joined(separator: "\u{2}"))" }
}

public enum ParsedRule: Equatable, Sendable {
    case network(NetworkRule)
    case cosmetic(CosmeticRule)
    case advanced(AdvancedRule)
    case unsupported(reason: String)
    case ignored  // blank lines, comments, list metadata
}
