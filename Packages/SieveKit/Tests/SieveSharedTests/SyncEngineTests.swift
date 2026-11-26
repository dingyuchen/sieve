import FilterKit
import Foundation
@testable import SieveShared
import XCTest

final class SyncEngineTests: XCTestCase {
    private let newRules = Data("[1]".utf8)
    private let oldRules = Data("[2]".utf8)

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

    func testOwedShardsUseCurrentFilesAndAllowlist() async throws {
        let paths = try fixture()
        let reloader = ScriptedReloader(paths)
        let reconciler = Reconciler(paths: paths, reloader: reloader)
        XCTAssertEqual(reconciler.owedShards(), [])
        try newRules.write(to: paths.shard(.general))
        XCTAssertEqual(reconciler.owedShards(), [.general])
        await reconciler.reconcile(rollback: false)
        XCTAssertEqual(reconciler.owedShards(), [])

        try oldRules.write(to: paths.shard(.general))
        XCTAssertEqual(reconciler.owedShards(), [.general])
        try newRules.write(to: paths.shard(.general))
        try SettingsStore(paths: paths).update { $0.allowlist = ["changed.example"] }
        XCTAssertEqual(reconciler.owedShards(), [.general])

        try oldRules.write(to: paths.shard(.custom))
        await reconciler.reconcile(rollback: false)
        XCTAssertEqual(reconciler.owedShards(), [])
        try Data("broken".utf8).write(to: paths.safariState)
        try FileManager.default.createDirectory(at: paths.shard(.social), withIntermediateDirectories: false)
        XCTAssertEqual(reconciler.owedShards(), [.general, .social, .custom])
        try Data("broken".utf8).write(to: paths.settings)
        XCTAssertNil(reconciler.owedShards())
    }

    func testSuccessfulReloadRecordsServedStateAndPromotesGood() async throws {
        let paths = try fixture()
        try newRules.write(to: paths.shard(.general))
        try oldRules.write(to: paths.good(.general))
        let store = SafariStateStore(paths: paths)
        try store.update(.general) { $0 = SafariShardState(lastError: "old error", rejected: "old rejection") }
        await Reconciler(paths: paths, reloader: ScriptedReloader(paths)).reconcile(rollback: true)
        XCTAssertEqual(store.load()[.general], SafariShardState(loadedShardHash: Digest.sha256(newRules),
                       loadedAllowlistDigest: Digest.allowlist(["allowed.example"]), rejected: "old rejection"))
        XCTAssertEqual(try Data(contentsOf: paths.good(.general)), newRules)
    }

    func testOverlapLeavesShardOwed() async throws {
        try await assertAmbiguousServe(count: 2)
    }

    func testNoServeLeavesShardOwed() async throws {
        try await assertAmbiguousServe(count: 0)
    }

    private func assertAmbiguousServe(count: Int) async throws {
        let paths = try fixture()
        try newRules.write(to: paths.shard(.general))
        let reloader = ScriptedReloader(paths, [.serve(count)])
        let reconciler = Reconciler(paths: paths, reloader: reloader)
        await reconciler.reconcile(rollback: true)
        let calls = await reloader.calls
        XCTAssertEqual(calls, [.general])
        XCTAssertEqual(reconciler.owedShards(), [.general])
        XCTAssertTrue(SafariStateStore(paths: paths).load().isEmpty)
        XCTAssertNil(try Digest.sha256(fileAt: paths.good(.general)))
    }

    func testTransientReloadIsRetried() async throws {
        let paths = try fixture()
        try newRules.write(to: paths.shard(.general))
        let reloader = ScriptedReloader(paths, [.fail(NSError(domain: "SFErrorDomain", code: 3))])
        let reconciler = Reconciler(paths: paths, reloader: reloader, retryDelay: .zero)
        await reconciler.reconcile(rollback: true)
        let calls = await reloader.calls
        XCTAssertEqual(calls, [.general, .general])
        XCTAssertEqual(reconciler.owedShards(), [])
    }

