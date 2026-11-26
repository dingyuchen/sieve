import Foundation

/// Parses one line of AdGuard / uBlock Origin / Adblock Plus filter syntax into the IR.
public struct RuleParser: Sendable {
    /// Trusted lists (the user's own rules) may run raw `#%#` JavaScript.
    public var trusted: Bool

    public init(trusted: Bool = false) { self.trusted = trusted }

    public func parse(_ rawLine: String) -> ParsedRule {
        parse(trimmed: rawLine.trimmingWhitespace())
    }

    /// `parse(_:)` for a line already trimmed of whitespace.
    func parse(trimmed line: String) -> ParsedRule {
        guard let first = line.utf8.first, first != UInt8(ascii: "!"), first != UInt8(ascii: "[") else { return .ignored }
        if first == UInt8(ascii: "#") && Self.cosmeticMarker(in: line, at: line.startIndex) == nil {
            return .ignored  // hosts-file style comment
        }
        if let cosmetic = parseCosmetic(line) { return cosmetic }
        return parseNetwork(line)
    }

    // MARK: - Cosmetic

    private enum CosmeticKind { case hide, procedural, css, cssProcedural, js }

    private static let markers: [(marker: String, kind: CosmeticKind, isException: Bool)] = [
        ("#@%#", .js, true), ("#%#", .js, false),
        ("#@$?#", .cssProcedural, true), ("#$?#", .cssProcedural, false),
        ("#@$#", .css, true), ("#$#", .css, false),
        ("#@?#", .procedural, true), ("#?#", .procedural, false),
        ("#@#", .hide, true), ("##", .hide, false),
    ]

    /// The marker starting at `idx`, which must be the index of a `#`.
    private static func cosmeticMarker(in line: String, at idx: String.Index) -> (marker: String, kind: CosmeticKind, isException: Bool)? {
        let rest = line.utf8[idx...]
        return markers.first { rest.starts(with: $0.marker.utf8) }
    }

