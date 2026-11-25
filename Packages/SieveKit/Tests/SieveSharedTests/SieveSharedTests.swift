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
        XCTAssertEqual(try ContentBlockerMerger.merge(base: base, allowlist: [], output: dir.appendingPathComponent("out.json")), base,
                       "no exemptions: the shard itself, uncopied")
        try Data("[{\"a\":".utf8).write(to: base)
        XCTAssertThrowsError(try ContentBlockerMerger.merge(base: base, allowlist: [], output: dir.appendingPathComponent("out.json")),
                             "still validated")
    }

    func testFileMergeWritesPlaceholderWhenEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("out.json")
        let url = try ContentBlockerMerger.merge(base: dir.appendingPathComponent("missing.json"), allowlist: [], output: out)
        let decoded = try JSONDecoder().decode([ContentBlockerRule].self, from: Data(contentsOf: url))
        XCTAssertEqual(decoded.count, 1)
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
        var settings = store.load()
        XCTAssertEqual(settings.lists.count, FilterCatalog.defaults.count)
        settings.lists.removeLast()
        settings.userRules = "||x.com^"
        try store.save(settings)
        let loaded = store.load()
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

        let dns = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(dns.isBlocked("user-blocked.com"))
        XCTAssertTrue(dns.isBlocked("dns-blocked.com"), "the user allowlist is applied live by the tunnel, not baked in")

        // Rollback restores the previous shard.
        settings.userRules = "||other.com^"
        _ = try await updater.compile(settings: settings)
        XCTAssertEqual(try updater.restoreBackup(.custom), result.ruleCounts[.custom])
        XCTAssertTrue(String(decoding: try Data(contentsOf: paths.shard(.custom)), as: UTF8.self).contains("user-blocked"))
    }

    func testUnconfirmedShardKeepsLastConfirmedBackup() async throws {
        let paths = tempPaths()
        try paths.createDirectories()
        var settings = SieveSettings()
        settings.lists = []
        let updater = FilterUpdater(paths: paths)
        let ledger = LoadLedger(paths: paths)
        settings.userRules = "||confirmed.com^"
        let confirmed = try await updater.compile(settings: settings, ledger: ledger)
        try ledger.recordLoaded(.custom, version: XCTUnwrap(ledger.fileVersion(.custom)), at: Date())
        settings.userRules = "||interrupted.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)  // backup = confirmed (it was loaded)
        // Safari never loaded "interrupted"; a newer conversion must not make it the backup.
        settings.userRules = "||newest.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)

        XCTAssertEqual(try updater.restoreBackup(.custom), confirmed.ruleCounts[.custom])
        XCTAssertTrue(String(decoding: try Data(contentsOf: paths.shard(.custom)), as: UTF8.self).contains("confirmed"))
    }

    func testConversionSummaryDecodesWithoutTruncatedCount() throws {
        let json = """
        {"date":0,"ruleCounts":{},"advancedRuleCount":0,"dnsDomainCount":0,"unsupportedCount":0,"reloadErrors":{}}
        """
        var summary = try JSONDecoder().decode(ConversionSummary.self, from: Data(json.utf8))
        XCTAssertNil(summary.truncatedCount)

        summary.truncatedCount = 3
        let encoded = try JSONEncoder().encode(summary)
        XCTAssertEqual(try JSONDecoder().decode(ConversionSummary.self, from: encoded).truncatedCount, 3)
    }

    func testRecordReloadsClearsConfirmedAndKeepsFailures() {
        struct Interrupted: Error {}
        var summary = ConversionSummary(date: Date(), ruleCounts: [:], advancedRuleCount: 0, dnsDomainCount: 0,
                                        unsupportedCount: 0, reloadErrors: ["general": "old", "social": "old"],
                                        rejectedRules: ["custom": "Kept the previous rules"])
        summary.recordReloads(attempted: [.general, .privacy], failures: [(.privacy, Interrupted())])
        XCTAssertEqual(Set(summary.reloadErrors.keys), ["social", "privacy"], "general confirmed; social not attempted")
        XCTAssertEqual(summary.retryableShards, [.privacy, .social])
        XCTAssertEqual(summary.problemShards, ["custom", "privacy", "social"], "rejections stay until a conversion")
        XCTAssertEqual(summary.reloadRevision, 1, "lets a running conversion notice newer outcomes")
    }

    func testApplyingOutcomeKeepsOtherAndNewerFailures() {
        struct Failed: Error {}
        let start = ConversionSummary(date: Date(), ruleCounts: [:], advancedRuleCount: 0, dnsDomainCount: 0,
                                      unsupportedCount: 0, truncatedCount: 2, reloadErrors: ["custom": "interrupted"])
        // A retry of Custom succeeds...
        var outcome = start
        outcome.recordReloads(attempted: [.custom], failures: [])
        // ...while the popup records an Ads failure in the stored summary.
        var stored = start
        stored.recordReloads(attempted: [.general], failures: [(.general, Failed())])

        let merged = stored.applying(outcome, attempted: [.custom], revisionBefore: start.reloadRevision)
        XCTAssertNotNil(merged.reloadErrors["general"], "a failure on a shard the retry never touched survives")
        XCTAssertNotNil(merged.reloadErrors["custom"], "ordering unknown: keep the stored failure, retry again")

        let alone = start.applying(outcome, attempted: [.custom], revisionBefore: start.reloadRevision)
        XCTAssertTrue(alone.reloadErrors.isEmpty, "without concurrent outcomes a confirmed shard is cleared")

        // A newer conversion replaced the summary: failures still carry over, successes don't clear.
        var popup = start
        popup.recordReloads(attempted: BlockerShard.allCases, failures: [(.social, Failed())])
        let newer = ConversionSummary(date: start.date.addingTimeInterval(60), ruleCounts: ["custom": 7], advancedRuleCount: 0,
                                      dnsDomainCount: 0, unsupportedCount: 0, truncatedCount: 3, reloadErrors: ["privacy": "pending"])
        let carried = newer.applying(popup, attempted: BlockerShard.allCases, revisionBefore: start.reloadRevision)
        XCTAssertNotNil(carried.reloadErrors["social"], "the popup's failure must stay retryable")
        XCTAssertNotNil(carried.reloadErrors["privacy"], "the newer conversion's pending shard isn't cleared")
        XCTAssertEqual(carried.ruleCounts["custom"], 7, "counts from an older snapshot don't apply")
        XCTAssertEqual(carried.truncatedCount, 3)

        // Only shards the operation actually restored take its rule count.
        var stale = start
        stale.ruleCounts["custom"] = 99
        var latest = start
        latest.ruleCounts["custom"] = 5
        XCTAssertEqual(latest.applying(stale, attempted: [.custom], revisionBefore: start.reloadRevision).ruleCounts["custom"], 5)
        XCTAssertEqual(latest.applying(stale, attempted: [.custom], restored: [.custom], revisionBefore: start.reloadRevision).ruleCounts["custom"], 99)
    }

    func testOldDNSFormatIsRebuiltOnce() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        var settings = SieveSettings()
        settings.lists = []
        settings.userRules = "||tracker.com^"
        let updater = FilterUpdater(paths: paths)
        // A v1 dns.bin had the user's allowlist baked in.
        var old = DNSBlocklistBuilder()
        old.add(listText: settings.userRules)
        old.allow("tracker.com")
        var v1 = old.build()
        v1.replaceSubrange(4..<8, with: [1, 0, 0, 0])
        try v1.write(to: paths.dnsBlocklist)
        XCTAssertFalse(try DNSBlocklist(contentsOf: paths.dnsBlocklist).isBlocked("tracker.com"), "v1 still loads")
        XCTAssertTrue(updater.dnsMigrationNeeded)

        try updater.migrateDNSBlocklistIfNeeded(settings: settings)
        XCTAssertTrue(try DNSBlocklist(contentsOf: paths.dnsBlocklist).isBlocked("tracker.com"))
        XCTAssertEqual(DNSBlocklist.storedVersion(at: paths.dnsBlocklist), DNSBlocklist.version, "format is in the file")
        XCTAssertFalse(updater.dnsMigrationNeeded)
        let migrated = try Data(contentsOf: paths.dnsBlocklist)
        settings.userRules = "||other.com^"
        try updater.migrateDNSBlocklistIfNeeded(settings: settings)
        XCTAssertEqual(try Data(contentsOf: paths.dnsBlocklist), migrated, "only once")
    }

    func testConcurrentUpdatesDontLoseWrites() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let store = SettingsStore(paths: paths)
        try store.save(SieveSettings())
        DispatchQueue.concurrentPerform(iterations: 20) { i in
            try? store.update { $0.allowlist.append("site\(i).com") }
        }
        XCTAssertEqual(store.load().allowlist.count, 20)
    }

    func testAllowlistRevisionCountsEveryEdit() {
        var settings = SieveSettings()
        let start = settings.allowlistRevision
        XCTAssertTrue(settings.setAllowlisted("example.com", true))
        XCTAssertFalse(settings.setAllowlisted("example.com", false))
        XCTAssertEqual(settings.allowlist, [], "back where it started...")
        XCTAssertNotEqual(settings.allowlistRevision, start, "...but the edits are visible")
    }

    func testRestoreKeepsConfirmedBackup() async throws {
        let paths = tempPaths()
        try paths.createDirectories()
        var settings = SieveSettings()
        settings.lists = []
        let updater = FilterUpdater(paths: paths)
        let ledger = LoadLedger(paths: paths)
        settings.userRules = "||confirmed.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)
        try ledger.recordLoaded(.custom, version: XCTUnwrap(ledger.fileVersion(.custom)), at: Date())
        settings.userRules = "||rejected.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)
        XCTAssertNotNil(try updater.restoreBackup(.custom))
        // Loading the restored rules was interrupted; the next version is rejected too.
        settings.userRules = "||also-rejected.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)
        XCTAssertNotNil(try updater.restoreBackup(.custom), "the confirmed rules are still there to go back to")
        XCTAssertTrue(String(decoding: try Data(contentsOf: paths.shard(.custom)), as: UTF8.self).contains("confirmed"))
        // Safari rejects the restored rules too: they are the backup, so there's nothing to go
        // back to (no copy over itself, no second compile of the same rules).
        var recorded = false
        XCTAssertNil(try updater.restoreBackup(.custom) { _ in recorded = true })
        XCTAssertFalse(recorded, "no rollback is recorded either")
    }

    func testLoadLedgerTracksTheLoadedFileVersion() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let ledger = LoadLedger(paths: paths)
        XCTAssertTrue(ledger.isLoaded(.custom), "no file, nothing to load")

        try Data("[1]".utf8).write(to: paths.shard(.custom), options: .atomic)
        XCTAssertEqual(ledger.unloadedShards(), [.custom])
        let a = try XCTUnwrap(ledger.fileVersion(.custom))
        try ledger.recordLoaded(.custom, version: a, at: Date())
        XCTAssertTrue(ledger.isLoaded(.custom))

        // Replaced with B and back with the same bytes: a different file, not the loaded one.
        try Data("[2]".utf8).write(to: paths.shard(.custom), options: .atomic)
        try Data("[1]".utf8).write(to: paths.shard(.custom), options: .atomic)
        XCTAssertFalse(ledger.isLoaded(.custom))

        // A load of a file that's no longer on disk isn't recorded.
        try ledger.recordLoaded(.custom, version: a, at: Date())
        XCTAssertFalse(ledger.isLoaded(.custom))

        // A slower process recording an older completion afterwards doesn't win.
        let current = try XCTUnwrap(ledger.fileVersion(.custom))
        try ledger.recordLoaded(.custom, version: current, allowlistDigest: "newer", at: Date())
        try ledger.recordLoaded(.custom, version: current, allowlistDigest: "older", at: Date().addingTimeInterval(-60))
        XCTAssertEqual(ledger.needsReload(allowlistDigest: "newer"), [], "the newer completion is kept")
        XCTAssertEqual(ledger.needsReload(allowlistDigest: "older"), [.custom])
    }

    func testAllowlistChangesMakeLoadedShardsOwed() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let ledger = LoadLedger(paths: paths)
        try Data("[1]".utf8).write(to: paths.shard(.custom), options: .atomic)
        let before = LoadLedger.allowlistDigest([])
        try ledger.recordLoaded(.custom, version: XCTUnwrap(ledger.fileVersion(.custom)), allowlistDigest: before, at: Date())
        XCTAssertEqual(ledger.needsReload(allowlistDigest: before), [])
        // e.g. the popup removed a site and its reload failed, or the app was killed first
        let after = LoadLedger.allowlistDigest(["example.com"])
        XCTAssertEqual(ledger.needsReload(allowlistDigest: after), [.custom])
        XCTAssertTrue(ledger.isLoaded(.custom), "the file itself stays confirmed: no rollback for this")
        XCTAssertEqual(LoadLedger.allowlistDigest(["B.com", "a.com"]), LoadLedger.allowlistDigest(["a.com", "b.com"]))
    }

    func testDamagedSettingsAreNeverOverwrittenWithDefaults() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        try Data("{ damaged".utf8).write(to: paths.settings)
        XCTAssertThrowsError(try SettingsStore(paths: paths).update { $0.allowlist.append("x.com") })
        XCTAssertEqual(try Data(contentsOf: paths.settings), Data("{ damaged".utf8))
    }

    func testStrictLoadTellsMissingFromDamaged() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let store = SettingsStore(paths: paths)
        XCTAssertEqual(try store.loadStrict(), SieveSettings(), "missing: defaults")
        try Data("{ damaged".utf8).write(to: paths.settings)
        XCTAssertThrowsError(try store.loadStrict()) { error in
            guard case SettingsStore.ReadError.damaged = error else { return XCTFail("\(error)") }
        }
        let kept = try XCTUnwrap(store.setAsideIfDamaged())
        XCTAssertEqual(try Data(contentsOf: kept), Data("{ damaged".utf8), "the damaged file is kept")
        XCTAssertEqual(try store.loadStrict(), SieveSettings())
    }

    func testUnreadableSettingsAreNotDefaults() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: paths.settings, withIntermediateDirectories: true)  // exists, can't be read as a file
        XCTAssertThrowsError(try SettingsStore(paths: paths).loadStrict()) { error in
            guard case SettingsStore.ReadError.unreadable = error else { return XCTFail("\(error)") }
        }
    }

    func testRepairedSettingsAreNotSetAside() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let store = SettingsStore(paths: paths)
        try store.save(SieveSettings())
        XCTAssertNil(try store.setAsideIfDamaged())
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.settings.path))
    }

    func testOnlyIfOwedSkipsCurrentShardsButWaitsForInFlightReloads() async throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let ledger = LoadLedger(paths: paths)
        try Data("[1]".utf8).write(to: paths.shard(.custom), options: .atomic)
        let version = try XCTUnwrap(ledger.fileVersion(.custom))
        let current = ledger.currentAllowlistDigest()
        let loadedAt = Date().addingTimeInterval(-10)
        try ledger.recordLoaded(.custom, version: version, allowlistDigest: current, at: loadedAt)

        // Already current: skipped (its record keeps the earlier completion time).
        try await BlockerReloader.reload(.custom, ledger: ledger, onlyIfOwed: true)
        XCTAssertEqual(try ledger.entries()[BlockerShard.custom.rawValue]?.time, loadedAt)

        // A reload still applying an older allowlist holds the lock and finishes after the
        // check would have run. The skip check waits for it and then reloads.
        let inFlight = Task {
            try await ShardLock.withLock(.custom, paths: paths) {
                try await Task.sleep(for: .milliseconds(300))
                try ledger.recordLoaded(.custom, version: version, allowlistDigest: "older", at: Date(), heldShardLock: true)
            }
        }
        try await Task.sleep(for: .milliseconds(50))  // let it take the lock
        try await BlockerReloader.reload(.custom, ledger: ledger, lockTimeout: .seconds(5), onlyIfOwed: true)
        try await inFlight.value
        XCTAssertEqual(ledger.needsReload(allowlistDigest: current), [], "reloaded after the older load, not skipped")
    }

    func testUnrecordedReloadLeavesShardOwed() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let ledger = LoadLedger(paths: paths)
        try Data("[1]".utf8).write(to: paths.shard(.custom), options: .atomic)
        let version = try XCTUnwrap(ledger.fileVersion(.custom))
        let digest = ledger.currentAllowlistDigest()
        try ledger.recordLoaded(.custom, version: version, allowlistDigest: digest, at: Date())
        XCTAssertTrue(ledger.isCurrent(.custom, version: version, allowlistDigest: digest))

        // Safari was asked to reload, and the process ended before recording the result.
        try ledger.markReloading(.custom)
        XCTAssertFalse(ledger.isCurrent(.custom, version: version, allowlistDigest: digest), "which allowlist is unknown")
        XCTAssertEqual(ledger.needsReload(allowlistDigest: digest), [.custom])
        XCTAssertTrue(ledger.isLoaded(.custom), "the file itself stays confirmed, for rollback decisions")
    }

    func testOnlyIfOwedNeverSkipsOnUnreadableInputs() async throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let ledger = LoadLedger(paths: paths)
        try Data("[1]".utf8).write(to: paths.shard(.custom), options: .atomic)
        let version = try XCTUnwrap(ledger.fileVersion(.custom))
        let empty = LoadLedger.allowlistDigest([])
        let loadedAt = Date().addingTimeInterval(-10)
        try ledger.recordLoaded(.custom, version: version, allowlistDigest: empty, at: loadedAt)

        // Damaged settings must not read as "empty allowlist, so already current".
        try Data("not json".utf8).write(to: paths.settings)
        XCTAssertNil(ledger.currentAllowlist())
        do {
            try await BlockerReloader.reload(.custom, ledger: ledger, onlyIfOwed: true)
            XCTFail("an unknown allowlist must not be reported as applied")
        } catch is BlockerReloader.AllowlistChangedError {}
        XCTAssertNotEqual(try ledger.entries()[BlockerShard.custom.rawValue]?.time, loadedAt, "reloaded, not skipped")
        XCTAssertEqual(ledger.needsReload(allowlistDigest: empty), [.custom], "and still owed")

        // A shard file that exists but can't be read isn't "no file, nothing to load".
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: paths.shard(.custom).path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.shard(.custom).path) }
        XCTAssertNil(ledger.fileVersion(.custom))
        XCTAssertFalse(ledger.isCurrent(.custom, version: nil, allowlistDigest: empty))
        XCTAssertEqual(ledger.needsReload(allowlistDigest: empty), [.custom], "owed, not skipped as missing")
        XCTAssertFalse(ledger.isLoaded(.custom))
        XCTAssertThrowsError(try ledger.isLoadedStrict(.custom), "unknown, so a backup decision mustn't guess")
        try FileManager.default.removeItem(at: paths.shard(.custom))
        XCTAssertTrue(ledger.isCurrent(.custom, version: nil, allowlistDigest: empty), "truly missing: nothing to load")
        XCTAssertEqual(ledger.needsReload(allowlistDigest: empty), [])
    }

    func testUnreadableLedgerIsNotDamage() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let ledger = LoadLedger(paths: paths)
        try Data("[1]".utf8).write(to: paths.shard(.custom), options: .atomic)
        let version = try XCTUnwrap(ledger.fileVersion(.custom))
        try ledger.recordLoaded(.custom, version: version, allowlistDigest: "a", at: Date())
        let file = paths.shardsDirectory.appendingPathComponent("loaded.json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        // Can't record that a reload is starting: don't reload unmarked.
        XCTAssertThrowsError(try ledger.markReloading(.custom)) { XCTAssertTrue($0 is LoadLedger.WriteError) }
        XCTAssertThrowsError(try ledger.isLoadedStrict(.custom)) { XCTAssertTrue($0 is LoadLedger.UnreadableError) }
        // Never reset: once readable again, it still has what was loaded.
        XCTAssertThrowsError(try ledger.recordLoaded(.custom, version: version, allowlistDigest: "b", at: Date()))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(ledger.needsReload(allowlistDigest: "a"), [])
    }

    func testUnreadableShardKeepsItsBackup() async throws {
        let paths = tempPaths()
        try paths.createDirectories()
        var settings = SieveSettings()
        settings.lists = []
        let updater = FilterUpdater(paths: paths)
        let ledger = LoadLedger(paths: paths)
        settings.userRules = "||confirmed.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)
        try ledger.recordLoaded(.custom, version: XCTUnwrap(ledger.fileVersion(.custom)), at: Date())
        settings.userRules = "||unconfirmed.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)  // backup = confirmed
        // The unconfirmed shard can't be read when the next conversion replaces it: whether
        // Safari loaded it is unknown, so the confirmed backup must survive.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: paths.shard(.custom).path)
        settings.userRules = "||newest.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)
        let backup = String(decoding: try Data(contentsOf: paths.shardBackup(.custom)), as: UTF8.self)
        XCTAssertTrue(backup.contains("confirmed") && !backup.contains("unconfirmed") && !backup.contains("newest"), backup)
    }

    func testShardLockExcludesOverlappingHolders() async throws {
        let paths = tempPaths()
        actor Probe { var inside = 0, most = 0
            func enter() { inside += 1; most = max(most, inside) }
            func leave() { inside -= 1 } }
        let probe = Probe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await ShardLock.withLock(.custom, paths: paths) {
                        await probe.enter(); try await Task.sleep(for: .milliseconds(20)); await probe.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        let most = await probe.most
        XCTAssertEqual(most, 1)
    }

    func testStaleSaveNeverMovesAllowlistRevisionBack() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let store = SettingsStore(paths: paths)
        try store.save(SieveSettings())
        let stale = store.load()  // e.g. the app's cached copy
        try store.update { _ = $0.setAllowlisted("example.com", true) }  // the popup adds a site
        let afterPopup = store.load().allowlistRevision
        try store.save(stale)  // the app saves its stale copy (which drops the site)
        let saved = store.load()
        XCTAssertEqual(saved.allowlist, [])
        XCTAssertNotEqual(saved.allowlistRevision, stale.allowlistRevision, "the change back is still a change")
        XCTAssertNotEqual(saved.allowlistRevision, afterPopup)
    }

    func testSaveNeverReplacesDamagedSettings() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        try Data("{ damaged".utf8).write(to: paths.settings)
        XCTAssertThrowsError(try SettingsStore(paths: paths).save(SieveSettings()))
        XCTAssertEqual(try Data(contentsOf: paths.settings), Data("{ damaged".utf8))
    }

    func testShardLockGivesUpInsteadOfWaitingForever() async throws {
        let paths = tempPaths()
        try await ShardLock.withLock(.custom, paths: paths) {
            do {
                try await ShardLock.withLock(.custom, paths: paths, timeout: .milliseconds(200)) { XCTFail("must not get in") }
                XCTFail("should time out")
            } catch is ShardLock.LockError {}
        }
        XCTAssertFalse(BlockerReloader.isRejection(ShardLock.LockError(underlying: POSIXError(.ETIMEDOUT))))
    }

    func testDamagedLedgerNeverAuthorisesRollback() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let ledger = LoadLedger(paths: paths)
        try Data("[1]".utf8).write(to: paths.shard(.custom), options: .atomic)
        try Data("not json".utf8).write(to: paths.shardsDirectory.appendingPathComponent("loaded.json"))
        XCTAssertThrowsError(try ledger.restoreIfUnloaded(.custom) { 1 }, "unknown state: keep the rules")
        XCTAssertEqual(ledger.unloadedShards(), [.custom], "but do reload")
        try ledger.recordLoaded(.custom, version: XCTUnwrap(ledger.fileVersion(.custom)), at: Date())
        XCTAssertTrue(ledger.isLoaded(.custom), "the next confirmed load heals it")
    }

    func testConversionProceedsWithDamagedLedger() async throws {
        let paths = tempPaths()
        try paths.createDirectories()
        var settings = SieveSettings()
        settings.lists = []
        let updater = FilterUpdater(paths: paths)
        let ledger = LoadLedger(paths: paths)
        settings.userRules = "||first.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)
        try Data("not json".utf8).write(to: paths.shardsDirectory.appendingPathComponent("loaded.json"))
        // Backup made while the ledger was readable: none yet for the first file.
        try Data("[{\"keep\":1}]".utf8).write(to: paths.shardBackup(.custom))
        settings.userRules = "||second.com^"
        _ = try await updater.compile(settings: settings, ledger: ledger)
        XCTAssertTrue(String(decoding: try Data(contentsOf: paths.shard(.custom)), as: UTF8.self).contains("second"))
        XCTAssertEqual(try Data(contentsOf: paths.shardBackup(.custom)), Data("[{\"keep\":1}]".utf8), "backup kept: load state unknown")
        XCTAssertThrowsError(try ledger.restoreIfUnloaded(.custom) { 1 }, "rollback stays blocked")
    }

    func testRollbackOnlyForUnloadedFiles() throws {
        let paths = tempPaths()
        try paths.createDirectories()
        let ledger = LoadLedger(paths: paths)
        try Data("[1]".utf8).write(to: paths.shard(.custom), options: .atomic)
        var restores = 0
        XCTAssertEqual(try ledger.restoreIfUnloaded(.custom) { restores += 1; return 1 }, 1, "never loaded: may roll back")
        try ledger.recordLoaded(.custom, version: XCTUnwrap(ledger.fileVersion(.custom)), at: Date())
        XCTAssertNil(try ledger.restoreIfUnloaded(.custom) { restores += 1; return 1 }, "loaded: keep it")
        XCTAssertEqual(restores, 1)
        XCTAssertFalse(BlockerReloader.isRejection(LoadLedger.WriteError(underlying: CocoaError(.fileWriteOutOfSpace))))
        XCTAssertFalse(BlockerReloader.isRejection(ShardLock.LockError(underlying: POSIXError(.EIO))))
        XCTAssertFalse(BlockerReloader.isRejection(BlockerReloader.AllowlistChangedError()))
    }

    func testInterruptedConversionIsMarkedPending() async throws {
        let paths = tempPaths()
        try paths.createDirectories()
        var settings = SieveSettings()
        settings.lists = []
        settings.userRules = "||a.com^"
        let updater = FilterUpdater(paths: paths)
        _ = try await updater.compile(settings: settings)
        XCTAssertFalse(updater.conversionPending, "finished: nothing pending")

        // Publishing stops part-way (here: the advanced rules can't be written).
        try FileManager.default.removeItem(at: paths.advancedRules)
        try FileManager.default.createDirectory(at: paths.advancedRules, withIntermediateDirectories: true)
        settings.userRules = "||b.com^"
        do { _ = try await updater.compile(settings: settings); XCTFail("should fail") } catch {}
        XCTAssertTrue(updater.conversionPending, "the next launch must convert again")
        XCTAssertTrue(updater.conversionPublishing, "outputs were being replaced: finish from cache")
        try updater.markConversionPending()
        XCTAssertFalse(updater.conversionPublishing, "a newer edit isn't that interrupted publish: fetch what it needs")

        try FileManager.default.removeItem(at: paths.advancedRules)
        _ = try await updater.compile(settings: settings)
        XCTAssertFalse(updater.conversionPending)

        // An edit saved while a conversion of older inputs runs keeps the conversion owed.
        let older = try updater.beginConversion()
        try updater.markConversionPending()
        _ = try await updater.compile(settings: settings, generation: older)
        XCTAssertTrue(updater.conversionPending, "the caller finishes its own generation")
        try updater.finishConversion(older)
        XCTAssertTrue(updater.conversionPending, "the newer edit still needs converting")
        _ = try await updater.compile(settings: settings)
        XCTAssertFalse(updater.conversionPending)

        // Inputs about to change (saved rules, new list text): owed until converted.
        try updater.markConversionPending()
        XCTAssertTrue(updater.conversionPending)
        _ = try await updater.compile(settings: settings)
        XCTAssertFalse(updater.conversionPending)
    }

    func testRollbackIsRecordedBeforeTheFileIsReplaced() async throws {
        let paths = tempPaths()
        try paths.createDirectories()
        var settings = SieveSettings()
        settings.lists = []
        let updater = FilterUpdater(paths: paths)
        settings.userRules = "||confirmed.com^"
        let confirmed = try await updater.compile(settings: settings)
        settings.userRules = "||rejected.com^"
        _ = try await updater.compile(settings: settings)
        var seen: (count: Int, stillRejected: Bool)?
        let restored = try updater.restoreBackup(.custom) { count in
            let onDisk = String(decoding: try Data(contentsOf: paths.shard(.custom)), as: UTF8.self)
            seen = (count, onDisk.contains("rejected"))
        }
        XCTAssertEqual(seen?.count, confirmed.ruleCounts[.custom], "told the restored count up front")
        XCTAssertEqual(seen?.stillRejected, true, "before the replacement")
        XCTAssertEqual(restored, confirmed.ruleCounts[.custom])
        XCTAssertTrue(String(decoding: try Data(contentsOf: paths.shard(.custom)), as: UTF8.self).contains("confirmed"))

        // If the record can't be saved, nothing is replaced and no staged copy is left.
        settings.userRules = "||rejected-again.com^"
        _ = try await updater.compile(settings: settings)
        struct RecordFailed: Error {}
        XCTAssertThrowsError(try updater.restoreBackup(.custom) { _ in throw RecordFailed() })
        XCTAssertTrue(String(decoding: try Data(contentsOf: paths.shard(.custom)), as: UTF8.self).contains("rejected-again"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.shardsDirectory.appendingPathComponent(".custom.restore.json").path))
    }

    func testRestoreWithoutBackupKeepsNewShard() async throws {
        let paths = tempPaths()
        try paths.createDirectories()
        var settings = SieveSettings()
        settings.lists = []
        settings.userRules = "||first-run.com^"
        let updater = FilterUpdater(paths: paths)
        _ = try await updater.compile(settings: settings)

        // First conversion: nothing to roll back to, so the new rules must survive.
        XCTAssertNil(try updater.restoreBackup(.custom))
        XCTAssertTrue(String(decoding: try Data(contentsOf: paths.shard(.custom)), as: UTF8.self).contains("first-run"))
    }

    func testReloadRetriesTransientFailures() async throws {
        struct Interrupted: Error {}
        var calls = 0
        try await BlockerReloader.withRetries(attempts: 3, delay: .milliseconds(1)) {
            calls += 1
            if calls < 3 { throw Interrupted() }
        }
        XCTAssertEqual(calls, 3, "succeeds on the third attempt")

        calls = 0
        do {
            try await BlockerReloader.withRetries(attempts: 2, delay: .milliseconds(1)) { calls += 1; throw Interrupted() }
            XCTFail("should rethrow after the last attempt")
        } catch is Interrupted {}
        XCTAssertEqual(calls, 2)

        calls = 0
        do {
            try await BlockerReloader.withRetries(attempts: 3, delay: .milliseconds(1), shouldRetry: { _ in false }) {
                calls += 1; throw Interrupted()
            }
            XCTFail("should rethrow a permanent error")
        } catch is Interrupted {}
        XCTAssertEqual(calls, 1, "permanent errors are not retried")
    }

    func testCancelledBatchThrowsInsteadOfReportingFailures() async {
        let task = Task { () -> Result<[(BlockerShard, Error)], Error> in
            withUnsafeCurrentTask { $0?.cancel() }
            do { return .success(try await BlockerReloader.reload(BlockerShard.allCases)) } catch { return .failure(error) }
        }
        guard case .failure(let error) = await task.value else { return XCTFail("cancellation must not look like a result") }
        XCTAssertTrue(error is CancellationError)
    }

    func testOnlyLoadingInterruptedIsTransient() {
        XCTAssertTrue(BlockerReloader.isTransient(NSError(domain: "SFErrorDomain", code: 3)))
        XCTAssertFalse(BlockerReloader.isTransient(NSError(domain: "SFErrorDomain", code: 1)))
        XCTAssertFalse(BlockerReloader.isTransient(NSError(domain: NSCocoaErrorDomain, code: 3)))
    }

    func testOnlyRuleProblemsTriggerRollback() {
        XCTAssertFalse(BlockerReloader.isRejection(NSError(domain: "SFErrorDomain", code: 3)), "interrupted")
        XCTAssertFalse(BlockerReloader.isRejection(NSError(domain: "SFErrorDomain", code: 1)), "no extension")
        XCTAssertFalse(BlockerReloader.isRejection(CancellationError()))
        XCTAssertTrue(BlockerReloader.isRejection(NSError(domain: "WKErrorDomain", code: 6)), "compile failed")
        XCTAssertFalse(BlockerReloader.isRejection(NSError(domain: "SFErrorDomain", code: 2)), "extension returned nothing")
        XCTAssertFalse(BlockerReloader.isRejection(NSError(domain: "SFErrorDomain", code: 100)), "entitlement/internal: not the rules")
        XCTAssertFalse(BlockerReloader.isRejection(NSError(domain: "WKErrorDomain", code: 7)), "other WebKit store errors")
    }

    func testSerialGateNeverOverlaps() async throws {
        actor Probe {
            var running = 0, maxRunning = 0, order: [Int] = []
            func enter(_ i: Int) { running += 1; maxRunning = max(maxRunning, running); order.append(i) }
            func leave() { running -= 1 }
        }
        let gate = SerialGate(), probe = Probe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                group.addTask {
                    try await gate.run {
                        await probe.enter(i)
                        try await Task.sleep(for: .milliseconds(5))
                        await probe.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        let maxRunning = await probe.maxRunning, count = await probe.order.count
        XCTAssertEqual(maxRunning, 1)
        XCTAssertEqual(count, 8)
    }
}
