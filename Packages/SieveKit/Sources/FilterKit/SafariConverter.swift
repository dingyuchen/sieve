import Foundation

/// Rules that apply across every shard: Safari evaluates each content blocker
/// independently, so an exception in one list must be copied into all of them.
public struct GlobalExceptions: Sendable {
    public var network: [NetworkRule] = []
    /// selector → domains where hiding is disabled. Empty set = disabled everywhere.
    public var cosmetic: [String: Set<String>] = [:]

    public init() {}

    public mutating func add(_ rule: NetworkRule) { network.append(rule) }

    public mutating func add(_ rule: CosmeticRule) {
        precondition(rule.isException)
        if rule.domains.include.isEmpty {
            cosmetic[rule.selector] = []  // generic exception wins
        } else if cosmetic[rule.selector] != [] {
            cosmetic[rule.selector, default: []].formUnion(rule.domains.include)
        }
    }

    func isDisabledEverywhere(_ selector: String) -> Bool { cosmetic[selector] == [] }
    func disabledDomains(for selector: String) -> Set<String> { cosmetic[selector] ?? [] }
}

public struct SafariConversionResult: Sendable {
    public var rules: [ContentBlockerRule]
    /// Rules dropped because they cannot be expressed in Safari's format.
    public var skipped: Int
    /// Rules dropped because the shard hit the rule limit.
    public var truncated: Int
}

/// Converts IR rules into a single ordered Safari content blocker list.
///
/// Order matters: `ignore-previous-rules` only cancels rules that appear earlier.
///   1. network blocks          4. domain-specific cosmetic   7. `$document` allowlists
///   2. network exceptions      5. `$elemhide` exceptions
///   3. generic cosmetic        6. `$important` blocks
/// Cosmetic rules come after network exceptions so `@@||site^` does not unhide elements.
public struct SafariConverter: Sendable {
    public var maxRules: Int
    /// How many selectors to combine into one `css-display-none` rule.
    public var selectorsPerRule: Int

    /// Safari allows 150k rules per content blocker; leave room for the user allowlist.
    public init(maxRules: Int = 149_000, selectorsPerRule: Int = 250) {
        self.maxRules = maxRules
        self.selectorsPerRule = selectorsPerRule
    }

    /// Exception rules in Safari's format. They are the same in every shard, so they are
    /// converted once and passed to `convert` for each shard.
    public struct ConvertedExceptions: Sendable {
        var network: [ContentBlockerRule] = []
        var cosmetic: [ContentBlockerRule] = []
        var document: [ContentBlockerRule] = []
        /// Exceptions Safari can't express.
        public var skipped = 0
    }

    public func convertExceptions(_ exceptions: GlobalExceptions) -> ConvertedExceptions {
        var result = ConvertedExceptions()
        for rule in exceptions.network {
            let scope = rule.exceptionScope
            if scope.isSuperset(of: .document) {
                if let r = convertDocumentException(rule) { result.document.append(r) } else { result.skipped += 1 }
                continue
            }
            if scope.contains(.network) {
                if let r = convertNetwork(rule) { result.network.append(r) } else { result.skipped += 1 }
            }
            if scope.contains(.cosmetic) {
                if let r = convertCosmeticException(rule) { result.cosmetic.append(r) } else { result.skipped += 1 }
            }
        }
        return result
    }

    public func convert(network: [NetworkRule], cosmetic: [CosmeticRule], exceptions: GlobalExceptions) -> SafariConversionResult {
        convert(network: network, cosmetic: cosmetic, exceptions: exceptions, converted: convertExceptions(exceptions))
    }

    /// `converted` must come from `convertExceptions(exceptions)`.
    public func convert(network: [NetworkRule], cosmetic: [CosmeticRule], exceptions: GlobalExceptions,
                        converted: ConvertedExceptions) -> SafariConversionResult {
        var skipped = converted.skipped
        var blocks: [ContentBlockerRule] = []
        var importantBlocks: [ContentBlockerRule] = []
        let networkExceptions = converted.network
        let cosmeticExceptions = converted.cosmetic
        let documentExceptions = converted.document

        // Each rule converts on its own, so large shards convert in parallel pieces.
        let blocking = network.filter { !$0.isException }
        let pieceSize = 8192
        let pieces = concurrentMap((blocking.count + pieceSize - 1) / pieceSize) { piece in
            blocking[(piece * pieceSize)..<min(blocking.count, (piece + 1) * pieceSize)].map(convertNetwork)
        }
        for (rule, converted) in zip(blocking, pieces.joined()) {
            guard let converted else { skipped += 1; continue }
            if rule.isImportant { importantBlocks.append(converted) } else { blocks.append(converted) }
        }

        let (generic, specific, cosmeticSkipped) = convertCosmetic(cosmetic, exceptions: exceptions)
        skipped += cosmeticSkipped

        // Exceptions are never truncated; blocking rules give way in reverse priority.
        let fixed = networkExceptions.count + cosmeticExceptions.count + documentExceptions.count
        var budget = max(0, maxRules - fixed)
        var truncated = 0
        func take(_ rules: [ContentBlockerRule]) -> [ContentBlockerRule] {
            let kept = Array(rules.prefix(budget))
            truncated += rules.count - kept.count
            budget -= kept.count
            return kept
        }
        let keptImportant = take(importantBlocks)
        let keptBlocks = take(blocks)
        let keptGeneric = take(generic)
        let keptSpecific = take(specific)

        let ordered = keptBlocks + networkExceptions + keptGeneric + keptSpecific
            + cosmeticExceptions + keptImportant + documentExceptions
        return SafariConversionResult(rules: ordered, skipped: skipped, truncated: truncated)
    }

