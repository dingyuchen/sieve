@testable import FilterKit
import XCTest

final class RuleParserTests: XCTestCase {
    let parser = RuleParser()

    func network(_ line: String, file: StaticString = #filePath, line l: UInt = #line) -> NetworkRule? {
        guard case .network(let rule) = parser.parse(line) else {
            XCTFail("expected network rule for \(line), got \(parser.parse(line))", file: file, line: l)
            return nil
        }
        return rule
    }

    func testCommentsAndMetadataAreIgnored() {
        for line in ["", "! comment", "[Adblock Plus 2.0]", "# hosts comment", "   "] {
            XCTAssertEqual(parser.parse(line), .ignored, line)
        }
    }

    func testBasicNetworkRule() throws {
        let rule = try XCTUnwrap(network("||ads.example.com^"))
        XCTAssertEqual(rule.pattern, "||ads.example.com^")
        XCTAssertFalse(rule.isException)
        XCTAssertEqual(rule.plainHostPattern, "ads.example.com")
    }

    func testOptions() throws {
        let rule = try XCTUnwrap(network("||cdn.example.com/ad.js$script,third-party,domain=a.com|~b.a.com,important"))
        XCTAssertEqual(rule.resourceTypes, [.script])
        XCTAssertEqual(rule.thirdParty, true)
        XCTAssertTrue(rule.isImportant)
        XCTAssertEqual(rule.domains, DomainConstraint(include: ["a.com"], exclude: ["b.a.com"]))

        let firstParty = try XCTUnwrap(network("/banner/*$1p,~image"))
        XCTAssertEqual(firstParty.thirdParty, false)
        XCTAssertEqual(firstParty.excludedResourceTypes, [.image])
    }

    func testExceptionScopes() throws {
        XCTAssertEqual(network("@@||example.com^")?.exceptionScope, .network)
        XCTAssertTrue(network("@@||example.com^$document")!.exceptionScope.isSuperset(of: .document))
        XCTAssertEqual(network("@@||example.com^$elemhide")?.exceptionScope, .cosmetic)
        XCTAssertEqual(network("@@||example.com^$generichide,jsinject")?.exceptionScope, [.cosmetic, .scripts])
        XCTAssertEqual(parser.parse("@@||example.com^$content"), .unsupported(reason: "exception has no iOS effect"))
    }

    /// Delimiters are ASCII bytes, so an accent after one leaves an unknown option name or
    /// value rather than shifting where the option starts.
    func testCombiningMarkAfterOptionDelimiter() throws {
        let afterDollar = try XCTUnwrap(network("||ads.example^$\u{0301}script"))
        XCTAssertTrue(afterDollar.resourceTypes.isEmpty, "\\u0301script is not the script option")
        XCTAssertNil(SafariRegex.fromPattern(afterDollar.pattern), "the non-ASCII pattern is skipped")
        guard case .unsupported = parser.parse("||ads.example^$domain=\u{0301}a.com") else { return XCTFail() }
        // An accent after a comma must not hide the option that follows it.
        let hidden = try XCTUnwrap(network("||ads.example^$script=\u{0301}x,\u{0301}domain=foo.example"))
        XCTAssertTrue(hidden.resourceTypes.isEmpty, "would block scripts on every site")
        XCTAssertNil(SafariRegex.fromPattern(hidden.pattern), "the non-ASCII pattern is skipped")
    }

    func testUnsupportedOptionsSkipRule() {
        XCTAssertEqual(parser.parse("||example.com/ad.js$script,redirect=noopjs"), .unsupported(reason: "$redirect"))
        XCTAssertEqual(parser.parse("||example.com^$removeparam=utm"), .unsupported(reason: "$removeparam"))
    }

    func testRegexRule() throws {
        let rule = try XCTUnwrap(network("/^https?:\\/\\/ads\\./$script"))
        XCTAssertTrue(rule.isRegex)
        XCTAssertEqual(rule.pattern, "^https?:\\/\\/ads\\.")
        XCTAssertEqual(rule.resourceTypes, [.script])
    }

    func testDollarInsidePatternIsNotOptions() throws {
        let rule = try XCTUnwrap(network("/ads.js$/"))
        XCTAssertTrue(rule.isRegex)
        XCTAssertEqual(rule.pattern, "ads.js$")
    }

    func testCosmetic() {
        XCTAssertEqual(parser.parse("##.ad-banner"), .cosmetic(CosmeticRule(selector: ".ad-banner")))
        XCTAssertEqual(parser.parse("example.com,~sub.example.com##div[id^=\"ad\"]"),
                       .cosmetic(CosmeticRule(selector: "div[id^=\"ad\"]", domains: .init(include: ["example.com"], exclude: ["sub.example.com"]))))
        XCTAssertEqual(parser.parse("example.com#@#.ad"),
                       .cosmetic(CosmeticRule(selector: ".ad", domains: .init(include: ["example.com"]), isException: true)))
        XCTAssertEqual(parser.parse("##div:-abp-has(> .sponsored)"), .cosmetic(CosmeticRule(selector: "div:has(> .sponsored)")))
    }