    func testRejectionRestoresDifferentGoodFileAndReloads() async throws {
        let paths = try fixture()
        try newRules.write(to: paths.shard(.general))
        try oldRules.write(to: paths.good(.general))
        let rejection = NSError(domain: "WKErrorDomain", code: 6)
        let reloader = ScriptedReloader(paths, [.fail(rejection)])
        let reconciler = Reconciler(paths: paths, reloader: reloader, retryDelay: .zero)
        await reconciler.reconcile(rollback: true)
        let calls = await reloader.calls
        XCTAssertEqual(calls, [.general, .general])
        XCTAssertEqual(try Data(contentsOf: paths.shard(.general)), oldRules)
        XCTAssertEqual(reconciler.owedShards(), [])
        let state = SafariStateStore(paths: paths).load()[.general]
        XCTAssertEqual(state?.rejected, "Safari rejected the new rules: \(rejection.localizedDescription)")
        XCTAssertNil(state?.lastError)
    }

    func testRejectionWithoutGoodFileKeepsRules() async throws {
        try await assertFailureKeepsRules(good: nil, recordsRejection: true)
    }

    func testRejectionWithIdenticalGoodFileKeepsRules() async throws {
        try await assertFailureKeepsRules(good: newRules, recordsRejection: true)
    }

    func testRecordedRejectionIsNotReloadedUntilShardOrAllowlistChanges() async throws {
        let paths = try fixture()
        try newRules.write(to: paths.shard(.general))
        let rejection = NSError(domain: "WKErrorDomain", code: 6)
        let reloader = ScriptedReloader(paths, [.fail(rejection)])
        let reconciler = Reconciler(paths: paths, reloader: reloader)
        await reconciler.reconcile(rollback: true)
        await reconciler.reconcile(rollback: true)
        var calls = await reloader.calls
        XCTAssertEqual(calls, [.general], "the same rejected rules aren't reloaded again")
        XCTAssertEqual(reconciler.owedShards(), [])
        XCTAssertEqual(SafariStateStore(paths: paths).load()[.general]?.lastError, rejection.localizedDescription,
                       "still shown")

        let settings = SettingsStore(paths: paths)
        try settings.update { $0.allowlist = ["other.example"] }
        XCTAssertEqual(reconciler.owedShards(), [.general], "a new allowlist is worth a try")
        try settings.update { $0.allowlist = ["allowed.example"] }
        XCTAssertEqual(reconciler.owedShards(), [])

        try oldRules.write(to: paths.shard(.general))
        XCTAssertEqual(reconciler.owedShards(), [.general], "so is a new build")
        await reconciler.reconcile(rollback: true)
        calls = await reloader.calls
        XCTAssertEqual(calls, [.general, .general])
        XCTAssertEqual(reconciler.owedShards(), [])
        let state = SafariStateStore(paths: paths).load()[.general]
        XCTAssertEqual(state?.loadedShardHash, Digest.sha256(oldRules))
        XCTAssertNil(state?.lastError)
    }

    func testRollbackDisabledKeepsRules() async throws {
        try await assertFailureKeepsRules(good: oldRules, rollback: false)
    }

    func testOtherErrorKeepsRules() async throws {
        try await assertFailureKeepsRules(good: oldRules, error: NSError(domain: "TestError", code: 1))
    }

    private func assertFailureKeepsRules(good: Data?, rollback: Bool = true, recordsRejection: Bool = false,
                                         error: NSError = NSError(domain: "WKErrorDomain", code: 6)) async throws {
        let paths = try fixture()
        try newRules.write(to: paths.shard(.general))
        try good?.write(to: paths.good(.general))
        let reloader = ScriptedReloader(paths, [.fail(error)])
        let reconciler = Reconciler(paths: paths, reloader: reloader)
        await reconciler.reconcile(rollback: rollback)
        let calls = await reloader.calls
        XCTAssertEqual(calls, [.general])
        XCTAssertEqual(try Data(contentsOf: paths.shard(.general)), newRules)
        XCTAssertEqual(reconciler.owedShards(), recordsRejection ? [] : [.general])
        let state = SafariStateStore(paths: paths).load()[.general]
        XCTAssertEqual(state?.lastError, error.localizedDescription)
        XCTAssertNil(state?.rejected)
        XCTAssertNil(state?.loadedShardHash)
        XCTAssertEqual(state?.rejectedShardHash, recordsRejection ? Digest.sha256(newRules) : nil)
        XCTAssertEqual(state?.rejectedAllowlistDigest, recordsRejection ? Digest.allowlist(["allowed.example"]) : nil)
    }

