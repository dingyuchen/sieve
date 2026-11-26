@testable import FilterKit
import XCTest

final class SafariRegexTests: XCTestCase {
    /// Uses NSRegularExpression as a stand-in for WebKit's matcher (case-insensitive like Safari's default).
    func matches(_ pattern: String, _ url: String) -> Bool {
        let regex = SafariRegex.fromPattern(pattern)!
        let re = try! NSRegularExpression(pattern: regex, options: [.caseInsensitive])
        return re.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
    }

    func testDomainAnchor() {
        XCTAssertTrue(matches("||ads.com^", "https://ads.com/x.js"))
        XCTAssertTrue(matches("||ads.com^", "https://a.b.ads.com/"))
        XCTAssertTrue(matches("||ads.com^", "http://ads.com"))
        XCTAssertTrue(matches("||ads.com^", "https://ads.com:8080/"))
        XCTAssertFalse(matches("||ads.com^", "https://notads.com/"))
        XCTAssertFalse(matches("||ads.com^", "https://ads.com.evil.org/"))
        XCTAssertFalse(matches("||ads.com^", "https://example.com/?u=ads.company"))
    }

    func testWildcardAndSeparator() {
        XCTAssertTrue(matches("/banner/*/img^", "https://x.com/banner/123/img?x=1"))
        XCTAssertFalse(matches("/banner/*/img^", "https://x.com/banner/123/imgs"))
        XCTAssertTrue(matches("&ad_type=", "https://x.com/?a=1&ad_type=2"))
    }

    func testAnchors() {
        XCTAssertTrue(matches("|https://ads.", "https://ads.example.com"))
        XCTAssertFalse(matches("|https://ads.", "https://x.com/?https://ads."))
        XCTAssertTrue(matches("swf|", "https://x.com/a.swf"))
        XCTAssertFalse(matches("swf|", "https://x.com/a.swf?x"))
    }

    func testSpecialCharactersEscaped() {
        XCTAssertEqual(SafariRegex.fromPattern("a.b?c=(1)"), "a\\.b\\?c=\\(1\\)")
        XCTAssertNil(SafariRegex.fromPattern("||müller.de^"))
        XCTAssertEqual(SafariRegex.fromPattern("*"), ".*")
    }

    func testRegexValidation() {
        XCTAssertNotNil(SafariRegex.validateRegex("^https?://[a-z]+\\.ads\\."))
        XCTAssertNil(SafariRegex.validateRegex("(ads|track)"))
        XCTAssertNil(SafariRegex.validateRegex("\\d+"))
        XCTAssertNil(SafariRegex.validateRegex("a{3}"))
        XCTAssertNil(SafariRegex.validateRegex("(?:ads)"))
        XCTAssertNotNil(SafariRegex.validateRegex("[|]"))
    }
}

final class SafariConverterTests: XCTestCase {
    let parser = RuleParser()

    func convert(_ lines: [String], maxRules: Int = 149_000) -> [ContentBlockerRule] {
        var network: [NetworkRule] = []
        var cosmetic: [CosmeticRule] = []
        var exceptions = GlobalExceptions()
        for line in lines {
            switch parser.parse(line) {
            case .network(let r): if r.isException { exceptions.add(r) } else { network.append(r) }
            case .cosmetic(let r): if r.isException { exceptions.add(r) } else { cosmetic.append(r) }
            default: XCTFail("unexpected \(line)")
            }
        }
        return SafariConverter(maxRules: maxRules, selectorsPerRule: 2).convert(network: network, cosmetic: cosmetic, exceptions: exceptions).rules
    }

    func testNetworkTriggerFields() throws {
        let rule = try XCTUnwrap(convert(["||ads.com^$script,image,third-party,domain=news.com"]).first)
        XCTAssertEqual(rule.action.type, .block)
        XCTAssertEqual(rule.trigger.resourceType, ["image", "script"])
        XCTAssertEqual(rule.trigger.loadType, ["third-party"])
        XCTAssertEqual(rule.trigger.ifDomain, ["*news.com"])
        XCTAssertNil(rule.trigger.unlessDomain)
    }

    func testSubdocumentUsesChildFrameContext() throws {
        let rule = try XCTUnwrap(convert(["||ads.com^$subdocument"]).first)
        XCTAssertEqual(rule.trigger.resourceType, ["document"])
        XCTAssertEqual(rule.trigger.loadContext, ["child-frame"])
    }

    func testObjectOnlyRuleIsSkipped() {
        XCTAssertTrue(convert(["||ads.com^$object"]).isEmpty)
    }

    func testOrdering() {
        let rules = convert([
            "||important.com^$important",
            "@@||example.com^$document",
            "@@||example.com^$elemhide",
            "##.ad",
            "@@||cdn.com^",
            "||ads.com^",
            "site.com##.promo",
        ])
        let kinds = rules.map { r -> String in
            switch r.action.type {
            case .block: return r.trigger.urlFilter.contains("important") ? "important" : "block"
            case .cssDisplayNone: return r.trigger.ifDomain == nil ? "generic" : "specific"
            case .ignorePreviousRules:
                if r.trigger.urlFilter == ".*" { return "document" }
                return r.trigger.resourceType == ["document"] ? "elemhide" : "exception"
            }
        }
        XCTAssertEqual(kinds, ["block", "exception", "generic", "specific", "elemhide", "important", "document"])
    }

