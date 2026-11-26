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
