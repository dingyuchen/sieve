@testable import FilterKit
import XCTest

final class AdvancedRuleIndexTests: XCTestCase {
    func index(_ lines: [String], trusted: Bool = false, extra: (inout AdvancedRuleSet) -> Void = { _ in }) -> AdvancedRuleIndex {
        let parser = RuleParser(trusted: trusted)
        var set = AdvancedRuleSet()
        for line in lines {
            guard case .advanced(let rule) = parser.parse(line) else { XCTFail(line); continue }
            set.rules.append(rule)
        }
        extra(&set)
        return AdvancedRuleIndex(set)
    }

    func testDomainMatchingIncludesSubdomains() {
        let idx = index(["youtube.com##+js(set, ytInitialPlayerResponse.adPlacements, undefined)"])
        XCTAssertEqual(idx.match(host: "www.youtube.com").scriptlets,
                       [ScriptletCall(name: "set", args: ["ytInitialPlayerResponse.adPlacements", "undefined"])])
        XCTAssertTrue(idx.match(host: "notyoutube.com").isEmpty)
    }

    func testExceptionsAndExclusions() {
        let idx = index([
            "##.x:has-text(Ad)",
            "news.com#@#.x:has-text(Ad)",
            "a.com,~b.a.com#$#body { overflow: auto }",
            "example.com##+js(aopr, foo)",
            "example.com#@#+js()",
        ])
        XCTAssertEqual(idx.match(host: "site.org").procedural, [".x:has-text(Ad)"])
        XCTAssertTrue(idx.match(host: "news.com").procedural.isEmpty)
        XCTAssertEqual(idx.match(host: "a.com").css, ["body { overflow: auto }"])
        XCTAssertTrue(idx.match(host: "b.a.com").css.isEmpty)
        XCTAssertTrue(idx.match(host: "example.com").scriptlets.isEmpty)
    }

    func testDisabledHostsAndAllowlist() {
        let idx = index(["site.com##+js(aopr, foo)", "site.com#$#.a { color: red }"]) { set in
            set.scriptsDisabledHosts = ["site.com"]
        }
        let m = idx.match(host: "www.site.com")
        XCTAssertTrue(m.scriptlets.isEmpty)
        XCTAssertEqual(m.css.count, 1)
        XCTAssertTrue(idx.match(host: "www.site.com", allowlist: ["site.com"]).isEmpty)
    }

    /// The hand-written encoder writes what JSONEncoder writes with sorted keys, and decodes back.
    func testEncodedMatchesJSONEncoder() throws {
        let parser = RuleParser(trusted: true)
        let lines = [
            "site.com,~www.site.com##+js(set-constant, a\\, b, \"c\")", "#$#.a { content: \"/\\\" \u{1}\" }",
            "a.com#@%#//scriptlet('abort-on-property-read', 'é😀')", "example.org#?#div:has-text(/ad\\s/)", "x.com#%#alert(1)\t",
        ]
        let rules = lines.compactMap { line -> AdvancedRule? in
            guard case .advanced(let rule) = parser.parse(line) else { XCTFail(line); return nil }
            return rule
        }
        let set = AdvancedRuleSet(rules: rules, cosmeticDisabledHosts: ["a.com", "b.org"], scriptsDisabledHosts: [])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        XCTAssertEqual(try set.encoded(), try encoder.encode(set))
        XCTAssertEqual(try AdvancedRuleSet.decode(set.encoded()).rules, rules)
        XCTAssertEqual(try AdvancedRuleSet().encoded(), try encoder.encode(AdvancedRuleSet()))
    }
}

final class FilterPipelineTests: XCTestCase {
    /// Parsing in many small pieces gives exactly what parsing each list whole gives, whatever
    /// the line endings and wherever a `badfilter` sits relative to the rule it disables.
    func testParallelPiecesGiveTheSameOutput() throws {
        var lines: [String] = []
        for i in 0..<12_000 {
            lines.append("||ad\(i).example^")
            if i % 50 == 0 { lines.append("@@||ok\(i).example^$elemhide") }
            if i % 70 == 0 { lines.append("site\(i).com##.banner-\(i)") }
            if i % 90 == 0 { lines.append("site\(i).com##+js(aopr, x\(i))") }
            if i % 110 == 0 { lines.append("||ad\(i).example^$badfilter") }
        }
        let crlf = lines.joined(separator: "\r\n")
        let lf = lines.reversed().joined(separator: "\n")
        let cr = lines.prefix(500).joined(separator: "\r")
        let sources = [
            FilterSource(id: "crlf", text: crlf, shard: .general),
            FilterSource(id: "lf", text: lf, shard: .privacy),
            FilterSource(id: "cr", text: cr, shard: .social),
        ]
        var whole = FilterPipeline()
        whole.chunkSize = .max
        var pieces = FilterPipeline()
        pieces.chunkSize = 1000
        let expected = try whole.run(sources: sources)
        let actual = try pieces.run(sources: sources)
        XCTAssertEqual(actual.stats, expected.stats)
        XCTAssertEqual(try actual.advanced.encoded(), try expected.advanced.encoded())
        for shard in BlockerShard.allCases {
            XCTAssertEqual(actual.shards[shard]?.json, expected.shards[shard]?.json, shard.rawValue)
        }
        // Every 110th rule is disabled in the CRLF and LF lists (some of them by a `badfilter`
        // in another piece), plus the 5 such rules among the CR list's 500 lines.
        XCTAssertEqual(expected.stats.badfiltered, 2 * 110 + 5)

        // More rules than one conversion piece: blocks stay in list order.
        let rules = try JSONDecoder().decode([ContentBlockerRule].self, from: XCTUnwrap(actual.shards[.general]?.json))
        let blocked = rules.filter { $0.action.type == .block }.map(\.trigger.urlFilter)
        let expectedOrder = (0..<12_000).filter { $0 % 110 != 0 }.map { SafariRegex.fromPattern("||ad\($0).example^") }
        XCTAssertEqual(blocked, expectedOrder)
    }