    func testCancellationDuringReloadStopsWithoutRollback() async throws {
        let paths = try fixture()
        try newRules.write(to: paths.shard(.general))
        try newRules.write(to: paths.shard(.custom))
        try oldRules.write(to: paths.good(.general))
        let reloader = ScriptedReloader(paths, [.hook {
            withUnsafeCurrentTask { $0?.cancel() }
            throw NSError(domain: "WKErrorDomain", code: 6)
        }])
        let reconciler = Reconciler(paths: paths, reloader: reloader)
        await Task { await reconciler.reconcile(rollback: true) }.value
        let calls = await reloader.calls
        XCTAssertEqual(calls, [.general])
        XCTAssertEqual(try Data(contentsOf: paths.shard(.general)), newRules)
        XCTAssertTrue(SafariStateStore(paths: paths).load().isEmpty)
        XCTAssertEqual(reconciler.owedShards(), [.general, .custom])
    }

    func testEngineDiscardsBuildWhenNewEditArrives() async throws {
        let paths = try fixture()
        try SettingsStore(paths: paths).update { $0.userRules = "||old.example^" }
        let reloader = ScriptedReloader(paths)
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let resume = DispatchSemaphore(value: 0)
        let compiler = TrackingCompiler(paths) { build in
            if build == 1 {
                signal.yield()
                guard resume.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            }
        }
        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader(), compiler: compiler, reloader: reloader)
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
        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader(), compiler: compiler,
                                reloader: ScriptedReloader(paths))
        await engine.run()
        let previous = try XCTUnwrap(BuildRecord.load(paths: paths))
        try SettingsStore(paths: paths).update { $0.userRules = "||new.example^" }
        try FileManager.default.removeItem(at: paths.advancedRules)
        try FileManager.default.createDirectory(at: paths.advancedRules, withIntermediateDirectories: false)
        await engine.run()
        XCTAssertEqual(BuildRecord.load(paths: paths), previous)
        let publishError = await engine.lastBuildError
        XCTAssertNotNil(publishError)
        XCTAssertTrue(try DNSBlocklist(contentsOf: paths.dnsBlocklist).isBlocked("new.example"))

        try FileManager.default.removeItem(at: paths.advancedRules)
        await engine.run()
        XCTAssertEqual(compiler.buildCount, 3)
        XCTAssertNotEqual(BuildRecord.load(paths: paths)?.fingerprint, previous.fingerprint)
        let recoveredError = await engine.lastBuildError
        XCTAssertNil(recoveredError)
    }

    func testUnchangedDownloadsSkipBuildAndReload() async throws {
        let paths = try fixture()
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    target: .contentBlocker(.general), enabled: true)
        try SettingsStore(paths: paths).update { $0.lists.append(list) }
        let data = Data("||ads.example^".utf8)
        let downloader = ScriptedDownloader([list.id: [.downloaded(data, etag: "first", lastModified: nil),
                                                       .notModified,
                                                       .downloaded(data, etag: "same bytes", lastModified: nil)]])
        let reloader = ScriptedReloader(paths)
        let compiler = TrackingCompiler(paths)
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: compiler, reloader: reloader)
        await engine.run()
        let firstCalls = await reloader.calls
        XCTAssertFalse(firstCalls.isEmpty)
        await engine.run(forceDownload: true)
        await engine.run(forceDownload: true)
        XCTAssertEqual(compiler.buildCount, 1)
        let calls = await reloader.calls
        XCTAssertEqual(calls, firstCalls)
        let requests = await downloader.calls
        XCTAssertEqual(requests.map(\.id), [list.id, list.id, list.id])
        XCTAssertEqual(requests.map { $0.previous?.etag }, [nil, "first", "first"])
    }

    func testFailedDownloadWaitsForRetryUnlessForced() async throws {
        let paths = try fixture()
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    target: .contentBlocker(.general), enabled: true)
        try SettingsStore(paths: paths).update { $0.lists.append(list) }
        let data = Data("||ads.example^".utf8)
        let downloader = ScriptedDownloader([list.id: [.failed("timed out"), .failed("timed out"),
                                                       .downloaded(data, etag: nil, lastModified: nil),
                                                       .failed("timed out"), .notModified]])
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: TrackingCompiler(paths),
                                reloader: ScriptedReloader(paths))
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

    func testDamagedSettingsPreventAnyWork() async throws {
        let paths = try fixture()
        try newRules.write(to: paths.shard(.general))
        let damaged = Data("broken".utf8)
        try damaged.write(to: paths.settings)
        let compiler = TrackingCompiler(paths)
        let downloader = ScriptedDownloader()
        let reloader = ScriptedReloader(paths)
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: compiler, reloader: reloader)
        await engine.run(forceDownload: true)
        XCTAssertEqual(try Data(contentsOf: paths.settings), damaged)
        XCTAssertEqual(compiler.buildCount, 0)
        let downloads = await downloader.calls
        let reloads = await reloader.calls
        XCTAssertTrue(downloads.isEmpty)
        XCTAssertTrue(reloads.isEmpty)
    }

    func testRunWhileReloadingStartsSecondPass() async throws {
        let paths = try fixture()
        let reloader = ScriptedReloader(paths)
        let compiler = TrackingCompiler(paths)
        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader(), compiler: compiler, reloader: reloader)
        await reloader.setScript([.hook {
            try SettingsStore(paths: paths).update { $0.allowlist = ["second-pass.example"] }
            // Awaiting here would wait for this very run to finish.
            Task { await engine.run() }
            while await !engine.rerunRequested { await Task.yield() }
        }])
        await engine.run()
        let calls = await reloader.calls
        XCTAssertEqual(calls, [.general] + BlockerShard.allCases)
        XCTAssertEqual(compiler.buildCount, 1)
        XCTAssertEqual(Reconciler(paths: paths, reloader: reloader).owedShards(), [])
    }

    func testRunDuringRunReturnsAfterItsForcedDownload() async throws {
        let paths = try fixture()
        let list = FilterListConfig(id: "test", name: "Test", url: URL(string: "https://example.com/list")!,
                                    target: .contentBlocker(.general), enabled: true)
        try SettingsStore(paths: paths).update { $0.lists.append(list) }
        let downloader = ScriptedDownloader([list.id: [.downloaded(Data("||ads.example^".utf8), etag: "first", lastModified: nil),
                                                       .notModified]])
        let reloader = ScriptedReloader(paths)
        let engine = SyncEngine(paths: paths, downloader: downloader, compiler: TrackingCompiler(paths), reloader: reloader)
        let (reloading, reloadingSignal) = AsyncStream.makeStream(of: Void.self)
        let (proceed, proceedSignal) = AsyncStream.makeStream(of: Void.self)
        await reloader.setScript([.hook {
            reloadingSignal.yield()
            for await _ in proceed { break }
        }])
        let first = Task { await engine.run() }
        var iterator = reloading.makeAsyncIterator()
        await iterator.next()
        let second = Task {
            await engine.run(forceDownload: true)
            return await downloader.calls
        }
        while await !engine.rerunRequested { await Task.yield() }
        proceedSignal.yield()
        let requests = await second.value
        XCTAssertEqual(requests.map { $0.previous?.etag }, [nil, "first"], "returned only after the forced download")
        XCTAssertEqual(Reconciler(paths: paths, reloader: reloader).owedShards(), [])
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
        let engine = SyncEngine(paths: paths, downloader: ScriptedDownloader(), compiler: compiler,
                                reloader: ScriptedReloader(paths), debounce: .milliseconds(20),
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

private actor ScriptedReloader: SafariReloading {
    enum Outcome: Sendable {
        case serve(Int)
        case fail(NSError)
        case hook(@Sendable () async throws -> Void)
    }

    let paths: SharedPaths
    private var script: [Outcome]
    private(set) var calls: [BlockerShard] = []

    init(_ paths: SharedPaths, _ script: [Outcome] = []) {
        self.paths = paths
        self.script = script
    }

    func setScript(_ script: [Outcome]) { self.script = script }

    func reload(_ shard: BlockerShard) async throws {
        calls.append(shard)
        switch script.isEmpty ? .serve(1) : script.removeFirst() {
        case .serve(let count):
            let hash = try Digest.sha256(fileAt: paths.shard(shard)) ?? ""
            let digest = try Digest.allowlist(SettingsStore(paths: paths).load().allowlist)
            for _ in 0..<count {
                try ServedStore(paths: paths).recordServe(shard, shardHash: hash, allowlistDigest: digest)
            }
        case .fail(let error):
            throw error
        case .hook(let action):
            try await action()
        }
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
