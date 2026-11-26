import FilterKit
import Foundation
@testable import SieveShared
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
                         enabled: enabled)
    }

    func testFingerprintIncludesOnlyBuildInputs() {
        let settings = SieveSettings(lists: [list("a"), list("b", enabled: false), list("c")])
        let downloads = ["a": DownloadRecord(sha256: "a1", sourceURL: settings.lists[0].url),
                         "b": DownloadRecord(sha256: "b1", sourceURL: settings.lists[1].url)]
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

    func testPublishKeepsIdenticalDNSFileAndUpdatesBuildRecord() throws {
        let paths = try paths()
        let updater = FilterUpdater(paths: paths)
        var settings = SieveSettings(lists: [])
        let output = try updater.build(settings: settings)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: paths.root.path), [])
        XCTAssertTrue(try updater.publish(output, fingerprint: "first").dnsChanged)
        XCTAssertEqual(BuildRecord.load(paths: paths)?.fingerprint, "first")

        let original = try FileManager.default.attributesOfItem(atPath: paths.dnsBlocklist.path)
        XCTAssertFalse(try updater.publish(output, fingerprint: "same output").dnsChanged)
        let after = try FileManager.default.attributesOfItem(atPath: paths.dnsBlocklist.path)
        XCTAssertEqual(after[.systemFileNumber] as? NSNumber, original[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(after[.modificationDate] as? Date, original[.modificationDate] as? Date)
        XCTAssertEqual(BuildRecord.load(paths: paths)?.fingerprint, "same output")

        settings.userRules = "||ads.example.com^"
        XCTAssertTrue(try updater.publish(updater.build(settings: settings), fingerprint: "edited").dnsChanged)
        XCTAssertEqual(BuildRecord.load(paths: paths)?.dnsDomainCount, 1)
    }

    func testFailedPublishKeepsPreviousBuildRecord() throws {
        let paths = try paths()
        let updater = FilterUpdater(paths: paths)
        var settings = SieveSettings(lists: [])
        _ = try updater.publish(updater.build(settings: settings), fingerprint: "old")
        let previous = try XCTUnwrap(BuildRecord.load(paths: paths))
        try FileManager.default.removeItem(at: paths.dnsBlocklist)
        try FileManager.default.createDirectory(at: paths.dnsBlocklist, withIntermediateDirectories: false)

        settings.userRules = "||new.example^"
        XCTAssertThrowsError(try updater.publish(updater.build(settings: settings), fingerprint: "new"))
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
        let first = try XCTUnwrap(store.load()[list.id])
        let cached = paths.listText(id: list.id, digest: Digest.sha256(data))
        XCTAssertEqual(try Data(contentsOf: cached), data)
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
        XCTAssertEqual(try Data(contentsOf: cached), data)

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
        XCTAssertEqual(try Data(contentsOf: cached), data)
    }

    func testHTTPPartialContentKeepsCommittedSnapshot() async throws {
        let paths = try paths()
        let updater = FilterUpdater(paths: paths)
        let list = list("example")
        let full = Data("||original.example^".utf8)
        _ = await updater.download([list], using: FakeDownloader(previous: nil, result:
            .downloaded(full, etag: "full", lastModified: nil)))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PartialContentProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let errors = await updater.download([list], session: session)
        XCTAssertEqual(errors, [list.id: "HTTP 206"])
        let record = try XCTUnwrap(DownloadsStore(paths: paths).load()[list.id])
        let digest = Digest.sha256(full)
        XCTAssertEqual(record.sha256, digest)
        XCTAssertEqual(record.etag, "full")
        XCTAssertEqual(try Data(contentsOf: paths.listText(id: list.id, digest: digest)), full)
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

    func testListDomainCountsIncludeDuplicatesBeforeDeduplication() async throws {
        let paths = try paths()
        try paths.createDirectories()
        let first = Data("""
            0.0.0.0 one.example two.example
            ||one.example^
            @@||two.example^
            one.example##.ad
            """.utf8)
        let second = Data("""
            ||one.example^$important
            !#if ext_ubol
            ||skipped.example^
            !#endif
            """.utf8)
        let disabled = Data("||disabled.example^".utf8)
        let settings = SieveSettings(lists: [list("first"), list("second"), list("disabled", enabled: false)],
                                     userRules: "||one.example^\n||three.example^\n@@||allowed.example^")
        let store = DownloadsStore(paths: paths)
        for (list, data) in zip(settings.lists, [first, second, disabled]) {
            try data.write(to: paths.listText(id: list.id))
            try store.update { $0[list.id] = DownloadRecord(sha256: Digest.sha256(data), sourceURL: list.url) }
        }
        let updater = FilterUpdater(paths: paths)
        let result = try await updater.compile(settings: settings)
        let record = try XCTUnwrap(BuildRecord.load(paths: paths))
        XCTAssertEqual(record.listDomainCounts, ["first": 3, "second": 1, "user-rules": 2])
        XCTAssertEqual(result.dnsDomainCount, 3)
        XCTAssertEqual(record.dnsDomainCount, 3)
    }

    func testLegacyBuildRecordDecodesAndForcesRebuild() throws {
        let paths = try paths()
        let settings = SieveSettings(lists: [])
        // Version 2 followed by the empty user rules, framed as in the old compiler.
        let fingerprint = Digest.sha256(Data("1:20:".utf8))
        let legacy = Data("""
            {"fingerprint":"\(fingerprint)","date":123,"dnsDomainCount":42,"ruleCounts":{"general":100},
             "advancedRuleCount":2,"unsupportedCount":4,"truncatedCount":0}
            """.utf8)
        try legacy.write(to: paths.build)

        let record = try XCTUnwrap(BuildRecord.load(paths: paths))
        XCTAssertEqual(record.fingerprint, fingerprint)
        XCTAssertEqual(record.date, Date(timeIntervalSinceReferenceDate: 123))
        XCTAssertEqual(record.dnsDomainCount, 42)
        XCTAssertEqual(record.listDomainCounts, [:])
        XCTAssertNil(record.dnsSHA256)
        try DNSBlocklistBuilder().build().write(to: paths.dnsBlocklist)
        XCTAssertFalse(record.matches(fingerprint: fingerprint, dnsBlocklist: paths.dnsBlocklist))
        XCTAssertNotEqual(record.fingerprint, BuildInputs.fingerprint(settings: settings, downloads: [:]))
    }

    func testSettingsDecodeOldKeys() throws {
        let paths = try paths()
        var list = list("old")
        list.isCustom = true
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

    func testLegacySettingsMigration() throws {
        let paths = try paths()
        let data = Data("""
            {
              "lists": [
                {"id":"easylist","name":"EasyList","url":"https://example.com/easylist",
                 "target":{"contentBlocker":{"_0":"general"}},"enabled":true,"isCustom":false},
                {"id":"custom","name":"My list","url":"https://example.com/custom",
                 "target":{"contentBlocker":{"_0":"custom"}},"enabled":true,"isCustom":true},
                {"id":"adguard-dns","name":"AdGuard DNS filter","url":"https://example.com/dns",
                 "target":{"dns":{}},"enabled":false,"isCustom":false},
                {"id":"custom-dns","name":"My DNS list","url":"https://example.com/custom-dns",
                 "target":{"dns":{}},"enabled":true,"isCustom":true}
              ],
              "userRules":"||ads.example^","allowlist":["allowed.example"],
              "dnsEnabled":true,"dnsUpstream":"quad9"
            }
            """.utf8)
        try data.write(to: paths.settings)

        let decoded = try JSONDecoder().decode(SieveSettings.self, from: data)
        XCTAssertEqual(decoded.lists.map(\.id), ["custom", "adguard-dns", "custom-dns"])
        XCTAssertEqual(decoded.lists.map(\.enabled), [false, false, true])
        XCTAssertTrue(decoded.lists[0].isCustom)
        XCTAssertEqual(decoded.lists[0].name, "My list")
        XCTAssertEqual(decoded.lists[0].url.absoluteString, "https://example.com/custom")
        XCTAssertEqual(decoded.userRules, "||ads.example^")
        XCTAssertEqual(decoded.allowlist, ["allowed.example"])
        XCTAssertTrue(decoded.dnsEnabled)
        XCTAssertEqual(decoded.dnsUpstream, .quad9)

        let store = SettingsStore(paths: paths)
        let merged = try store.load()
        XCTAssertEqual(merged.lists.count, FilterCatalog.defaults.count + 2)
        XCTAssertEqual(merged.lists.first { $0.id == "custom" }, decoded.lists[0])
        XCTAssertEqual(merged.lists.first { $0.id == "custom-dns" }, decoded.lists[2])
        XCTAssertEqual(merged.lists.first { $0.id == "adguard-dns" }?.enabled, false)
        XCTAssertEqual(merged.lists.first { $0.id == "adguard-dns" }?.url, FilterCatalog.entry(id: "adguard-dns")?.url)
        XCTAssertEqual(merged.lists.first { $0.id == "easylist" }, FilterCatalog.entry(id: "easylist"))
        try store.update { $0.userRules += "\n||other.example^" }
        let saved = try Data(contentsOf: paths.settings)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("\"target\""))
        XCTAssertEqual(try store.load().lists, merged.lists)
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

private final class PartialContentProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                                       headerFields: ["Content-Range": "bytes 0-6/99"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("partial".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
