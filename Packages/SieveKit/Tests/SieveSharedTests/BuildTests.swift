import FilterKit
import SieveShared
import XCTest

final class BuildTests: XCTestCase {
    private func paths() throws -> SharedPaths {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return SharedPaths(root: root)
    }

    private func list(_ id: String, enabled: Bool = true) -> FilterListConfig {
        FilterListConfig(id: id, name: id, url: URL(string: "https://example.com/\(id)")!,
                         target: .contentBlocker(.general), enabled: enabled)
    }

    func testFingerprintIncludesOnlyBuildInputs() {
        let settings = SieveSettings(lists: [list("a"), list("b", enabled: false), list("c")])
        let downloads = ["a": DownloadRecord(sha256: "a1"), "b": DownloadRecord(sha256: "b1")]
        func fingerprint(_ settings: SieveSettings, _ downloads: [String: DownloadRecord]) -> String {
            BuildInputs.fingerprint(settings: settings, downloads: downloads)
        }
        let original = fingerprint(settings, downloads)
        XCTAssertEqual(fingerprint(settings, downloads), original)

        var edited = settings
        edited.lists[0].enabled = false
        XCTAssertNotEqual(fingerprint(edited, downloads), original)
        edited = settings
        edited.lists[1].enabled = true
        XCTAssertNotEqual(fingerprint(edited, downloads), original)
        edited = settings
        edited.lists[0].target = .dns
        XCTAssertNotEqual(fingerprint(edited, downloads), original)
        edited = settings
        edited.userRules = "||example.com^"
        XCTAssertNotEqual(fingerprint(edited, downloads), original)

        var updatedDownloads = downloads
        updatedDownloads["a"]?.sha256 = "a2"
        XCTAssertNotEqual(fingerprint(settings, updatedDownloads), original)
        updatedDownloads = downloads
        updatedDownloads["b"]?.sha256 = "b2"
        XCTAssertEqual(fingerprint(settings, updatedDownloads), original)

        edited = settings
        edited.allowlist = ["example.com"]
        edited.dnsEnabled = true
        edited.dnsUpstream = .quad9
        edited.lists.reverse()
        XCTAssertEqual(fingerprint(edited, downloads), original)
    }

