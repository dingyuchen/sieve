import FilterKit
import Foundation
@testable import SieveShared
import XCTest

final class SyncEngineTests: XCTestCase {

    private func fixture() throws -> SharedPaths {
        let paths = SharedPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try paths.createDirectories()
        addTeardownBlock { try FileManager.default.removeItem(at: paths.root) }
        try SettingsStore(paths: paths).update {
            for index in $0.lists.indices { $0.lists[index].enabled = false }
            $0.allowlist = ["allowed.example"]
        }
        return paths
    }

    func testEngineDiscardsBuildWhenNewEditArrives() async throws {
        let paths = try fixture()
        try SettingsStore(paths: paths).update { $0.userRules = "||old.example^" }
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let resume = DispatchSemaphore(value: 0)
        let compiler = TrackingCompiler(paths) { build in
            if build == 1 {
                signal.yield()
                guard resume.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            }
        }
        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader(), compiler: compiler)
        let running = Task { await engine.run() }
        var iterator = started.makeAsyncIterator()
        await iterator.next()
        do {
            try SettingsStore(paths: paths).update { $0.userRules = "||new.example^" }
        } catch {
            resume.signal()
            throw error
        }
        let second = Task { await engine.run() }
        while await !engine.rerunRequested { await Task.yield() }
        resume.signal()
        await second.value
        await running.value
        XCTAssertEqual(compiler.buildCount, 2)
        XCTAssertEqual(compiler.publishCount, 1)
        let dns = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(dns.isBlocked("new.example"))
        XCTAssertFalse(dns.isBlocked("old.example"))
    }

    func testFailedPublishLeavesOldBuildRecordAndNextRunRebuilds() async throws {
        let paths = try fixture()
        let compiler = TrackingCompiler(paths)
        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader(), compiler: compiler)
        await engine.run()
        let previous = try XCTUnwrap(BuildRecord.load(paths: paths))
        try SettingsStore(paths: paths).update { $0.userRules = "||new.example^" }
        try FileManager.default.removeItem(at: paths.dnsBlocklist)
        try FileManager.default.createDirectory(at: paths.dnsBlocklist, withIntermediateDirectories: false)
        await engine.run()
        XCTAssertEqual(BuildRecord.load(paths: paths), previous)
        let publishError = await engine.lastBuildError
        XCTAssertNotNil(publishError)

        try FileManager.default.removeItem(at: paths.dnsBlocklist)
        await engine.run()
        XCTAssertEqual(compiler.buildCount, 3)
        XCTAssertNotEqual(BuildRecord.load(paths: paths)?.fingerprint, previous.fingerprint)
        let recoveredError = await engine.lastBuildError
        XCTAssertNil(recoveredError)
        XCTAssertTrue(try DNSBlocklist(contentsOf: paths.dnsBlocklist).isBlocked("new.example"))
    }

    func testRestoresDNSWhenSettingsRevertAfterInterruptedPublish() async throws {
        let paths = try fixture()
        let settings = SettingsStore(paths: paths)
        let updater = FilterUpdater(paths: paths)
        let compiler = TrackingCompiler(paths)
        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader(), compiler: compiler)
        try settings.update { $0.userRules = "||original.example^" }
        await engine.run()
        let originalRecord = try XCTUnwrap(BuildRecord.load(paths: paths))
        let originalDNS = try Data(contentsOf: paths.dnsBlocklist)
        XCTAssertEqual(originalRecord.dnsSHA256, Digest.sha256(originalDNS))

        try settings.update { $0.userRules = "||interrupted.example^" }
        let interrupted = try updater.build(settings: settings.load())
        // Simulate an interruption after dns.bin is replaced and before build.json is written.
        try interrupted.dns.write(to: paths.dnsBlocklist, options: .atomic)
        XCTAssertEqual(BuildRecord.load(paths: paths), originalRecord)
        try settings.update { $0.userRules = "||original.example^" }
        await engine.run()

        XCTAssertEqual(compiler.buildCount, 2)
        XCTAssertEqual(try Data(contentsOf: paths.dnsBlocklist), originalDNS)
        XCTAssertEqual(BuildRecord.load(paths: paths)?.dnsSHA256, originalRecord.dnsSHA256)
    }

    func testOfflineCatalogURLChangeUsesOldTextUntilReplacementSucceeds() async throws {
        let paths = try fixture()
        let settings = SettingsStore(paths: paths)
        let list = try XCTUnwrap(FilterCatalog.entry(id: "easylist"))
        try settings.update {
            let index = try XCTUnwrap($0.lists.firstIndex { $0.id == list.id })
            $0.lists[index].enabled = true
        }
        let oldURL = URL(string: "https://easylist.to/easylist/easylist.txt")!
        let old = Data("||old.example^".utf8)
        let oldFile = paths.listText(id: list.id, digest: Digest.sha256(old))
        try old.write(to: oldFile)
        let store = DownloadsStore(paths: paths)
        try store.update {
            $0[list.id] = DownloadRecord(sha256: Digest.sha256(old), etag: "old-url", date: .now, sourceURL: oldURL)
        }

        let fresh = Data("||fresh.example^".utf8)
        let downloader = ScriptedDownloader([
            list.id: [.failed("offline"), .downloaded(fresh, etag: "new-url", lastModified: nil), .notModified],
        ])
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: FilterUpdater(paths: paths))
        await engine.run()
        let previous = try XCTUnwrap(BuildRecord.load(paths: paths))
        XCTAssertTrue(try DNSBlocklist(contentsOf: paths.dnsBlocklist).isBlocked("old.example"))
        XCTAssertEqual(store.load()[list.id]?.sourceURL, oldURL)

        await engine.run(forceDownload: true)
        let dns = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(dns.isBlocked("fresh.example"))
        XCTAssertFalse(dns.isBlocked("old.example"))
        XCTAssertEqual(store.load()[list.id]?.sourceURL, list.url)
        XCTAssertNotEqual(BuildRecord.load(paths: paths)?.fingerprint, previous.fingerprint)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))

        await engine.run(forceDownload: true)
        let calls = await downloader.calls
        XCTAssertEqual(calls.map { $0.previous?.etag }, [nil, nil, "new-url"])
    }

    func testInterruptedDownloadLeavesCommittedTextAndRecordUsable() async throws {
        let paths = try fixture()
        let settings = SettingsStore(paths: paths)
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    enabled: true, isCustom: true)
        try settings.update { $0.lists.append(list) }
        let original = Data("||original.example^".utf8)
        let downloader = ScriptedDownloader([
            list.id: [.downloaded(original, etag: "first", lastModified: nil), .notModified],
        ])
        let updater = FilterUpdater(paths: paths)
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: updater)
        await engine.run()
        let store = DownloadsStore(paths: paths)
        let previous = try XCTUnwrap(store.load()[list.id])
        let previousFile = paths.listText(id: list.id, digest: Digest.sha256(original))

        // Interrupt after staging new bytes and before writing downloads.json.
        let replacement = Data("||interrupted.example^".utf8)
        let digest = Digest.sha256(replacement)
        XCTAssertThrowsError(try store.commit { records in
            try replacement.write(to: paths.listText(id: list.id, digest: digest), options: .atomic)
            records[list.id]?.sha256 = digest
            throw CancellationError()
        })
        let orphan = paths.listText(id: list.id, digest: digest)
        XCTAssertEqual(store.load()[list.id], previous)
        XCTAssertEqual(try Data(contentsOf: previousFile), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        try settings.update { $0.userRules = "||user.example^" }
        await engine.run(forceDownload: true)
        let dns = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(dns.isBlocked("original.example"))
        XCTAssertTrue(dns.isBlocked("user.example"))
        XCTAssertFalse(dns.isBlocked("interrupted.example"))
        let calls = await downloader.calls
        XCTAssertEqual(calls.map { $0.previous?.etag }, [nil, "first"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testCorruptCacheRepairBackoffAndRecoveryWithOriginalBytes() async throws {
        let paths = try fixture()
        let settings = SettingsStore(paths: paths)
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    enabled: true, isCustom: true)
        try settings.update { $0.lists.append(list) }
        let original = Data("||original.example^".utf8)
        let downloader = ScriptedDownloader([
            list.id: [.downloaded(original, etag: "first", lastModified: nil), .failed("offline"),
                      .downloaded(original, etag: "restored", lastModified: nil)],
        ])
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: FilterUpdater(paths: paths))
        await engine.run()

        let store = DownloadsStore(paths: paths)
        try store.update { $0[list.id]?.lastError = "Previous refresh failed" }
        let file = paths.listText(id: list.id, digest: Digest.sha256(original))
        try Data("||corrupt.example^".utf8).write(to: file, options: .atomic)
        try settings.update { $0.userRules = "||user.example^" }
        await engine.run()
        let broken = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(broken.isBlocked("user.example"))
        XCTAssertFalse(broken.isBlocked("original.example"))
        XCTAssertFalse(broken.isBlocked("corrupt.example"))
        var calls = await downloader.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertNil(calls.last?.previous)

        await engine.run()
        calls = await downloader.calls
        XCTAssertEqual(calls.count, 2)
        try store.update { $0[list.id]?.lastAttempt = .now.addingTimeInterval(-120) }
        await engine.run()
        let restored = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(restored.isBlocked("original.example"))
        XCTAssertTrue(restored.isBlocked("user.example"))
        calls = await downloader.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertNil(calls.last?.previous)
    }

    func testOfflineUpgradeIncludesLegacyTextWithAndWithoutDownloadMetadata() async throws {
        let paths = try fixture()
        let settings = SettingsStore(paths: paths)
        let ids = ["adguard-dns", "stevenblack-hosts", "easylist"]
        try settings.update {
            for index in $0.lists.indices { $0.lists[index].enabled = ids.contains($0.lists[index].id) }
        }
        let settingsData = try Data(contentsOf: paths.settings)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: settingsData) as? [String: Any])
        var lists = try XCTUnwrap(json["lists"] as? [[String: Any]])
        for index in lists.indices {
            guard let id = lists[index]["id"] as? String, ids.contains(id) else { continue }
            lists[index]["target"] = id == "easylist"
                ? ["contentBlocker": ["_0": "general"]] : ["dns": [String: String]()]
        }
        json["lists"] = lists
        try JSONSerialization.data(withJSONObject: json).write(to: paths.settings)

        let digests = try ids.map { id in
            let data = Data("||\(id).example^".utf8)
            try data.write(to: paths.listText(id: id))
            return Digest.sha256(data)
        }
        let store = DownloadsStore(paths: paths)
        try store.update {
            $0[ids[0]] = DownloadRecord(sha256: digests[0], etag: "unknown-source", date: .now)
            $0[ids[1]] = DownloadRecord(etag: "missing-digest", date: .now)
        }
        let downloader = ScriptedDownloader(Dictionary(uniqueKeysWithValues: ids.map { ($0, [.failed("offline")]) }))
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: FilterUpdater(paths: paths))
        await engine.run()

        let calls = await downloader.calls
        XCTAssertEqual(Set(calls.map(\.id)), Set(ids))
        XCTAssertTrue(calls.allSatisfy { $0.previous == nil })
        let dns = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        for (id, digest) in zip(ids, digests) {
            XCTAssertTrue(dns.isBlocked("\(id).example"))
            XCTAssertEqual(store.load()[id]?.sha256, digest)
            XCTAssertNil(store.load()[id]?.sourceURL)
        }
    }

    func testFailingListKeepsItsTextWhileOtherEditsPublishAndCorruptDNSIsRebuilt() async throws {
        let paths = try fixture()
        let settings = SettingsStore(paths: paths)
        let failing = FilterListConfig(id: "failing", name: "Failing", url: URL(string: "https://example.com/failing")!,
                                       enabled: true, isCustom: true)
        let other = FilterListConfig(id: "other", name: "Other", url: URL(string: "https://example.com/other")!,
                                     enabled: true, isCustom: true)
        try settings.update { $0.lists += [failing, other] }
        let downloader = ScriptedDownloader([
            failing.id: [.downloaded(Data("||failing.example^".utf8), etag: nil, lastModified: nil), .failed("offline")],
            other.id: [.downloaded(Data("||other.example^".utf8), etag: nil, lastModified: nil), .notModified],
        ])
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: FilterUpdater(paths: paths))
        await engine.run()
        await engine.run(forceDownload: true)
        XCTAssertEqual(DownloadsStore(paths: paths).load()[failing.id]?.lastError, "offline")
        try settings.update {
            $0.userRules = "||user.example^"
            let index = try XCTUnwrap($0.lists.firstIndex { $0.id == other.id })
            $0.lists[index].enabled = false
        }
        await engine.run()
        let published = try Data(contentsOf: paths.dnsBlocklist)
        let dns = try DNSBlocklist(data: published)
        XCTAssertTrue(dns.isBlocked("failing.example"))
        XCTAssertTrue(dns.isBlocked("user.example"))
        XCTAssertFalse(dns.isBlocked("other.example"))

        try Data("corrupt".utf8).write(to: paths.dnsBlocklist, options: .atomic)
        await engine.run()
        XCTAssertEqual(try Data(contentsOf: paths.dnsBlocklist), published)
        let error = await engine.lastBuildError
        XCTAssertNil(error)
    }

    func testDeletingCustomListPrunesItsRecordAndSnapshot() async throws {
        let paths = try fixture()
        let settings = SettingsStore(paths: paths)
        let deleted = FilterListConfig(id: "deleted", name: "Deleted", url: URL(string: "https://example.com/deleted")!,
                                       enabled: true, isCustom: true)
        let kept = FilterListConfig(id: "kept", name: "Kept", url: URL(string: "https://example.com/kept")!,
                                    enabled: true, isCustom: true)
        try settings.update { $0.lists += [deleted, kept] }
        let data = Data("||cached.example^".utf8)
        let downloader = ScriptedDownloader(Dictionary(uniqueKeysWithValues: [deleted, kept].map {
            ($0.id, [.downloaded(data, etag: nil, lastModified: nil)])
        }))
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: FilterUpdater(paths: paths))
        await engine.run()

        try settings.update { value in
            value.lists.removeAll { $0.id == deleted.id }
            let index = try XCTUnwrap(value.lists.firstIndex { $0.id == kept.id })
            value.lists[index].enabled = false
        }
        await engine.run()
        let digest = Digest.sha256(data)
        let records = DownloadsStore(paths: paths).load()
        XCTAssertNil(records[deleted.id])
        XCTAssertEqual(records[kept.id]?.sha256, digest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.listText(id: deleted.id, digest: digest).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.listText(id: kept.id, digest: digest).path))
    }

    func testUnreadableIndexAbortsSyncAndRecoversOnNextRun() async throws {
        let paths = try fixture()
        let settings = SettingsStore(paths: paths)
        let downloader = ScriptedDownloader()
        let compiler = TrackingCompiler(paths)
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: compiler)
        await engine.run()
        let original = try Data(contentsOf: paths.dnsBlocklist)
        let previous = BuildRecord.load(paths: paths)
        try settings.update { $0.userRules = "||user.example^" }
        try FileManager.default.createDirectory(at: paths.downloads, withIntermediateDirectories: false)

        await engine.run()
        let error = await engine.lastBuildError
        XCTAssertNotNil(error)
        XCTAssertEqual(compiler.buildCount, 1)
        XCTAssertEqual(BuildRecord.load(paths: paths), previous)
        XCTAssertEqual(try Data(contentsOf: paths.dnsBlocklist), original)
        XCTAssertThrowsError(try DownloadsStore(paths: paths).update { _ in })
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.downloads.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)

        try FileManager.default.removeItem(at: paths.downloads)
        await engine.run()
        XCTAssertTrue(try DNSBlocklist(contentsOf: paths.dnsBlocklist).isBlocked("user.example"))
    }

    func testDamagedIndexIsBackedUpAndRecoveredInTheSameSync() async throws {
        let paths = try fixture()
        let settings = SettingsStore(paths: paths)
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    enabled: true, isCustom: true)
        try settings.update { $0.lists.append(list) }
        let data = Data("||cached.example^".utf8)
        let downloader = ScriptedDownloader([list.id: [.downloaded(data, etag: "old", lastModified: nil), .failed("offline")]])
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: FilterUpdater(paths: paths))
        await engine.run()

        let damaged = Data("{ broken".utf8)
        try damaged.write(to: paths.downloads, options: .atomic)
        try settings.update { $0.userRules = "||user.example^" }
        let original = try Data(contentsOf: paths.dnsBlocklist)
        await engine.run()
        let names = try FileManager.default.contentsOfDirectory(atPath: paths.root.path)
        let backup = try XCTUnwrap(names.first { $0.hasPrefix("downloads.damaged-") })
        XCTAssertEqual(try Data(contentsOf: paths.root.appendingPathComponent(backup)), damaged)
        XCTAssertNotEqual(try Data(contentsOf: paths.dnsBlocklist), original, "the pending rule edit is published")
        let recovered = try XCTUnwrap(DownloadsStore(paths: paths).load()[list.id])
        XCTAssertEqual(recovered.sha256, Digest.sha256(data))
        XCTAssertNil(recovered.sourceURL, "the failed refetch leaves the source unknown, so it stays due")
        let error = await engine.lastBuildError
        XCTAssertNil(error)

        // The recovered snapshot is used even though refetching it failed.
        let dns = try DNSBlocklist(contentsOf: paths.dnsBlocklist)
        XCTAssertTrue(dns.isBlocked("cached.example"))
        XCTAssertTrue(dns.isBlocked("user.example"))
        let calls = await downloader.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertNil(calls.last?.previous)
    }

    func testRecoverySkipsAnUnreadableSnapshot() async throws {
        let paths = try fixture()
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    enabled: true, isCustom: true)
        try SettingsStore(paths: paths).update { $0.lists.append(list) }
        try paths.createDirectories()
        let older = Data("||older.example^".utf8), newer = Data("||newer.example^".utf8)
        let olderURL = paths.listText(id: list.id, digest: Digest.sha256(older))
        let newerURL = paths.listText(id: list.id, digest: Digest.sha256(newer))
        try older.write(to: olderURL)
        try newer.write(to: newerURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: olderURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: newerURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: newerURL.path) }
        try Data("{ broken".utf8).write(to: paths.downloads, options: .atomic)

        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader([list.id: [.failed("offline")]]),
                                compiler: FilterUpdater(paths: paths))
        await engine.run()

        XCTAssertEqual(DownloadsStore(paths: paths).load()[list.id]?.sha256, Digest.sha256(older))
        XCTAssertTrue(try DNSBlocklist(contentsOf: paths.dnsBlocklist).isBlocked("older.example"))
    }

    func testUnchangedDownloadsSkipBuild() async throws {
        let paths = try fixture()
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    enabled: true, isCustom: true)
        try SettingsStore(paths: paths).update { $0.lists.append(list) }
        let data = Data("||ads.example^".utf8)
        let downloader = ScriptedDownloader([list.id: [.downloaded(data, etag: "first", lastModified: nil),
                                                       .notModified,
                                                       .downloaded(data, etag: "same bytes", lastModified: nil)]])
        let compiler = TrackingCompiler(paths)
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: compiler)
        await engine.run()
        await engine.run(forceDownload: true)
        await engine.run(forceDownload: true)
        XCTAssertEqual(compiler.buildCount, 1)
        let requests = await downloader.calls
        XCTAssertEqual(requests.map(\.id), [list.id, list.id, list.id])
        XCTAssertEqual(requests.map { $0.previous?.etag }, [nil, "first", "first"])
    }

    func testFailedDownloadWaitsForRetryUnlessForced() async throws {
        let paths = try fixture()
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    enabled: true, isCustom: true)
        try SettingsStore(paths: paths).update { $0.lists.append(list) }
        let data = Data("||ads.example^".utf8)
        let downloader = ScriptedDownloader([list.id: [.failed("timed out"), .failed("timed out"),
                                                       .downloaded(data, etag: nil, lastModified: nil),
                                                       .failed("timed out"), .notModified]])
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: TrackingCompiler(paths))
        let store = DownloadsStore(paths: paths)
        func attempted(_ interval: TimeInterval) throws {
            try store.update { $0[list.id]?.lastAttempt = .now.addingTimeInterval(-interval) }
        }
        await engine.run()
        await engine.run()
        var requests = await downloader.calls
        XCTAssertEqual(requests.count, 1, "a failed list isn't fetched again on the next run")

        try attempted(2 * 60)
        await engine.run()
        requests = await downloader.calls
        XCTAssertEqual(requests.count, 2, "a list with no text is retried after a minute")

        await engine.run(forceDownload: true)
        requests = await downloader.calls
        XCTAssertEqual(requests.count, 3, "a forced download ignores the retry interval")
        var record = store.load()[list.id]
        XCTAssertNil(record?.lastError)
        XCTAssertEqual(record?.sha256, Digest.sha256(data))

        try store.update { $0[list.id]?.date = .distantPast }
        try attempted(2 * 24 * 3600)
        await engine.run()
        try attempted(2 * 60)
        await engine.run()
        requests = await downloader.calls
        XCTAssertEqual(requests.count, 4, "a list with text waits the full retry interval after a failure")
        XCTAssertNotNil(store.load()[list.id]?.lastError)

        try attempted(2 * 3600)
        await engine.run()
        requests = await downloader.calls
        XCTAssertEqual(requests.count, 5, "retried once the retry interval passed")
        record = store.load()[list.id]
        XCTAssertNil(record?.lastError)
        XCTAssertEqual(record?.sha256, Digest.sha256(data))
    }

    func testRunRemovesLegacySafariFiles() async throws {
        let paths = try fixture()
        let fileManager = FileManager.default
        let directories = ["shards", "served", "good"].map { paths.root.appendingPathComponent($0) }
        let files = ["advanced.json", "safari.json", "safari-website-access"].map { paths.root.appendingPathComponent($0) }
        for dir in directories {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: false)
            try Data().write(to: dir.appendingPathComponent("general.json"))
        }
        for file in files { try Data().write(to: file) }
        let settings = try Data(contentsOf: paths.settings)

        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader(), compiler: FilterUpdater(paths: paths))
        await engine.run()
        for url in directories + files { XCTAssertFalse(fileManager.fileExists(atPath: url.path)) }
        XCTAssertEqual(try Data(contentsOf: paths.settings), settings)
        XCTAssertNotNil(BuildRecord.load(paths: paths))

        // Missing legacy files are harmless on later runs.
        await engine.run()
        XCTAssertTrue(fileManager.fileExists(atPath: paths.dnsBlocklist.path))
    }

    func testDamagedSettingsPreventAnyWork() async throws {
        let paths = try fixture()
        let damaged = Data("broken".utf8)
        try damaged.write(to: paths.settings)
        let compiler = TrackingCompiler(paths)
        let downloader = ScriptedDownloader()
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: compiler)
        await engine.run(forceDownload: true)
        XCTAssertEqual(try Data(contentsOf: paths.settings), damaged)
        XCTAssertEqual(compiler.buildCount, 0)
        let downloads = await downloader.calls
        XCTAssertTrue(downloads.isEmpty)
    }

    func testRunDuringRunReturnsAfterItsForcedDownload() async throws {
        let paths = try fixture()
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    enabled: true, isCustom: true)
        try SettingsStore(paths: paths).update { $0.lists.append(list) }
        let downloader = ScriptedDownloader([list.id: [.downloaded(Data("||ads.example^".utf8), etag: "first", lastModified: nil),
                                                       .notModified]])
        let (building, signal) = AsyncStream.makeStream(of: Void.self)
        let resume = DispatchSemaphore(value: 0)
        let compiler = TrackingCompiler(paths) { build in
            if build == 1 {
                signal.yield()
                guard resume.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            }
        }
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: compiler)
        let first = Task { await engine.run() }
        var iterator = building.makeAsyncIterator()
        await iterator.next()
        let second = Task {
            await engine.run(forceDownload: true)
            return await downloader.calls
        }
        while await !engine.rerunRequested { await Task.yield() }
        resume.signal()
        let requests = await second.value
        XCTAssertEqual(requests.map { $0.previous?.etag }, [nil, "first"], "returned only after the forced download")
        await first.value
    }

    func testScheduleRunDebouncesEdits() async throws {
        let paths = try fixture()
        let idle = expectation(description: "Debounced run finished")
        idle.assertForOverFulfill = true
        let extra = expectation(description: "No additional run")
        extra.isInverted = true
        let (events, reporter) = AsyncStream.makeStream(of: SyncEngine.Progress.self)
        let compiler = TrackingCompiler(paths)
        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader(), compiler: compiler, debounce: .milliseconds(20),
                                onProgress: { reporter.yield($0) })
        let observation = Task {
            var sawIdle = false
            for await progress in events where progress.phase == .idle {
                if sawIdle { extra.fulfill() } else { idle.fulfill() }
                sawIdle = true
            }
        }
        defer { reporter.finish(); observation.cancel() }
        for _ in 0..<5 { await engine.scheduleRun() }
        await fulfillment(of: [idle], timeout: 2)
        await fulfillment(of: [extra], timeout: 0.04)
        XCTAssertEqual(compiler.buildCount, 1)
    }
}

