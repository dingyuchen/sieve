import FilterKit
@testable import SieveShared
import XCTest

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

    func testCatalogIDsGroupsAndDefaults() {
        let lists = FilterCatalog.defaults
        XCTAssertEqual(lists.count, 72)
        XCTAssertEqual(Set(lists.map(\.id)).count, 72)
        XCTAssertEqual(lists.filter { $0.group != .dns }.count, 70)
        XCTAssertEqual(Set(lists.filter(\.enabled).map(\.id)), [
            "ublock-filters", "ublock-badware", "ublock-privacy", "ublock-unbreak",
            "ublock-quick-fixes", "easylist", "easyprivacy", "urlhaus-1", "plowe-0", "adguard-dns",
        ])
        XCTAssertEqual(FilterListGroup.allCases, [.dns, .builtIn, .ads, .privacy, .malware,
                                                  .multipurpose, .annoyances, .regions, .custom])
        XCTAssertEqual(FilterCatalog.entry(id: "urlhaus-1")?.group, .malware)
        XCTAssertEqual(FilterCatalog.entry(id: "JPN-1")?.group, .regions)
        XCTAssertNil(FilterCatalog.entry(id: "ublock-cookies-easylist"))
    }

    func testRegionalListsOnlyAutoEnableOnFirstLaunch() throws {
        let store = SettingsStore(paths: tempPaths())
        let initial = try store.load(preferredLanguages: ["de-CH", "zh-Hant-TW", "en"])
        let enabledRegions = { (settings: SieveSettings) in
            Set(settings.lists.filter { $0.group == .regions && $0.enabled }.map(\.id))
        }
        XCTAssertEqual(enabledRegions(initial), ["DEU-0", "CHN-0"])
        XCTAssertEqual(enabledRegions(try store.load(preferredLanguages: ["ja-JP"])), ["DEU-0", "CHN-0"])
        try store.update { settings in
            let index = try XCTUnwrap(settings.lists.firstIndex { $0.id == "DEU-0" })
            settings.lists[index].enabled = false
            settings.lists.removeAll { $0.id == "JPN-1" }
        }
        XCTAssertEqual(enabledRegions(try store.load(preferredLanguages: ["de-DE", "ja-JP"])), ["CHN-0"])
    }

    func testMergeRefreshesKnownListsAndDropsRetiredOnes() throws {
        let store = SettingsStore(paths: tempPaths())
        let oldURL = URL(string: "https://example.com/old")!
        let outdated = FilterListConfig(id: "easylist", name: "Old name", url: oldURL, enabled: false)
        let retired = FilterListConfig(id: "adguard-base", name: "Retired", url: oldURL, enabled: true)
        let custom = FilterListConfig(id: "mine", name: "Mine", url: oldURL, enabled: true, isCustom: true)
        XCTAssertEqual(retired.group, .custom)
        try store.update { $0.lists = [outdated, retired, custom] }
        let loaded = try store.load(preferredLanguages: ["ja-JP"])
        var updated = try XCTUnwrap(FilterCatalog.entry(id: "easylist"))
        updated.enabled = false
        XCTAssertEqual(loaded.lists.first { $0.id == "easylist" }, updated)
        XCTAssertEqual(loaded.lists.first { $0.id == custom.id }, custom)
        XCTAssertNil(loaded.lists.first { $0.id == retired.id })
        XCTAssertEqual(loaded.lists.first { $0.id == "JPN-1" }?.enabled, false)
    }

    func testSetAllowlisted() {
        var settings = SieveSettings()
        XCTAssertTrue(settings.setAllowlisted("WWW.Example.com", true))
        XCTAssertEqual(settings.allowlist, ["example.com"])
        XCTAssertTrue(settings.isAllowlisted("shop.example.com"))
        XCTAssertFalse(settings.setAllowlisted("example.com", false))
        XCTAssertTrue(settings.allowlist.isEmpty)
        // Repeating an edit keeps the same state.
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
            let data = Data("0.0.0.0 dns-blocked.com".utf8)
            try data.write(to: paths.listText(id: list.id))
            try DownloadsStore(paths: paths).update {
                $0[list.id] = DownloadRecord(sha256: Digest.sha256(data), sourceURL: list.url)
            }
        }
        settings.userRules = "||user-blocked.com^\n@@||allowed.dns-blocked.com^"
        settings.allowlist = ["dns-blocked.com"]
        let updater = FilterUpdater(paths: paths)
        let result = try await updater.compile(settings: settings)
        XCTAssertTrue(result.dnsChanged)
        XCTAssertEqual(result.dnsDomainCount, 2)
        let again = try await updater.compile(settings: settings)
        XCTAssertFalse(again.dnsChanged)

        let dns = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(dns.isBlocked("user-blocked.com"))
        XCTAssertFalse(dns.isBlocked("allowed.dns-blocked.com"))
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
        XCTAssertEqual(try store.load(preferredLanguages: ["en-US"]), SieveSettings(), "missing: defaults")
        try Data("{ damaged".utf8).write(to: paths.settings)
        XCTAssertThrowsError(try store.load()) { error in
            guard case SettingsStore.ReadError.damaged = error else { return XCTFail("\(error)") }
        }
        let kept = try XCTUnwrap(store.setAsideIfDamaged())
        XCTAssertEqual(try Data(contentsOf: kept), Data("{ damaged".utf8), "the damaged file is kept")
        XCTAssertEqual(try store.load(preferredLanguages: ["en-US"]), SieveSettings())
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
