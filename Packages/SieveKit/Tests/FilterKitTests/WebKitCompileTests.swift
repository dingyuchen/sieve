#if os(macOS) && canImport(WebKit)
@testable import FilterKit
import WebKit
import XCTest

/// Compiles converter output with WebKit's real content-rule compiler — the same
/// one Safari uses on iOS — to catch syntax the Safari dialect rejects.
final class WebKitCompileTests: XCTestCase {
    @MainActor
    func testConvertedRulesCompileInWebKit() async throws {
        let list = """
        ||ads.com^
        ||cdn.com/ad/*.js$script,third-party,domain=news.com|blog.com
        |https://track.
        swf|
        /banner[0-9]+\\.gif/$image
        /ads.js$/$script
        ||frames.com^$subdocument
        ||popups.com^$popup
        ||x.com^$~script,~image
        ##.ad, .sponsor
        ##div[id^="ad-"]
        ##div:has(> .sponsored)
        example.com##.promo
        ~example.org##.banner
        @@||cdn.com/ad/ok.js
        @@||safe.com^$elemhide
        ||important.com^$important
        @@||good.com^$document
        """
        let output = try FilterPipeline().run(sources: [FilterSource(id: "t", text: list, shard: .general)])
        let shard = try XCTUnwrap(output.shards[.general])
        XCTAssertGreaterThan(shard.ruleCount, 15)

        var rules = try JSONDecoder().decode([ContentBlockerRule].self, from: shard.json)
        rules += ContentBlockerRule.allowlistRules(for: ["allowed.com"])
        let json = String(decoding: try ContentBlockerRule.encode(rules), as: UTF8.self)

        let store = try XCTUnwrap(WKContentRuleListStore.default())
        let id = "sieve-test-\(UUID().uuidString)"
        let compiled = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        XCTAssertNotNil(compiled)
        try await store.removeContentRuleList(forIdentifier: id)
    }
}
#endif