    /// Bytes allowed in the domain part before a cosmetic marker.
    private static func isDomainListByte(_ c: UInt8) -> Bool {
        switch c {
        case 0x80...: return true  // IDN; rejected later by the domain parser
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "."), UInt8(ascii: ","), UInt8(ascii: "~"), UInt8(ascii: "*"), UInt8(ascii: "-"), UInt8(ascii: "_"):
            return true
        default: return false
        }
    }

    private func parseCosmetic(_ line: String) -> ParsedRule? {
        if line.utf8Contains(byte: UInt8(ascii: "$")) {
            // HTML filtering rules (`example.com$$script[...]`)
            if let i = line.utf8Range(of: "$$") ?? line.utf8Range(of: "$@$"),
               line.utf8[..<i.lowerBound].allSatisfy(Self.isDomainListByte) {
                return .unsupported(reason: "html filtering")
            }
        }
        guard let hashIdx = line.utf8.firstIndex(of: UInt8(ascii: "#")) else { return nil }
        let domainPart = line[..<hashIdx]
        if domainPart.hasPrefix("[$") { return .unsupported(reason: "cosmetic modifiers") }
        guard domainPart.utf8.allSatisfy(Self.isDomainListByte) else { return nil }
        guard let (marker, kind, isException) = Self.cosmeticMarker(in: line, at: hashIdx) else {
            return domainPart.isEmpty ? .ignored : nil
        }
        let body = line[line.utf8.index(hashIdx, offsetBy: marker.utf8.count)...].trimmingWhitespace()
        guard !body.isEmpty || (kind == .hide && isException) else { return .unsupported(reason: "empty cosmetic body") }

        let domainText = domainPart.utf8Contains(byte: UInt8(ascii: "*"))
            ? domainPart.split(separator: ",").filter { $0 != "*" }.joined(separator: ",")
            : String(domainPart)
        guard let domains = domainText.isEmpty ? DomainConstraint() : Domain.parseList(domainText, separator: ",") else {
            return .unsupported(reason: "cosmetic domain list")
        }

        switch kind {
        case .hide:
            return parseHide(body: body, domains: domains, isException: isException)
        case .procedural:
            if let op = Self.unimplementedProceduralOperator(in: body) {
                return .unsupported(reason: "procedural :\(op)")
            }
            return .advanced(AdvancedRule(kind: .procedural, value: Self.normalizeSelector(body), domains: domains, isException: isException))
        case .css:
            guard body.contains("{"), body.hasSuffix("}") else { return .unsupported(reason: "ABP snippet") }
            if Self.containsUnsafeCSS(body) { return .unsupported(reason: "unsafe css") }
            return .advanced(AdvancedRule(kind: .css, value: body, domains: domains, isException: isException))
        case .cssProcedural:
            return .unsupported(reason: "extended css injection")
        case .js:
            if body.hasPrefix("//scriptlet(") {
                guard let (name, args) = Self.parseAdGuardScriptlet(body) else { return .unsupported(reason: "scriptlet syntax") }
                return .advanced(AdvancedRule(kind: .scriptlet, value: name, args: args, domains: domains, isException: isException))
            }
            guard trusted else { return .unsupported(reason: "untrusted javascript") }
            return .advanced(AdvancedRule(kind: .script, value: body, domains: domains, isException: isException))
        }
    }

    private func parseHide(body: String, domains: DomainConstraint, isException: Bool) -> ParsedRule {
        if body.hasPrefix("+js(") {
            guard body.hasSuffix(")") else { return .unsupported(reason: "scriptlet syntax") }
            let inner = String(body.dropFirst(4).dropLast())
            let parts = Self.splitUBOArgs(inner)
            let name = Self.normalizeScriptletName(parts.first ?? "")
            // `#@#+js()` with no name disables every scriptlet on the domain.
            if name.isEmpty && !isException { return .unsupported(reason: "empty scriptlet") }
            return .advanced(AdvancedRule(kind: .scriptlet, value: name, args: Array(parts.dropFirst()), domains: domains, isException: isException))
        }
        if body.hasPrefix("^") { return .unsupported(reason: "html filtering") }
        if body.isEmpty { return .unsupported(reason: "empty selector") }
        let styleRange = body.hasSuffix(")") && body.utf8Contains(":style(") ? body.range(of: ":style(", options: .backwards) : nil
        let selectorBody = styleRange.map { body[..<$0.lowerBound] } ?? body[...]
        if let op = Self.unimplementedProceduralOperator(in: selectorBody) {
            return .unsupported(reason: "procedural :\(op)")
        }
        if let styleRange {
            let declarations = body[styleRange.upperBound...].dropLast()
            let css = "\(selectorBody) { \(declarations) }"
            if Self.containsUnsafeCSS(css) { return .unsupported(reason: "unsafe css") }
            return .advanced(AdvancedRule(kind: .css, value: css, domains: domains, isException: isException))
        }
        let selector = Self.normalizeSelector(body)
        if Self.isProcedural(selector) {
            return .advanced(AdvancedRule(kind: .procedural, value: selector, domains: domains, isException: isException))
        }
        // Bytes, like CSS's own tokenizer: a brace followed by a combining mark is still a brace.
        if selector.utf8Contains(byte: UInt8(ascii: "{")) || selector.utf8Contains(byte: UInt8(ascii: "}")) {
            return .unsupported(reason: "invalid selector")
        }
        return .cosmetic(CosmeticRule(selector: selector, domains: domains, isException: isException))
    }

    static let proceduralPseudoClasses: [StaticString] = [
        ":has-text(", ":-abp-contains(", ":contains(", ":upward(", ":xpath(", ":matches-css(",
        ":matches-css-before(", ":matches-css-after(", ":nth-ancestor(",
        ":remove(", ":matches-attr(", ":min-text-length(", ":watch-attr(",
        ":if-not(", ":if(", ":matches-path(", ":-abp-has(", ":matches-media(",
    ]

    private static let unimplementedProceduralPseudoClasses: [(name: String, needle: StaticString)] = [
        ("others", ":others("), ("matches-property", ":matches-property("), ("-abp-properties", ":-abp-properties("),
    ]

    private static func unimplementedProceduralOperator(in selector: some StringProtocol) -> String? {
        guard selector.utf8Contains(byte: UInt8(ascii: ":")) else { return nil }
        return unimplementedProceduralPseudoClasses.first { selector.utf8Contains($0.needle) }?.name
    }

    static func isProcedural(_ selector: String) -> Bool {
        selector.utf8Contains(byte: UInt8(ascii: ":")) && proceduralPseudoClasses.contains { selector.utf8Contains($0) }
    }

    /// `:-abp-has(` is standard `:has(` (supported natively since Safari 15.4).
    static func normalizeSelector(_ selector: String) -> String {
        selector.utf8Contains(":-abp-has(") ? selector.replacingOccurrences(of: ":-abp-has(", with: ":has(") : selector
    }

    static func containsUnsafeCSS(_ css: String) -> Bool {
        let lower = css.lowercased()
        return lower.contains("url(") || lower.contains("expression(") || lower.contains("@import") || lower.contains("javascript:")
    }

    // MARK: Scriptlets

    static func normalizeScriptletName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("ubo-") { name.removeFirst(4) }
        if name.hasPrefix("ubo.") { name.removeFirst(4) }
        if name.hasSuffix(".js") { name.removeLast(3) }
        return name
    }

    /// `//scriptlet('set-constant', 'foo', "bar")` → ("set-constant", ["foo", "bar"]).
    static func parseAdGuardScriptlet(_ body: String) -> (String, [String])? {
        guard body.hasSuffix(")") else { return nil }
        let inner = body.dropFirst("//scriptlet(".count).dropLast()
        var args: [String] = []
        var current = ""
        var quote: Character? = nil
        var escaping = false
        var expectingSeparator = false
        for c in inner {
            if let q = quote {
                if escaping { current.append(c); escaping = false }
                else if c == "\\" { escaping = true }
                else if c == q { args.append(current); current = ""; quote = nil; expectingSeparator = true }
                else { current.append(c) }
            } else if c == "'" || c == "\"" {
                if expectingSeparator { return nil }
                quote = c
            } else if c == "," {
                expectingSeparator = false
            } else if !c.isWhitespace {
                return nil
            }
        }
        guard quote == nil, let name = args.first else { return nil }
        return (normalizeScriptletName(name), Array(args.dropFirst()))
    }

    /// uBO `+js(name, a\, b, c)` arguments: comma separated, `\,` escapes a comma.
    static func splitUBOArgs(_ inner: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var escaping = false
        for c in inner {
            if escaping { current.append(c); escaping = false; continue }
            if c == "\\" { escaping = true; continue }
            if c == "," { parts.append(current); current = ""; continue }
            current.append(c)
        }
        parts.append(current)
        return parts.map { part in
            var p = part.trimmingCharacters(in: .whitespaces)
            if p.count >= 2, let f = p.first, (f == "'" || f == "\""), p.last == f { p = String(p.dropFirst().dropLast()) }
            return p
        }.filter { !$0.isEmpty || parts.count > 1 }
    }

    // MARK: - Network

    private static let typeOptions: [String: ResourceType] = [
        "script": .script, "image": .image, "stylesheet": .stylesheet, "css": .stylesheet,
        "font": .font, "media": .media, "object": .object, "xmlhttprequest": .xmlhttprequest,
        "xhr": .xmlhttprequest, "subdocument": .subdocument, "frame": .subdocument,
        "websocket": .websocket, "ping": .ping, "other": .other, "popup": .popup,
    ]

    private static let supportedOptions: Set<String> = Set(typeOptions.keys).union([
        "third-party", "3p", "first-party", "1p", "match-case", "important", "domain", "from",
        "document", "doc", "elemhide", "ehide", "generichide", "ghide", "specifichide", "shide",
        "jsinject", "content", "extension", "urlblock", "all", "genericblock", "empty", "mp4",
    ])

    /// Recognised but not expressible on iOS: rules carrying them are skipped.
    private static let unsupportedOptions: Set<String> = [
        "csp", "redirect", "redirect-rule", "removeparam", "queryprune", "replace", "rewrite",
        "cookie", "header", "removeheader", "permissions", "hls", "jsonprune", "xmlprune",
        "network", "app", "method", "to", "denyallow", "urltransform", "stealth", "ipaddress",
        "strict1p", "strict3p", "strict-first-party", "strict-third-party", "inline-script",
        "inline-font", "webrtc", "object-subrequest", "sitekey", "referrerpolicy", "badfilter",
        "reason", "client", "dnstype", "dnsrewrite", "ctag",
    ]

    // Options are split at ASCII delimiters (`$`, `,`, `=`, `~`) found by byte, as AdGuard's
    // tokenizer does, so a delimiter followed by a combining mark still counts as a delimiter.

    /// `a,b=c,~d` → [`a`, `b=c`, `~d`].
    private static func optionList(_ text: Substring, omittingEmpty: Bool) -> [Substring] {
        text.utf8.split(separator: UInt8(ascii: ","), omittingEmptySubsequences: omittingEmpty).map { Substring($0) }
    }

    /// `~Name=value` → `name`.
    private static func optionName(_ option: Substring) -> String {
        var name = option.utf8.firstIndex(of: UInt8(ascii: "=")).map { option[..<$0] } ?? option
        if isNegated(name) { name = name[name.utf8.index(after: name.startIndex)...] }
        return name.lowercased()
    }

    /// `name=value` → `value`; nil if there is none.
    private static func optionValue(_ option: Substring) -> String? {
        guard let equals = option.utf8.firstIndex(of: UInt8(ascii: "=")) else { return nil }
        let value = option[option.utf8.index(after: equals)...]
        return value.isEmpty ? nil : String(value)
    }

    private static func isNegated(_ option: Substring) -> Bool { option.utf8.first == UInt8(ascii: "~") }

    private static func looksLikeOptions(_ text: Substring) -> Bool {
        guard !text.isEmpty else { return false }
        return optionList(text, omittingEmpty: false).allSatisfy { opt in
            let name = optionName(opt)
            return supportedOptions.contains(name) || unsupportedOptions.contains(name)
        }
    }

    /// Splits `pattern$options` at the last `$` that is followed by a valid options list.
    static func splitOptions(_ text: Substring) -> (Substring, Substring?) {
        var searchEnd = text.endIndex
        while let dollar = text.utf8[..<searchEnd].lastIndex(of: UInt8(ascii: "$")) {
            let options = text[text.utf8.index(after: dollar)...]
            if looksLikeOptions(options) { return (text[..<dollar], options) }
            searchEnd = dollar
        }
        return (text, nil)
    }

    private static func containsWhitespace(_ text: String) -> Bool {
        if text.isASCIIOnly {
            return text.utf8.contains { $0 == UInt8(ascii: " ") || (0x09...0x0D).contains($0) }
        }
        return text.contains(where: \.isWhitespace)
    }

    private func parseNetwork(_ line: String) -> ParsedRule {
        var text = Substring(line)
        let isException = text.hasPrefix("@@")
        if isException { text = text.dropFirst(2) }
        let (patternPart, optionsPart) = Self.splitOptions(text)

        var rule = NetworkRule(pattern: String(patternPart))
        rule.isException = isException
        if Self.containsWhitespace(rule.pattern) { return .unsupported(reason: "whitespace in pattern") }
        if rule.pattern.utf8.count >= 2, rule.pattern.hasPrefix("/"), rule.pattern.hasSuffix("/") {
            rule.isRegex = true
            rule.pattern = String(rule.pattern.dropFirst().dropLast())
        }

        var scope: ExceptionScope = []
        var onlyIneffectiveOptions = false
        if let optionsPart {
            for option in Self.optionList(optionsPart, omittingEmpty: true) {
                let negated = Self.isNegated(option)
                let name = Self.optionName(option)
                let value = Self.optionValue(option)
                if Self.unsupportedOptions.contains(name) { return .unsupported(reason: "$\(name)") }
                if let type = Self.typeOptions[name] {
                    if negated { rule.excludedResourceTypes.insert(type) } else { rule.resourceTypes.insert(type) }
                    continue
                }
                switch name {
                case "third-party", "3p": rule.thirdParty = !negated
                case "first-party", "1p": rule.thirdParty = negated
                case "match-case": rule.matchCase = !negated
                case "important": rule.isImportant = true
                case "domain", "from":
                    guard let value, let constraint = Domain.parseList(value, separator: "|") else {
                        return .unsupported(reason: "$domain value")
                    }
                    rule.domains = constraint
                case "document", "doc":
                    if isException { scope.formUnion(.document) } else { rule.resourceTypes.insert(.document) }
                case "elemhide", "ehide", "generichide", "ghide", "specifichide", "shide":
                    guard isException else { return .unsupported(reason: "$\(name) on blocking rule") }
                    scope.insert(.cosmetic)
                case "jsinject":
                    guard isException else { return .unsupported(reason: "$jsinject on blocking rule") }
                    scope.insert(.scripts)
                case "urlblock":
                    scope.insert(.network)
                case "content", "extension", "genericblock":
                    if !isException { return .unsupported(reason: "$\(name) on blocking rule") }
                    onlyIneffectiveOptions = true
                case "all", "empty", "mp4":
                    break
                default:
                    return .unsupported(reason: "$\(name)")
                }
            }
        }
        if isException {
            if scope.isEmpty && onlyIneffectiveOptions && rule.resourceTypes.isEmpty {
                return .unsupported(reason: "exception has no iOS effect")
            }
            if scope.isEmpty || !rule.resourceTypes.isEmpty { scope.insert(.network) }
            rule.exceptionScope = scope
        }
        if rule.pattern.isEmpty && rule.domains.isEmpty && rule.resourceTypes.isEmpty && !isException {
            return .unsupported(reason: "rule would block everything")
        }
        return .network(rule)
    }
}
