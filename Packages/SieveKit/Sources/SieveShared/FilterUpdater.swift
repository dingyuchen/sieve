import FilterKit
import Foundation

public protocol ListDownloading: Sendable {
    /// The previous record is supplied only when the cached text exists.
    func fetch(_ list: FilterListConfig, previous: DownloadRecord?) async -> FetchResult
}

public enum FetchResult: Sendable {
    case notModified
    case downloaded(Data, etag: String?, lastModified: String?)
    case failed(String)
}

public struct URLSessionListDownloader: ListDownloading {
    private let session: URLSession

    public init(session: URLSession = .shared) { self.session = session }

    public func fetch(_ list: FilterListConfig, previous: DownloadRecord?) async -> FetchResult {
        var request = URLRequest(url: list.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("Sieve/1.0 (iOS content blocker)", forHTTPHeaderField: "User-Agent")
        request.setValue(previous?.etag, forHTTPHeaderField: "If-None-Match")
        request.setValue(previous?.lastModified, forHTTPHeaderField: "If-Modified-Since")
        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            if let http {
                if http.statusCode == 304 { return .notModified }
                guard (200..<300).contains(http.statusCode) else { return .failed("HTTP \(http.statusCode)") }
            }
            guard String(data: data, encoding: .utf8) != nil else { return .failed("Not UTF-8 text") }
            return .downloaded(data, etag: http?.value(forHTTPHeaderField: "ETag"),
                               lastModified: http?.value(forHTTPHeaderField: "Last-Modified"))
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

public struct BuildOutput: Sendable {
    public var shards: [BlockerShard: Data]
    public var advanced: Data
    public var dns: Data
    public var ruleCounts: [BlockerShard: Int]
    public var advancedRuleCount: Int
    public var dnsDomainCount: Int
    public var truncatedCount: Int
    public var stats: PipelineStats

    public init(shards: [BlockerShard: Data], advanced: Data, dns: Data, ruleCounts: [BlockerShard: Int],
                advancedRuleCount: Int, dnsDomainCount: Int, truncatedCount: Int, stats: PipelineStats) {
        self.shards = shards
        self.advanced = advanced
        self.dns = dns
        self.ruleCounts = ruleCounts
        self.advancedRuleCount = advancedRuleCount
        self.dnsDomainCount = dnsDomainCount
        self.truncatedCount = truncatedCount
        self.stats = stats
    }
}

public struct PublishResult: Sendable {
    public var changedShards: [BlockerShard]
    public var dnsChanged: Bool

    public init(changedShards: [BlockerShard], dnsChanged: Bool) {
        self.changedShards = changedShards
        self.dnsChanged = dnsChanged
    }
}

public protocol FilterCompiling: Sendable {
    func build(settings: SieveSettings) throws -> BuildOutput
    func publish(_ output: BuildOutput, fingerprint: String) throws -> PublishResult
}

public struct FilterUpdater: FilterCompiling {
    public let paths: SharedPaths

    public init(paths: SharedPaths = .current) { self.paths = paths }

    private enum DownloadOutcome: Sendable {
        case downloaded(DownloadRecord)
        case notModified
        case failed(String)
    }

    /// Downloads enabled lists concurrently. Returns per-list errors (nil on success).
    public func download(_ lists: [FilterListConfig], using downloader: ListDownloading) async -> [String: String?] {
        let enabled = lists.filter(\.enabled)
        guard !enabled.isEmpty else { return [:] }
        do {
            try FileManager.default.createDirectory(at: paths.listsDirectory, withIntermediateDirectories: true)
        } catch {
            return enabled.reduce(into: [:]) { $0[$1.id] = error.localizedDescription }
        }

        let store = DownloadsStore(paths: paths)
        let previous = store.load()
        // Fetch and write in parallel. Merge record changes together after all text writes finish.
        let results = await withTaskGroup(of: (String, DownloadOutcome).self) { group in
            for list in enabled {
                group.addTask {
                    let record = hasCachedText(for: list) ? previous[list.id] : nil
                    switch await downloader.fetch(list, previous: record) {
                    case .downloaded(let data, let etag, let lastModified):
                        do {
                            try data.write(to: paths.listText(id: list.id), options: .atomic)
                            let now = Date.now
                            let record = DownloadRecord(sha256: Digest.sha256(data), etag: etag,
                                                        lastModified: lastModified, date: now, lastAttempt: now)
                            return (list.id, .downloaded(record))
                        } catch {
                            return (list.id, .failed(error.localizedDescription))
                        }
                    case .notModified:
                        return (list.id, .notModified)
                    case .failed(let error):
                        return (list.id, .failed(error))
                    }
                }
            }
            var results: [String: DownloadOutcome] = [:]
            for await (id, result) in group { results[id] = result }
            return results
        }

        var errors: [String: String?] = [:]
        do {
            let now = Date.now
            try store.update { records in
                for (id, result) in results {
                    switch result {
                    case .downloaded(let record):
                        records[id] = record
                        errors[id] = .some(nil)
                    case .notModified:
                        records[id, default: DownloadRecord()].date = now
                        records[id]?.lastAttempt = now
                        records[id]?.lastError = nil
                        errors[id] = .some(nil)
                    case .failed(let error):
                        records[id, default: DownloadRecord()].lastError = error
                        records[id]?.lastAttempt = now
                        errors[id] = error
                    }
                }
            }
        } catch {
            for (id, result) in results {
                if case .failed(let message) = result {
                    errors[id] = message
                } else {
                    errors[id] = error.localizedDescription
                }
            }
        }
        return errors
    }

    public func download(_ lists: [FilterListConfig], session: URLSession = .shared) async -> [String: String?] {
        await download(lists, using: URLSessionListDownloader(session: session))
    }

    public func hasCachedText(for list: FilterListConfig) -> Bool {
        FileManager.default.fileExists(atPath: paths.listText(id: list.id).path)
    }

    /// Converts cached text and user rules without writing to the shared container.
    public func build(settings: SieveSettings) throws -> BuildOutput {
        try Task.checkCancellation()
        var sources: [FilterSource] = []
        var dnsTexts: [String] = []
        for list in settings.lists.filter(\.enabled).sorted(by: { $0.id < $1.id }) {
            try Task.checkCancellation()
            guard let data = try? Data(contentsOf: paths.listText(id: list.id)) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            switch list.target {
            case .contentBlocker(let shard):
                sources.append(FilterSource(id: list.id, text: text, shard: shard))
            case .dns:
                dnsTexts.append(text)
            }
        }
        if !settings.userRules.isEmpty {
            sources.append(FilterSource(id: "user-rules", text: settings.userRules, shard: .custom, trusted: true))
            dnsTexts.append(settings.userRules)
        }

        // The DNS list doesn't depend on the conversion, so it's built alongside it.
        var converted: Result<(PipelineOutput, Data), Error>!
        var dns = DNSBlocklistBuilder()
        var dnsData = Data()
        DispatchQueue.concurrentPerform(iterations: 2) { task in
            if task == 0 {
                converted = Result {
                    let output = try FilterPipeline().run(sources: sources)
                    return (output, try output.advanced.encoded())
                }
            } else {
                for text in dnsTexts { dns.add(listText: text) }
                dnsData = dns.build()
            }
        }
        let (output, advanced) = try converted.get()
        try Task.checkCancellation()
        return BuildOutput(shards: output.shards.mapValues(\.json), advanced: advanced, dns: dnsData,
                           ruleCounts: output.shards.mapValues(\.ruleCount), advancedRuleCount: output.advanced.rules.count,
                           dnsDomainCount: dns.blockedCount, truncatedCount: output.shards.values.reduce(0) { $0 + $1.truncated },
                           stats: output.stats)
    }

    public func publish(_ output: BuildOutput, fingerprint: String) throws -> PublishResult {
        try Task.checkCancellation()
        try paths.createDirectories()
        let dnsChanged = try writeIfChanged(output.dns, to: paths.dnsBlocklist)
        defer { if dnsChanged { DarwinNotification.dnsBlocklistChanged.post() } }
        _ = try writeIfChanged(output.advanced, to: paths.advancedRules)
        var changedShards: [BlockerShard] = []
        for shard in BlockerShard.allCases {
            guard let data = output.shards[shard], try writeIfChanged(data, to: paths.shard(shard)) else { continue }
            changedShards.append(shard)
        }
        if !changedShards.isEmpty {
            try SafariStateStore(paths: paths).update { states in
                for shard in changedShards { states[shard]?.rejected = nil }
            }
        }

        try Task.checkCancellation()
        let counts = Dictionary(uniqueKeysWithValues: output.ruleCounts.map { ($0.key.rawValue, $0.value) })
        let record = BuildRecord(fingerprint: fingerprint, date: .now, ruleCounts: counts,
                                 advancedRuleCount: output.advancedRuleCount, dnsDomainCount: output.dnsDomainCount,
                                 unsupportedCount: output.stats.unsupported, truncatedCount: output.truncatedCount)
        try JSONFile.write(record, to: paths.build)
        return PublishResult(changedShards: changedShards, dnsChanged: dnsChanged)
    }

    private func writeIfChanged(_ data: Data, to url: URL) throws -> Bool {
        if let existing = try? Data(contentsOf: url, options: .alwaysMapped), existing == data { return false }
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
        return true
    }

    public struct CompileResult: Sendable {
        public var changedShards: [BlockerShard]
        public var ruleCounts: [BlockerShard: Int]
        public var advancedRuleCount: Int
        public var dnsDomainCount: Int
        public var truncatedCount: Int
        public var dnsChanged: Bool
        public var stats: PipelineStats
    }

    public func compile(settings: SieveSettings) async throws -> CompileResult {
        let fingerprint = BuildInputs.fingerprint(settings: settings, downloads: DownloadsStore(paths: paths).load())
        let output = try build(settings: settings)
        let result = try publish(output, fingerprint: fingerprint)
        return CompileResult(changedShards: result.changedShards, ruleCounts: output.ruleCounts,
                             advancedRuleCount: output.advancedRuleCount, dnsDomainCount: output.dnsDomainCount,
                             truncatedCount: output.truncatedCount, dnsChanged: result.dnsChanged, stats: output.stats)
    }
}
