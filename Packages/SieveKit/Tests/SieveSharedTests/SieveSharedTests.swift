import FilterKit
@testable import SieveShared
import XCTest

final class ContentBlockerMergerTests: XCTestCase {
    func rule(_ filter: String) -> ContentBlockerRule {
        ContentBlockerRule(trigger: .init(urlFilter: filter), action: .init(type: .block))
    }

    func testMergeAppendsAllowlist() throws {
        let base = try ContentBlockerRule.encode([rule("a"), rule("b")])
        let merged = try ContentBlockerMerger.merge(baseData: base, extraRules: ContentBlockerRule.allowlistRules(for: ["x.com"]))
        let decoded = try JSONDecoder().decode([ContentBlockerRule].self, from: merged)
        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(decoded.last?.action.type, .ignorePreviousRules)
    }

    func testMergeHandlesEmptyAndWhitespace() throws {
        XCTAssertTrue(try ContentBlockerMerger.merge(baseData: Data("  [ ]\n".utf8), extraRules: []).isEmpty)
        let onlyAllowlist = try ContentBlockerMerger.merge(baseData: Data("[]".utf8), extraRules: ContentBlockerRule.allowlistRules(for: ["x.com"]))
        XCTAssertEqual(try JSONDecoder().decode([ContentBlockerRule].self, from: onlyAllowlist).count, 1)
    }

    func testFileMergeWritesPlaceholderWhenEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("out.json")
        let url = try ContentBlockerMerger.merge(base: dir.appendingPathComponent("missing.json"), allowlist: [], output: out)
        let decoded = try JSONDecoder().decode([ContentBlockerRule].self, from: Data(contentsOf: url))
        XCTAssertEqual(decoded.count, 1)
    }
}

final class SettingsTests: XCTestCase {
    func tempPaths() -> SharedPaths {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return SharedPaths(root: dir)
    }

    func testRoundTripAndCatalogMerge() throws {
        let store = SettingsStore(paths: tempPaths())
        var settings = store.load()
        XCTAssertEqual(settings.lists.count, FilterCatalog.defaults.count)
        settings.lists.removeLast()
        settings.userRules = "||x.com^"
        try store.save(settings)
        let loaded = store.load()
        XCTAssertEqual(loaded.userRules, "||x.com^")
        XCTAssertEqual(loaded.lists.count, FilterCatalog.defaults.count, "new catalog lists are merged back in")
    }

    func testAllowlistToggle() {
        var settings = SieveSettings()
        XCTAssertTrue(settings.toggleAllowlist("WWW.Example.com"))
        XCTAssertEqual(settings.allowlist, ["example.com"])
        XCTAssertTrue(settings.isAllowlisted("shop.example.com"))
        XCTAssertFalse(settings.toggleAllowlist("example.com"))
        XCTAssertTrue(settings.allowlist.isEmpty)
    }

    func testUpdaterCompilesCachedLists() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        var settings = SieveSettings()
        for list in settings.lists where list.enabled {
            switch list.target {
            case .contentBlocker: try Data("||ads-\(list.id).com^\n##.ad".utf8).write(to: paths.listText(id: list.id))
            case .dns: try Data("0.0.0.0 dns-blocked.com".utf8).write(to: paths.listText(id: list.id))
            }
        }
        settings.userRules = "||user-blocked.com^"
        settings.allowlist = ["dns-blocked.com"]
        let updater = FilterUpdater(paths: paths)
        let result = try updater.compile(settings: settings)
        XCTAssertEqual(Set(result.changedShards), [.general, .privacy, .social, .annoyances, .custom])
        XCTAssertEqual(try updater.compile(settings: settings).changedShards, [], "unchanged output is not rewritten")

        let dns = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(dns.isBlocked("user-blocked.com"))
        XCTAssertFalse(dns.isBlocked("dns-blocked.com"), "allowlisted")

        // Rollback restores the previous shard.
        settings.userRules = "||other.com^"
        _ = try updater.compile(settings: settings)
        try updater.restoreBackup(.custom)
        XCTAssertTrue(String(decoding: try Data(contentsOf: paths.shard(.custom)), as: UTF8.self).contains("user-blocked"))
    }
}