    func testProceduralCosmeticGoesToAdvanced() {
        XCTAssertEqual(parser.parse("example.com##div:has-text(Sponsored)"),
                       .advanced(AdvancedRule(kind: .procedural, value: "div:has-text(Sponsored)", domains: .init(include: ["example.com"]))))
        XCTAssertEqual(parser.parse("example.com#?#.post:-abp-contains(Ad)"),
                       .advanced(AdvancedRule(kind: .procedural, value: ".post:-abp-contains(Ad)", domains: .init(include: ["example.com"]))))
        XCTAssertEqual(parser.parse("##.x:watch-attr(class)"),
                       .advanced(AdvancedRule(kind: .procedural, value: ".x:watch-attr(class)")))
    }

    func testUnimplementedProceduralOperatorsAreUnsupported() {
        XCTAssertEqual(parser.parse("example.com##div:others()"), .unsupported(reason: "procedural :others"))
        XCTAssertEqual(parser.parse("##.x:matches-property(foo)"), .unsupported(reason: "procedural :matches-property"))
        XCTAssertEqual(parser.parse("##.x:-abp-properties(width:300px)"), .unsupported(reason: "procedural :-abp-properties"))
        XCTAssertEqual(parser.parse("example.com#@#div:others()"), .unsupported(reason: "procedural :others"))
        XCTAssertEqual(parser.parse("example.com#?#div:others()"), .unsupported(reason: "procedural :others"))
    }

    func testCSSInjection() {
        XCTAssertEqual(parser.parse("example.com#$#body { overflow: auto !important; }"),
                       .advanced(AdvancedRule(kind: .css, value: "body { overflow: auto !important; }", domains: .init(include: ["example.com"]))))
        XCTAssertEqual(parser.parse("example.com##body:style(overflow: auto !important)"),
                       .advanced(AdvancedRule(kind: .css, value: "body { overflow: auto !important }", domains: .init(include: ["example.com"]))))
        XCTAssertEqual(parser.parse("example.com#$#.x { background: url(http://evil) }"), .unsupported(reason: "unsafe css"))
        XCTAssertEqual(parser.parse("example.com#$#abort-on-property-read foo"), .unsupported(reason: "ABP snippet"))
    }

    func testAdGuardScriptlet() {
        XCTAssertEqual(parser.parse("example.org#%#//scriptlet('set-constant', 'ads.enabled', 'false')"),
                       .advanced(AdvancedRule(kind: .scriptlet, value: "set-constant", args: ["ads.enabled", "false"], domains: .init(include: ["example.org"]))))
        XCTAssertEqual(parser.parse("example.org#%#//scriptlet(\"ubo-aopr.js\", \"it's\")"),
                       .advanced(AdvancedRule(kind: .scriptlet, value: "aopr", args: ["it's"], domains: .init(include: ["example.org"]))))
    }

    func testUBOScriptlet() {
        XCTAssertEqual(parser.parse("youtube.com##+js(json-prune, playerResponse.adPlacements playerResponse.playerAds, , a\\, b)"),
                       .advanced(AdvancedRule(kind: .scriptlet, value: "json-prune",
                                              args: ["playerResponse.adPlacements playerResponse.playerAds", "", "a, b"],
                                              domains: .init(include: ["youtube.com"]))))
        XCTAssertEqual(parser.parse("example.com#@#+js()"),
                       .advanced(AdvancedRule(kind: .scriptlet, value: "", args: [], domains: .init(include: ["example.com"]), isException: true)))
    }

    func testRawJavaScriptRequiresTrust() {
        XCTAssertEqual(parser.parse("example.com#%#window.foo = 1;"), .unsupported(reason: "untrusted javascript"))
        XCTAssertEqual(RuleParser(trusted: true).parse("example.com#%#window.foo = 1;"),
                       .advanced(AdvancedRule(kind: .script, value: "window.foo = 1;", domains: .init(include: ["example.com"]))))
    }

    func testUnsupportedCosmeticForms() {
        XCTAssertEqual(parser.parse("example.com##^script:has-text(ad)"), .unsupported(reason: "html filtering"))
        XCTAssertEqual(parser.parse("example.com$$script[tag-content=\"ad\"]"), .unsupported(reason: "html filtering"))
        XCTAssertEqual(parser.parse("example.*##.ad"), .unsupported(reason: "cosmetic domain list"))
    }

    func testURLWithHashIsNetworkRule() throws {
        let rule = try XCTUnwrap(network("||example.com/page#ad"))
        XCTAssertEqual(rule.pattern, "||example.com/page#ad")
    }
}