    // MARK: Network

    func convertNetwork(_ rule: NetworkRule) -> ContentBlockerRule? {
        let urlFilter: String?
        if rule.isRegex {
            urlFilter = SafariRegex.validateRegex(rule.pattern)
        } else {
            urlFilter = SafariRegex.fromPattern(rule.pattern)
        }
        guard let urlFilter else { return nil }
        var trigger = ContentBlockerRule.Trigger(urlFilter: urlFilter)
        if rule.matchCase { trigger.urlFilterIsCaseSensitive = true }
        if let third = rule.thirdParty { trigger.loadType = [third ? "third-party" : "first-party"] }
        applyDomains(rule.domains, to: &trigger)
        guard applyResourceTypes(rule, to: &trigger) else { return nil }
        let action: ContentBlockerRule.Action.Kind = rule.isException ? .ignorePreviousRules : .block
        return ContentBlockerRule(trigger: trigger, action: .init(type: action))
    }

    /// `@@||example.com^$document` → disable everything on pages of example.com.
    func convertDocumentException(_ rule: NetworkRule) -> ContentBlockerRule? {
        if let host = rule.plainHostPattern {
            var trigger = ContentBlockerRule.Trigger(urlFilter: ".*")
            trigger.ifDomain = ContentBlockerRule.safariDomains([host])
            return ContentBlockerRule(trigger: trigger, action: .init(type: .ignorePreviousRules))
        }
        if rule.pattern.isEmpty, !rule.domains.include.isEmpty {
            var trigger = ContentBlockerRule.Trigger(urlFilter: ".*")
            trigger.ifDomain = ContentBlockerRule.safariDomains(rule.domains.include)
            return ContentBlockerRule(trigger: trigger, action: .init(type: .ignorePreviousRules))
        }
        return nil
    }

    /// `@@||example.com^$elemhide`: cosmetic rules are triggered by the main
    /// document load, so ignoring previous rules for the document disables them.
    func convertCosmeticException(_ rule: NetworkRule) -> ContentBlockerRule? {
        var base = rule
        base.resourceTypes = []
        base.excludedResourceTypes = []
        guard var converted = convertNetwork(base) else { return nil }
        converted.trigger.resourceType = ["document"]
        converted.action = .init(type: .ignorePreviousRules)
        return converted
    }

    private func applyDomains(_ domains: DomainConstraint, to trigger: inout ContentBlockerRule.Trigger) {
        // Safari cannot combine if-domain and unless-domain. Including only the
        // permitted domains is the closest approximation (and what AdGuard does).
        if !domains.include.isEmpty {
            trigger.ifDomain = ContentBlockerRule.safariDomains(domains.include)
        } else if !domains.exclude.isEmpty {
            trigger.unlessDomain = ContentBlockerRule.safariDomains(domains.exclude)
        }
    }

    /// Resource types WebKit accepts on every iOS version we support (17+).
    static func safariTypes(for type: ResourceType) -> [String] {
        switch type {
        case .document, .subdocument: return ["document"]
        case .script: return ["script"]
        case .image: return ["image"]
        case .stylesheet: return ["style-sheet"]
        case .font: return ["font"]
        case .media: return ["media"]
        case .xmlhttprequest, .websocket, .other: return ["raw"]
        case .ping: return ["ping"]
        case .popup: return ["popup"]
        case .object: return []  // plugins do not exist on iOS
        }
    }

    /// Every name `safariTypes(for:)` returns, sorted.
    private static let sortedSafariTypes = Set(ResourceType.allCases.flatMap(safariTypes)).sorted()

    private func applyResourceTypes(_ rule: NetworkRule, to trigger: inout ContentBlockerRule.Trigger) -> Bool {
        var types = rule.resourceTypes
        if types.isEmpty && !rule.excludedResourceTypes.isEmpty {
            types = Set(ResourceType.allCases).subtracting([.popup, .document]).subtracting(rule.excludedResourceTypes)
        }
        if types.isEmpty { return true }
        // Safari's names in sorted order, without building and sorting a set per rule.
        var mask = 0
        for type in types {
            for name in Self.safariTypes(for: type) { mask |= 1 << Self.sortedSafariTypes.firstIndex(of: name)! }
        }
        if mask == 0 { return false }
        trigger.resourceType = Self.sortedSafariTypes.indices.filter { mask & (1 << $0) != 0 }.map { Self.sortedSafariTypes[$0] }
        if types == [.subdocument] { trigger.loadContext = ["child-frame"] }
        if types == [.document] { trigger.loadContext = ["top-frame"] }
        return true
    }