private actor ScriptedDownloader: ListDownloading {
    struct Request: Sendable {
        let id: String
        let previous: DownloadRecord?
    }

    private var script: [String: [FetchResult]]
    private(set) var calls: [Request] = []

    init(_ script: [String: [FetchResult]] = [:]) { self.script = script }

    func fetch(_ list: FilterListConfig, previous: DownloadRecord?) async -> FetchResult {
        calls.append(Request(id: list.id, previous: previous))
        guard script[list.id]?.isEmpty == false else { return .failed("Unexpected fetch for \(list.id)") }
        return script[list.id]!.removeFirst()
    }
}

private final class TrackingCompiler: FilterCompiling, @unchecked Sendable {
    private let lock = NSLock()
    private let updater: FilterUpdater
    private let onBuild: @Sendable (Int) throws -> Void
    private var builds = 0
    private var publishes = 0

    var buildCount: Int { lock.withLock { builds } }
    var publishCount: Int { lock.withLock { publishes } }

    init(_ paths: SharedPaths, onBuild: @escaping @Sendable (Int) throws -> Void = { _ in }) {
        updater = FilterUpdater(paths: paths)
        self.onBuild = onBuild
    }

    func build(settings: SieveSettings) throws -> BuildOutput {
        let count = lock.withLock {
            builds += 1
            return builds
        }
        try onBuild(count)
        return try updater.build(settings: settings)
    }

    func publish(_ output: BuildOutput, fingerprint: String) throws -> PublishResult {
        lock.withLock { publishes += 1 }
        return try updater.publish(output, fingerprint: fingerprint)
    }
}
