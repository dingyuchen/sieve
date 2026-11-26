import Foundation

/// Advanced rules (scriptlets, CSS injection, procedural cosmetics) stored on disk
/// for the Safari Web Extension. The extension's native handler loads this file
/// once and answers "what applies to host X?" queries from the content script.
public struct AdvancedRuleSet: Codable, Sendable {
    public var rules: [AdvancedRule]
    /// Hosts where cosmetic rules are disabled (`$elemhide`, `$document`).
    public var cosmeticDisabledHosts: [String]
    /// Hosts where scriptlets/scripts are disabled (`$jsinject`, `$document`).
    public var scriptsDisabledHosts: [String]

    public init(rules: [AdvancedRule] = [], cosmeticDisabledHosts: [String] = [], scriptsDisabledHosts: [String] = []) {
        self.rules = rules
        self.cosmeticDisabledHosts = cosmeticDisabledHosts
        self.scriptsDisabledHosts = scriptsDisabledHosts
    }

    /// Compact JSON with sorted keys, so the same rules always give the same bytes: what
    /// `JSONEncoder` with `[.withoutEscapingSlashes, .sortedKeys]` writes, but faster.
    public func encoded() throws -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(rules.count * 160)
        func strings(_ values: [String]) {
            out.append(UInt8(ascii: "["))
            for (i, value) in values.enumerated() {
                if i > 0 { out.append(UInt8(ascii: ",")) }
                JSONText.appendString(value, to: &out)
            }
            out.append(UInt8(ascii: "]"))
        }
        out.append(contentsOf: #"{"cosmeticDisabledHosts":"#.utf8)
        strings(cosmeticDisabledHosts)
        out.append(contentsOf: #","rules":["#.utf8)
        for (i, rule) in rules.enumerated() {
            if i > 0 { out.append(UInt8(ascii: ",")) }
            out.append(contentsOf: #"{"args":"#.utf8)
            strings(rule.args)
            out.append(contentsOf: #","domains":{"exclude":"#.utf8)
            strings(rule.domains.exclude)
            out.append(contentsOf: #","include":"#.utf8)
            strings(rule.domains.include)
            out.append(contentsOf: #"},"isException":"#.utf8)
            out.append(contentsOf: (rule.isException ? "true" : "false").utf8)
            out.append(contentsOf: #","kind":"#.utf8)
            JSONText.appendString(rule.kind.rawValue, to: &out)
            out.append(contentsOf: #","value":"#.utf8)
            JSONText.appendString(rule.value, to: &out)
            out.append(UInt8(ascii: "}"))
        }
        out.append(contentsOf: #"],"scriptsDisabledHosts":"#.utf8)
        strings(scriptsDisabledHosts)
        out.append(UInt8(ascii: "}"))
        return Data(out)
    }

    public static func decode(_ data: Data) throws -> AdvancedRuleSet {
        try JSONDecoder().decode(AdvancedRuleSet.self, from: data)
    }
}

public struct ScriptletCall: Codable, Hashable, Sendable {
    public var name: String
    public var args: [String]
}

/// What the content script should apply on a page.
public struct AdvancedMatch: Codable, Equatable, Sendable {
    public var css: [String] = []
    public var procedural: [String] = []
    public var scriptlets: [ScriptletCall] = []
    public var scripts: [String] = []

    public init() {}
    public var isEmpty: Bool { css.isEmpty && procedural.isEmpty && scriptlets.isEmpty && scripts.isEmpty }
}

/// In-memory lookup structure keyed by domain.
public final class AdvancedRuleIndex: @unchecked Sendable {
    private let rules: [AdvancedRule]
    private var generic: [Int] = []
    private var byDomain: [String: [Int]] = [:]
    private var genericExceptions = Set<String>()
    private var exceptionsByDomain: [String: Set<String>] = [:]
    private let cosmeticDisabled: Set<String>
    private let scriptsDisabled: Set<String>

    /// Exception key for `#@#+js()` — disables every scriptlet.
    private static let allScriptletsKey = AdvancedRule(kind: .scriptlet, value: "").matchKey

    public init(_ set: AdvancedRuleSet) {
        rules = set.rules
        cosmeticDisabled = Set(set.cosmeticDisabledHosts)
        scriptsDisabled = Set(set.scriptsDisabledHosts)
        for (i, rule) in rules.enumerated() {
            if rule.isException {
                if rule.domains.include.isEmpty {
                    genericExceptions.insert(rule.matchKey)
                } else {
                    for d in rule.domains.include { exceptionsByDomain[d, default: []].insert(rule.matchKey) }
                }
            } else if rule.domains.include.isEmpty {
                generic.append(i)
            } else {
                for d in rule.domains.include { byDomain[d, default: []].append(i) }
            }
        }
    }

    public func match(host rawHost: String, allowlist: Set<String> = []) -> AdvancedMatch {
        let host = Domain.normalize(rawHost)
        var result = AdvancedMatch()
        let suffixes = Domain.suffixes(of: host).map(String.init)
        if suffixes.contains(where: allowlist.contains) { return result }

        let cosmeticOff = suffixes.contains(where: cosmeticDisabled.contains)
        let scriptsOff = suffixes.contains(where: scriptsDisabled.contains)

        var exceptionKeys = genericExceptions
        var candidates = generic
        for s in suffixes {
            if let ex = exceptionsByDomain[s] { exceptionKeys.formUnion(ex) }
            if let idx = byDomain[s] { candidates.append(contentsOf: idx) }
        }
        let allScriptletsOff = exceptionKeys.contains(Self.allScriptletsKey)

        var seen = Set<Int>()
        for i in candidates.sorted() where seen.insert(i).inserted {
            let rule = rules[i]
            guard rule.domains.permits(host: host), !exceptionKeys.contains(rule.matchKey) else { continue }
            switch rule.kind {
            case .css where !cosmeticOff: result.css.append(rule.value)
            case .procedural where !cosmeticOff: result.procedural.append(rule.value)
            case .scriptlet where !scriptsOff && !allScriptletsOff:
                result.scriptlets.append(ScriptletCall(name: rule.value, args: rule.args))
            case .script where !scriptsOff: result.scripts.append(rule.value)
            default: break
            }
        }
        return result
    }
}
