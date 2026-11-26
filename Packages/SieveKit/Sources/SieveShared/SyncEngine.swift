import Foundation

public actor SyncEngine {
    public enum Phase: Equatable, Sendable { case idle, downloading, building }

    public struct Progress: Equatable, Sendable {
        public var phase: Phase
        public var completed: Int
        public var total: Int

        public init(phase: Phase, completed: Int, total: Int) {
            self.phase = phase
            self.completed = completed
            self.total = total
        }

        public static let idle = Progress(phase: .idle, completed: 0, total: 0)
    }

    private let paths: SharedPaths
    private let downloader: ListDownloading
    private let compiler: FilterCompiling
    private let refreshInterval: TimeInterval
    private let retryInterval: TimeInterval
    private let missingTextRetryInterval: TimeInterval
    private let debounce: Duration
    private let onProgress: @Sendable (Progress) -> Void

    private var current: Task<Void, Never>?
    private var again = false
    private var forceDownloadRequested = false
    private var debounceTask: Task<Void, Never>?

    /// The last build or publish failure, cleared when a pass publishes or skips the build.
    public private(set) var lastBuildError: String?

    public init(paths: SharedPaths = .current, downloader: ListDownloading, compiler: FilterCompiling,
                refreshInterval: TimeInterval = 24 * 60 * 60,
                retryInterval: TimeInterval = 60 * 60, missingTextRetryInterval: TimeInterval = 60,
                debounce: Duration = .seconds(1),
                onProgress: @escaping @Sendable (Progress) -> Void = { _ in }) {
        self.paths = paths
        self.downloader = downloader
        self.compiler = compiler
        self.refreshInterval = refreshInterval
        self.retryInterval = retryInterval
        self.missingTextRetryInterval = missingTextRetryInterval
        self.debounce = debounce
        self.onProgress = onProgress
    }

    /// Whether a caller asked for another pass of the run in progress.
    var rerunRequested: Bool { again }

    /// Updates the DNS blocklist, optionally refreshing all enabled lists first. A call during a
    /// run asks it for another pass and returns when that run, extra pass included, finishes.
    /// Cancelling any caller stops the run; it is safe to interrupt at any point.
    public func run(forceDownload: Bool = false) async {
        forceDownloadRequested = forceDownloadRequested || forceDownload
        let task: Task<Void, Never>
        if let current {
            again = true
            task = current
        } else {
            // Runs on this actor, so it can't start (or clear `current`) before this assignment.
            task = Task { await runPasses() }
            current = task
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func runPasses() async {
        // Synchronous after the last check of `again`, so no request can be missed.
        defer {
            current = nil
            onProgress(.idle)
        }
        paths.removeLegacySafariFiles()
        repeat {
            again = false
            guard !Task.isCancelled, let settings = try? SettingsStore(paths: paths).load() else { return }
            let updater = FilterUpdater(paths: paths)
            let downloads = DownloadsStore(paths: paths)
            let records = downloads.load()
            let enabled = settings.lists.filter(\.enabled)
            var listDigests = updater.verifiedDigests(for: enabled, records: records)
            // Due per list, so a list that keeps failing doesn't make every run fetch all the others.
            let force = forceDownloadRequested
            forceDownloadRequested = false
            let lists = enabled.filter { list in
                let record = records[list.id]?.matching(list)
                let hasText = listDigests[list.id] != nil
                return force || DownloadRecord.isDue(record, hasText: hasText,
                                            refreshInterval: refreshInterval, retryInterval: retryInterval,
                                            missingTextRetryInterval: missingTextRetryInterval)
            }
            if !lists.isEmpty {
                onProgress(Progress(phase: .downloading, completed: 0, total: lists.count))
                _ = await updater.download(lists, using: downloader)
                guard !Task.isCancelled else { return }
                listDigests = updater.verifiedDigests(for: enabled, records: downloads.load())
            }

            guard !Task.isCancelled else { return }
            let fingerprint = BuildInputs.fingerprint(settings: settings, listDigests: listDigests)
            let previousBuild = BuildRecord.load(paths: paths)
            if previousBuild?.matches(fingerprint: fingerprint, dnsBlocklist: paths.dnsBlocklist) != true {
                onProgress(Progress(phase: .building, completed: 0, total: 0))
                do {
                    let build = Task.detached { [compiler] in try compiler.build(settings: settings) }
                    let output = try await withTaskCancellationHandler {
                        try await build.value
                    } onCancel: {
                        build.cancel()
                    }
                    guard !Task.isCancelled else { return }
                    if again { continue }
                    if let previousBuild, FileManager.default.fileExists(atPath: paths.dnsBlocklist.path) {
                        let missing = enabled.filter { list in
                            guard output.listDigests[list.id] == nil else { return false }
                            if previousBuild.listDomainCounts.isEmpty, previousBuild.dnsDomainCount > 0 {
                                return records[list.id]?.wasEnabledLegacyDNSList == true
                            }
                            return previousBuild.listDomainCounts[list.id] != nil
                        }
                        if !missing.isEmpty {
                            lastBuildError = "Keeping the current DNS blocklist while these lists are unavailable: "
                                + missing.map(\.name).joined(separator: ", ")
                            continue
                        }
                    }
                    let builtFingerprint = BuildInputs.fingerprint(settings: settings, listDigests: output.listDigests)
                    _ = try compiler.publish(output, fingerprint: builtFingerprint)
                    lastBuildError = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    lastBuildError = error.localizedDescription
                }
            } else {
                lastBuildError = nil
            }
        } while again && !Task.isCancelled
    }

    /// Runs after the configured interval without another scheduled edit.
    public func scheduleRun() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self, debounce] in
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }
            await self?.runAfterDebounce()
        }
    }

    private func runAfterDebounce() async {
        guard !Task.isCancelled else { return }
        // Subsequent edits cancel pending sleeps, not a run that already started.
        debounceTask = nil
        await run()
    }
}