    func testDocumentExceptionUsesIfDomain() throws {
        let rule = try XCTUnwrap(convert(["||a.com^", "@@||example.com^$document"]).last)
        XCTAssertEqual(rule.trigger.urlFilter, ".*")
        XCTAssertEqual(rule.trigger.ifDomain, ["*example.com"])
        XCTAssertEqual(rule.action.type, .ignorePreviousRules)
    }

    func testGenericSelectorsAreGrouped() {
        let rules = convert(["##.a", "##.b", "##.c", "##.a"])
        XCTAssertEqual(rules.map(\.action.selector), [".a, .b", ".c"])
    }

    func testCosmeticExceptions() {
        let rules = convert([
            "##.a", "##.b", "example.com#@#.b",  // .b excluded on example.com
            "##.c", "#@#.c",                     // .c disabled everywhere
            "x.com,y.com##.d", "x.com#@#.d",     // .d only on y.com
        ])
        XCTAssertEqual(rules.count, 3)
        XCTAssertEqual(rules[0].action.selector, ".a")
        XCTAssertEqual(rules[1].action.selector, ".b")
        XCTAssertEqual(rules[1].trigger.unlessDomain, ["*example.com"])
        XCTAssertEqual(rules[2].action.selector, ".d")
        XCTAssertEqual(rules[2].trigger.ifDomain, ["*y.com"])
    }

    func testMalformedSelectorsAreSkipped() {
        XCTAssertTrue(SafariConverter.isPlausibleSelector("div[id=\"a]b\"] > .x:not(.y)"))
        XCTAssertFalse(SafariConverter.isPlausibleSelector("div[id=\"a\""))
        XCTAssertFalse(SafariConverter.isPlausibleSelector(".a)"))
        XCTAssertEqual(convert(["##.ok", "##.bad)"]).map(\.action.selector), [".ok"])
    }

    func testTruncationKeepsExceptions() {
        let rules = convert(["||a.com^", "||b.com^", "||c.com^", "@@||d.com^"], maxRules: 2)
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules.last?.action.type, .ignorePreviousRules)
    }

    func testAllowlistRules() throws {
        let rules = ContentBlockerRule.allowlistRules(for: ["Example.com", "bad domain", "news.org"])
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rules[0].trigger.ifDomain, ["*example.com", "*news.org"])
        XCTAssertTrue(ContentBlockerRule.allowlistRules(for: []).isEmpty)
    }

    func testJSONUsesSafariKeys() throws {
        let json = String(decoding: try ContentBlockerRule.encode(convert(["||ads.com^$third-party,match-case"])), as: UTF8.self)
        XCTAssertTrue(json.contains("\"url-filter\""))
        XCTAssertTrue(json.contains("\"load-type\":[\"third-party\"]"))
        XCTAssertTrue(json.contains("\"url-filter-is-case-sensitive\":true"))
        XCTAssertFalse(json.contains("\\/"), "slashes must not be escaped")
    }

    /// The hand-written encoder must write exactly what JSONEncoder wrote before it.
    func testEncodeMatchesJSONEncoder() throws {
        var full = ContentBlockerRule.Trigger(urlFilter: "^[^:]+://+([^/]+\\.)?a\"b/c")
        full.urlFilterIsCaseSensitive = false
        full.ifDomain = ["*a.com", "*b.com"]
        full.unlessDomain = []
        full.resourceType = ["image", "script"]
        full.loadType = ["third-party"]
        full.loadContext = ["child-frame"]
        var tricky = ContentBlockerRule.Trigger(urlFilter: ".*")
        tricky.urlFilterIsCaseSensitive = true
        let control = (0..<0x20).map { String(UnicodeScalar(UInt8($0))) }.joined()
        var rules = [
            ContentBlockerRule(trigger: full, action: .init(type: .block)),
            ContentBlockerRule(trigger: tricky, action: .init(type: .cssDisplayNone, selector: "a[href^=\"x\"], .é😀 \\ \u{7F} \(control)")),
            ContentBlockerRule(trigger: .init(urlFilter: ""), action: .init(type: .ignorePreviousRules, selector: "")),
        ]
        rules += convert(["||ads.com^$third-party,match-case", "example.com##.ad", "@@||x.org^$elemhide", "@@||y.org^$document", "/ad[0-9]+/$image,domain=a.com|~b.com"])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        XCTAssertEqual(try ContentBlockerRule.encode(rules), try encoder.encode(rules))
        // More rules than one encoding piece.
        let many = (0..<20_000).map { ContentBlockerRule(trigger: .init(urlFilter: "a\($0)\""), action: .init(type: .block)) }
        XCTAssertEqual(try ContentBlockerRule.encode(many), try encoder.encode(many))
        XCTAssertEqual(try ContentBlockerRule.encode([]), try encoder.encode([ContentBlockerRule]()))
    }
}