    func testPublishChangesOnlyDifferentFilesAndClearsTheirRejections() throws {
        let paths = try paths()
        let updater = FilterUpdater(paths: paths)
        let settings = SieveSettings(lists: [])
        let output = try updater.build(settings: settings)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: paths.root.path), [])
        _ = try updater.publish(output, fingerprint: "first")
        XCTAssertEqual(BuildRecord.load(paths: paths)?.fingerprint, "first")

        let store = SafariStateStore(paths: paths)
        try store.update {
            $0[.general] = SafariShardState(lastError: "general error", rejected: "general rejection")
            $0[.custom] = SafariShardState(lastError: "custom error", rejected: "custom rejection")
        }
        let original = try FileManager.default.attributesOfItem(atPath: paths.shard(.general).path)
        let unchanged = try updater.publish(output, fingerprint: "same output")
        XCTAssertEqual(unchanged.changedShards, [])
        XCTAssertFalse(unchanged.dnsChanged)
        let after = try FileManager.default.attributesOfItem(atPath: paths.shard(.general).path)
        XCTAssertEqual(after[.systemFileNumber] as? NSNumber, original[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(after[.modificationDate] as? Date, original[.modificationDate] as? Date)
        XCTAssertEqual(store.load()[.custom]?.rejected, "custom rejection")

        var edited = settings
        edited.userRules = "||ads.example.com^"
        let changed = try updater.publish(updater.build(settings: edited), fingerprint: "edited")
        XCTAssertEqual(changed.changedShards, [.custom])
        XCTAssertEqual(BuildRecord.load(paths: paths)?.fingerprint, "edited")
        XCTAssertNil(store.load()[.custom]?.rejected)
        XCTAssertEqual(store.load()[.custom]?.lastError, "custom error")
        XCTAssertEqual(store.load()[.general]?.rejected, "general rejection")
    }

    func testFailedPublishKeepsPreviousBuildRecord() throws {
        let paths = try paths()
        let updater = FilterUpdater(paths: paths)
        var settings = SieveSettings(lists: [])
        _ = try updater.publish(updater.build(settings: settings), fingerprint: "old")
        let previous = try XCTUnwrap(BuildRecord.load(paths: paths))
        try FileManager.default.removeItem(at: paths.advancedRules)
        try FileManager.default.createDirectory(at: paths.advancedRules, withIntermediateDirectories: false)

        settings.userRules = "||new.example^"
        XCTAssertThrowsError(try updater.publish(updater.build(settings: settings), fingerprint: "new"))
        XCTAssertTrue(try DNSBlocklist(contentsOf: paths.dnsBlocklist).isBlocked("new.example"))
        XCTAssertEqual(BuildRecord.load(paths: paths), previous)
    }

    func testDownloadRecordsSuccessNotModifiedAndFailure() async throws {
        let paths = try paths()
        let updater = FilterUpdater(paths: paths)
        let store = DownloadsStore(paths: paths)
        let list = list("example")
        let data = Data("||ads.example^".utf8)
        let stale = DownloadRecord(sha256: "stale", etag: "stale", date: .distantPast)
        try store.update { $0[list.id] = stale }

        let downloaded = await updater.download([list], using: FakeDownloader(previous: nil, result:
            .downloaded(data, etag: "new", lastModified: "Wed, 21 Oct 2015 07:28:00 GMT")))
        XCTAssertEqual(downloaded, [list.id: nil])
        XCTAssertEqual(try Data(contentsOf: paths.listText(id: list.id)), data)
        let first = try XCTUnwrap(store.load()[list.id])
        XCTAssertEqual(first.sha256, Digest.sha256(data))
        XCTAssertEqual(first.etag, "new")
        XCTAssertEqual(first.lastModified, "Wed, 21 Oct 2015 07:28:00 GMT")
        XCTAssertNotNil(first.date)
        XCTAssertEqual(first.lastAttempt, first.date)
        XCTAssertNil(first.lastError)

        let failed = await updater.download([list], using: FakeDownloader(previous: first, result: .failed("offline")))
        XCTAssertEqual(failed, [list.id: "offline"])
        var failedRecord = first
        failedRecord.lastError = "offline"
        let failedAttempt = try XCTUnwrap(store.load()[list.id]?.lastAttempt)
        XCTAssertGreaterThan(failedAttempt, try XCTUnwrap(first.date), "a failure records the attempt")
        failedRecord.lastAttempt = failedAttempt
        XCTAssertEqual(store.load()[list.id], failedRecord, "but not a successful check")
        XCTAssertEqual(try Data(contentsOf: paths.listText(id: list.id)), data)

        failedRecord.date = .distantPast
        try store.update { $0[list.id] = failedRecord }
        let unchanged = await updater.download([list], using: FakeDownloader(previous: failedRecord, result: .notModified))
        XCTAssertEqual(unchanged, [list.id: nil])
        let checked = try XCTUnwrap(store.load()[list.id])
        XCTAssertGreaterThan(try XCTUnwrap(checked.date), .distantPast)
        XCTAssertEqual(checked.lastAttempt, checked.date)
        XCTAssertEqual(checked.sha256, first.sha256)
        XCTAssertEqual(checked.etag, first.etag)
        XCTAssertNil(checked.lastError)
        XCTAssertEqual(try Data(contentsOf: paths.listText(id: list.id)), data)
    }

    func testDownloadIsDue() {
        let now = Date.now
        func due(_ record: DownloadRecord?, hasText: Bool = true) -> Bool {
            DownloadRecord.isDue(record, hasText: hasText, now: now, refreshInterval: 24 * 3600, retryInterval: 3600,
                                 missingTextRetryInterval: 60)
        }
        XCTAssertTrue(due(nil, hasText: false), "never checked")
        XCTAssertTrue(due(DownloadRecord()), "never checked")
        let recent = now.addingTimeInterval(-30)
        let minutesAgo = now.addingTimeInterval(-2 * 60)
        let hoursAgo = now.addingTimeInterval(-2 * 3600)
        let daysAgo = now.addingTimeInterval(-2 * 24 * 3600)
        XCTAssertFalse(due(DownloadRecord(date: hoursAgo, lastAttempt: hoursAgo)))
        XCTAssertTrue(due(DownloadRecord(date: daysAgo, lastAttempt: daysAgo)))
        XCTAssertTrue(due(DownloadRecord(date: hoursAgo, lastAttempt: hoursAgo), hasText: false))
        XCTAssertFalse(due(DownloadRecord(date: hoursAgo), hasText: true), "records written before lastAttempt")
        // Failures wait the retry interval whatever `date` says, or the short one with no text.
        XCTAssertFalse(due(DownloadRecord(date: daysAgo, lastAttempt: recent, lastError: "offline")))
        XCTAssertFalse(due(DownloadRecord(date: daysAgo, lastAttempt: minutesAgo, lastError: "offline")))
        XCTAssertTrue(due(DownloadRecord(date: daysAgo, lastAttempt: hoursAgo, lastError: "offline")))
        XCTAssertFalse(due(DownloadRecord(lastAttempt: recent, lastError: "offline"), hasText: false))
        XCTAssertTrue(due(DownloadRecord(lastAttempt: minutesAgo, lastError: "offline"), hasText: false))
    }

    func testServedCounterAndShardState() throws {
        let paths = try paths()
        let served = ServedStore(paths: paths)
        XCTAssertNil(served.read(.general))
        for counter in 1...3 {
            try served.recordServe(.general, shardHash: "hash-\(counter)", allowlistDigest: "digest-\(counter)")
            let record = try XCTUnwrap(served.read(.general))
            XCTAssertEqual(record.counter, counter)
            XCTAssertEqual(record.shardHash, "hash-\(counter)")
            XCTAssertEqual(record.allowlistDigest, "digest-\(counter)")
        }

        let safari = SafariStateStore(paths: paths)
        try safari.update(.general) { $0.loadedShardHash = "first" }
        try safari.update(.custom) { $0.lastError = "custom error" }
        try safari.update(.general) { $0.loadedAllowlistDigest = "digest" }
        XCTAssertEqual(safari.load()[.general], SafariShardState(loadedShardHash: "first", loadedAllowlistDigest: "digest"))
        XCTAssertEqual(safari.load()[.custom], SafariShardState(lastError: "custom error"))

        try Data("{damaged".utf8).write(to: paths.safariState)
        XCTAssertEqual(safari.load(), [:])
        try safari.update(.custom) { $0.rejected = "rejected" }
        XCTAssertEqual(safari.load(), [.custom: SafariShardState(rejected: "rejected")])
    }

    func testSettingsDecodeOldKeys() throws {
        let paths = try paths()
        let list = list("old")
        let settings = SieveSettings(lists: [list], userRules: "||old.example^", allowlist: ["example.org"])
        let data = try JSONEncoder().encode(settings)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["lastConversion"] = ["date": 0]
        json["allowlistRevision"] = 7
        var lists = try XCTUnwrap(json["lists"] as? [[String: Any]])
        lists[0]["lastUpdated"] = 0
        lists[0]["lastError"] = "offline"
        json["lists"] = lists
        try JSONSerialization.data(withJSONObject: json).write(to: paths.settings)

        let loaded = try SettingsStore(paths: paths).load()
        XCTAssertEqual(loaded.lists.first, list)
        XCTAssertEqual(loaded.userRules, settings.userRules)
        XCTAssertEqual(loaded.allowlist, settings.allowlist)
    }
}

private struct FakeDownloader: ListDownloading {
    let previous: DownloadRecord?
    let result: FetchResult

    func fetch(_ list: FilterListConfig, previous: DownloadRecord?) async -> FetchResult {
        XCTAssertEqual(previous, self.previous)
        return result
    }
}