    // MARK: Cosmetic

    private func convertCosmetic(_ rules: [CosmeticRule], exceptions: GlobalExceptions)
        -> (generic: [ContentBlockerRule], specific: [ContentBlockerRule], skipped: Int)
    {
        var genericPlain: [String] = []
        var genericSeen = Set<String>()
        // Generic selectors that must not apply on some domains.
        var genericWithExclusions: [String: Set<String>] = [:]
        // Domain set (sorted, joined) → selectors.
        var specificByDomains: [String: (domains: [String], selectors: [String])] = [:]
        var skipped = 0

        for rule in rules where !rule.isException {
            let selector = rule.selector
            // WebKit drops a whole css-display-none rule if any grouped selector is
            // invalid, so reject obviously malformed selectors up front.
            guard Self.isPlausibleSelector(selector) else { skipped += 1; continue }
            if exceptions.isDisabledEverywhere(selector) { continue }
            let disabled = exceptions.disabledDomains(for: selector)
            if rule.domains.include.isEmpty {
                let excluded = disabled.union(rule.domains.exclude)
                if excluded.isEmpty {
                    if genericSeen.insert(selector).inserted { genericPlain.append(selector) }
                } else {
                    genericWithExclusions[selector, default: []].formUnion(excluded)
                }
            } else {
                // Excluded sub-domains of included domains cannot be expressed with if-domain;
                // drop excluded entries that are exact matches and keep the rest.
                let excluded = disabled.union(rule.domains.exclude)
                let domains = rule.domains.include.filter { !excluded.contains($0) }
                if domains.isEmpty { skipped += 1; continue }
                let key = domains.sorted().joined(separator: ",")
                specificByDomains[key, default: (domains.sorted(), [])].selectors.append(selector)
            }
        }

        var generic: [ContentBlockerRule] = []
        for chunk in stride(from: 0, to: genericPlain.count, by: selectorsPerRule) {
            let selectors = genericPlain[chunk..<min(chunk + selectorsPerRule, genericPlain.count)]
            generic.append(hideRule(selectors: Array(selectors), ifDomain: nil, unlessDomain: nil))
        }
        for (selector, excluded) in genericWithExclusions.sorted(by: { $0.key < $1.key }) {
            generic.append(hideRule(selectors: [selector], ifDomain: nil, unlessDomain: excluded.sorted()))
        }

        var specific: [ContentBlockerRule] = []
        for (_, entry) in specificByDomains.sorted(by: { $0.key < $1.key }) {
            let unique = Array(NSOrderedSet(array: entry.selectors)) as! [String]
            for chunk in stride(from: 0, to: unique.count, by: selectorsPerRule) {
                let selectors = unique[chunk..<min(chunk + selectorsPerRule, unique.count)]
                specific.append(hideRule(selectors: Array(selectors), ifDomain: entry.domains, unlessDomain: nil))
            }
        }
        return (generic, specific, skipped)
    }

    /// Cheap structural check: balanced brackets / parentheses / quotes, ASCII-safe.
    static func isPlausibleSelector(_ selector: String) -> Bool {
        var parens = 0, brackets = 0
        var quote: UInt8? = nil
        var escaped = false
        for c in selector.utf8 {
            // Skips the escaped character's first byte; the rest of a multi-byte one is never special.
            if escaped { escaped = false; continue }
            if c == UInt8(ascii: "\\") { escaped = true; continue }
            if let q = quote { if c == q { quote = nil }; continue }
            switch c {
            case UInt8(ascii: "\""), UInt8(ascii: "'"): quote = c
            case UInt8(ascii: "("): parens += 1
            case UInt8(ascii: ")"): parens -= 1; if parens < 0 { return false }
            case UInt8(ascii: "["): brackets += 1
            case UInt8(ascii: "]"): brackets -= 1; if brackets < 0 { return false }
            case UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: ";"): return false
            default: break
            }
        }
        return parens == 0 && brackets == 0 && quote == nil && !escaped
            && !selector.hasPrefix(",") && !selector.hasSuffix(",")
    }

    private func hideRule(selectors: [String], ifDomain: [String]?, unlessDomain: [String]?) -> ContentBlockerRule {
        var trigger = ContentBlockerRule.Trigger(urlFilter: ".*")
        trigger.ifDomain = ifDomain.map(ContentBlockerRule.safariDomains)
        trigger.unlessDomain = unlessDomain.map(ContentBlockerRule.safariDomains)
        return ContentBlockerRule(trigger: trigger, action: .init(type: .cssDisplayNone, selector: selectors.joined(separator: ", ")))
    }
}