    /// Lines ending in LF, CRLF and CR mixed: every piece size (so some cuts fall between a CR
    /// and its LF) sees the same lines, in order.
    func testMixedLineEndingsAcrossPieces() throws {
        let endings = ["\n", "\r\n", "\r"]
        let text = (0..<300).map { "||m\($0).example^" + endings[$0 % 3] }.joined()
        let expectedOrder = (0..<300).map { SafariRegex.fromPattern("||m\($0).example^") }
        for size in 1...40 {
            var pipeline = FilterPipeline()
            pipeline.chunkSize = size
            let output = try pipeline.run(sources: [FilterSource(id: "m", text: text, shard: .general)])
            XCTAssertEqual(output.stats.totalLines, 300, "piece size \(size)")
            let rules = try JSONDecoder().decode([ContentBlockerRule].self, from: XCTUnwrap(output.shards[.general]?.json))
            XCTAssertEqual(rules.map(\.trigger.urlFilter), expectedOrder, "piece size \(size)")
        }
    }

    /// Text bridged from NSString (not stored as UTF-8) converts like a native string.
    func testBridgedTextGivesTheSameOutput() throws {
        let text = (0..<2000).map { "||ad\($0).example^\nexemple-\($0).fr##.publicité\n||ad\($0).example^$badfilter" }
            .joined(separator: "\n")
        let bridged = NSString(string: text) as String
        let native = try FilterPipeline().run(sources: [FilterSource(id: "n", text: text, shard: .general)])
        let fromNSString = try FilterPipeline().run(sources: [FilterSource(id: "b", text: bridged, shard: .general)])
        XCTAssertEqual(fromNSString.stats, native.stats)
        XCTAssertEqual(fromNSString.shards[.general]?.json, native.shards[.general]?.json)
        XCTAssertEqual(native.stats.badfiltered, 2000)
    }

    func testReportsTruncationPerShard() throws {
        let output = try FilterPipeline(converter: SafariConverter(maxRules: 1)).run(sources: [
            FilterSource(id: "g", text: "||one.com^\n||two.com^\n||three.com^", shard: .general),
            FilterSource(id: "p", text: "||four.com^\n||five.com^", shard: .privacy),
        ])
        XCTAssertEqual(output.shards[.general]?.truncated, 2)
        XCTAssertEqual(output.shards[.privacy]?.truncated, 1)
    }

    func testEndToEnd() throws {
        let general = """
        ! Title: test
        ||ads.com^
        ||tracker.com^$third-party
        ||tracker.com^$third-party,badfilter
        ##.ad
        example.com##+js(aopr, adblock)
        @@||good.com^$document
        """
        let privacy = "||pixel.com^\n@@||ads.com^$elemhide\nexample.com##+js(aopr, adblock)"
        let custom = "||mine.com^\nmine.com#%#console.log(1)"
        let output = try FilterPipeline().run(sources: [
            FilterSource(id: "g", text: general, shard: .general),
            FilterSource(id: "p", text: privacy, shard: .privacy),
            FilterSource(id: "c", text: custom, shard: .custom, trusted: true),
        ])
        XCTAssertEqual(output.stats.badfiltered, 1)

        let generalRules = try JSONDecoder().decode([ContentBlockerRule].self, from: output.shards[.general]!.json)
        XCTAssertFalse(generalRules.contains { $0.trigger.urlFilter.contains("tracker") }, "badfiltered")
        // Exceptions from any list are copied into every shard that blocks something.
        let privacyRules = try JSONDecoder().decode([ContentBlockerRule].self, from: output.shards[.privacy]!.json)
        XCTAssertTrue(privacyRules.contains { $0.trigger.ifDomain == ["*good.com"] })
        XCTAssertTrue(generalRules.contains { $0.trigger.resourceType == ["document"] && $0.action.type == .ignorePreviousRules })
        // Shards without blocking rules are empty.
        XCTAssertEqual(output.shards[.social]?.ruleCount, 0)

        XCTAssertEqual(output.advanced.rules.map(\.kind), [.scriptlet, .script])
        XCTAssertEqual(output.advanced.cosmeticDisabledHosts, ["ads.com", "good.com"])
        XCTAssertEqual(output.advanced.scriptsDisabledHosts, ["good.com"])
        let roundTrip = try AdvancedRuleSet.decode(output.advanced.encoded())
        XCTAssertEqual(roundTrip.rules.count, 2)
    }
}
