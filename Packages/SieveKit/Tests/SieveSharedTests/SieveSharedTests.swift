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
        // Damaged shards fail instead of becoming "no rules" (an empty blocker Safari would accept).
        for damaged in ["", "[{\"action\":", "{}", "[1]", "[{\"a\":1},"] {
            XCTAssertThrowsError(try ContentBlockerMerger.merge(baseData: Data(damaged.utf8), extraRules: []), damaged)
        }
        let onlyAllowlist = try ContentBlockerMerger.merge(baseData: Data("[]".utf8), extraRules: ContentBlockerRule.allowlistRules(for: ["x.com"]))
        XCTAssertEqual(try JSONDecoder().decode([ContentBlockerRule].self, from: onlyAllowlist).count, 1)
    }

    func testFileMergeHandsOverShardWithoutAllowlist() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = dir.appendingPathComponent("shard.json")
        try ContentBlockerRule.encode([rule("a")]).write(to: base)
        XCTAssertEqual(try ContentBlockerMerger.merge(base: base, allowlist: [], output: dir.appendingPathComponent("out.json")).url, base,
                       "no exemptions: the shard itself, uncopied")
        try Data("[{\"a\":".utf8).write(to: base)
        XCTAssertThrowsError(try ContentBlockerMerger.merge(base: base, allowlist: [], output: dir.appendingPathComponent("out.json")),
                             "still validated")
    }

    func testFileMergeWritesPlaceholderWhenEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("out.json")
        let merged = try ContentBlockerMerger.merge(base: dir.appendingPathComponent("missing.json"), allowlist: [], output: out)
        let decoded = try JSONDecoder().decode([ContentBlockerRule].self, from: Data(contentsOf: merged.url))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(merged.shardHash, Digest.sha256(Data("[]".utf8)), "a missing shard is served as no rules")
    }

    func testMergeReturnsHashOfBytesItRead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = dir.appendingPathComponent("shard.json")
        let old = try ContentBlockerRule.encode([rule("old")])
        try old.write(to: base)
        let merged = try ContentBlockerMerger.merge(base: base, allowlist: ["x.com"], output: dir.appendingPathComponent("out.json"))
        // The app publishes a new shard (atomically) after the merge read the old one.
        try ContentBlockerRule.encode([rule("new")]).write(to: base, options: .atomic)
        XCTAssertEqual(merged.shardHash, Digest.sha256(old))
        let served = try JSONDecoder().decode([ContentBlockerRule].self, from: Data(contentsOf: merged.url))
        XCTAssertEqual(served.first?.trigger.urlFilter, "old")

        let direct = try ContentBlockerMerger.merge(base: base, allowlist: [], output: dir.appendingPathComponent("out2.json"))
        XCTAssertEqual(direct.shardHash, try Digest.sha256(fileAt: base))
    }

    func testInaccessibleShardIsNotMissing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let shards = dir.appendingPathComponent("shards")
        try FileManager.default.createDirectory(at: shards, withIntermediateDirectories: true)
        let base = shards.appendingPathComponent("general.json")
        try ContentBlockerRule.encode([rule("a")]).write(to: base)
        // No search permission on its directory: it exists but can't be reached.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: shards.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shards.path) }
        XCTAssertThrowsError(try ContentBlockerMerger.merge(base: base, allowlist: [], output: dir.appendingPathComponent("out.json")),
                             "must fail, not hand Safari the empty placeholder")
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
        XCTAssertEqual(try store.load().lists.count, FilterCatalog.defaults.count)
        try store.update {
            $0.lists.removeLast()
            $0.userRules = "||x.com^"
        }
        let loaded = try store.load()
        XCTAssertEqual(loaded.userRules, "||x.com^")
        XCTAssertEqual(loaded.lists.count, FilterCatalog.defaults.count, "new catalog lists are merged back in")
    }

    func testSetAllowlisted() {
        var settings = SieveSettings()
        XCTAssertTrue(settings.setAllowlisted("WWW.Example.com", true))
        XCTAssertEqual(settings.allowlist, ["example.com"])
        XCTAssertTrue(settings.isAllowlisted("shop.example.com"))
        XCTAssertFalse(settings.setAllowlisted("example.com", false))
        XCTAssertTrue(settings.allowlist.isEmpty)
        // Setting a state is idempotent (a stale popup can't flip it the wrong way).
        XCTAssertTrue(settings.setAllowlisted("www.example.com", true))
        XCTAssertTrue(settings.setAllowlisted("example.com", true))
        XCTAssertEqual(settings.allowlist, ["example.com"])
        XCTAssertFalse(settings.setAllowlisted("example.com", false))
        XCTAssertFalse(settings.setAllowlisted("example.com", false))
        XCTAssertTrue(settings.allowlist.isEmpty)
    }

    func testUpdaterCompilesCachedLists() async throws {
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
        let result = try await updater.compile(settings: settings)
        XCTAssertEqual(Set(result.changedShards), [.general, .privacy, .social, .annoyances, .custom])
        let again = try await updater.compile(settings: settings)
        XCTAssertEqual(again.changedShards, [], "unchanged output is not rewritten")
        XCTAssertFalse(again.dnsChanged)

        let dns = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(dns.isBlocked("user-blocked.com"))
        XCTAssertTrue(dns.isBlocked("dns-blocked.com"), "the user allowlist is applied live by the tunnel, not baked in")
    }

    func testConcurrentUpdatesDontLoseWrites() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let store = SettingsStore(paths: paths)
        DispatchQueue.concurrentPerform(iterations: 20) { i in
            try? store.update { $0.allowlist.append("site\(i).com") }
        }
        XCTAssertEqual(try store.load().allowlist.count, 20)
    }

    func testDamagedSettingsAreNeverOverwrittenWithDefaults() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        try Data("{ damaged".utf8).write(to: paths.settings)
        XCTAssertThrowsError(try SettingsStore(paths: paths).update { $0.allowlist.append("x.com") })
        XCTAssertEqual(try Data(contentsOf: paths.settings), Data("{ damaged".utf8))
    }

    func testLoadTellsMissingFromDamaged() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let store = SettingsStore(paths: paths)
        XCTAssertEqual(try store.load(), SieveSettings(), "missing: defaults")
        try Data("{ damaged".utf8).write(to: paths.settings)
        XCTAssertThrowsError(try store.load()) { error in
            guard case SettingsStore.ReadError.damaged = error else { return XCTFail("\(error)") }
        }
        let kept = try XCTUnwrap(store.setAsideIfDamaged())
        XCTAssertEqual(try Data(contentsOf: kept), Data("{ damaged".utf8), "the damaged file is kept")
        XCTAssertEqual(try store.load(), SieveSettings())
    }

    func testUnreadableSettingsAreNotDefaults() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: paths.settings, withIntermediateDirectories: true)  // exists, can't be read as a file
        XCTAssertThrowsError(try SettingsStore(paths: paths).load()) { error in
            guard case SettingsStore.ReadError.unreadable = error else { return XCTFail("\(error)") }
        }
    }

    func testRepairedSettingsAreNotSetAside() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let store = SettingsStore(paths: paths)
        try store.update { $0.userRules = "||repaired.example^" }
        XCTAssertNil(try store.setAsideIfDamaged())
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.settings.path))
    }
}
