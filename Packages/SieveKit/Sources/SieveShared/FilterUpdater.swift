import FilterKit
import Foundation

/// Downloads filter lists and converts them on device into the files each
/// extension reads from the App Group. Safari reloads are done by the caller
/// (the app), because `SFContentBlockerManager` is not available on macOS tests.
public struct FilterUpdater: Sendable {
    public let paths: SharedPaths

    public init(paths: SharedPaths = .current) { self.paths = paths }

    public struct CompileResult: Sendable {
        /// Shards whose JSON changed and must be reloaded in Safari.
        public var changedShards: [BlockerShard]
        public var ruleCounts: [BlockerShard: Int]
        public var advancedRuleCount: Int
        public var dnsDomainCount: Int
        public var dnsChanged: Bool
        public var stats: PipelineStats
    }

    // MARK: Download

    /// Downloads enabled lists concurrently. Returns per-list errors (nil = success).
    public func download(_ lists: [FilterListConfig], session: URLSession = .shared) async -> [String: String?] {
        try? paths.createDirectories()
        return await withTaskGroup(of: (String, String?).self) { group in
            for list in lists where list.enabled {
                group.addTask {
                    do {
                        var request = URLRequest(url: list.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
                        request.setValue("Sieve/1.0 (iOS content blocker)", forHTTPHeaderField: "User-Agent")
                        let (data, response) = try await session.data(for: request)
                        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                            return (list.id, "HTTP \(http.statusCode)")
                        }
                        guard String(data: data, encoding: .utf8) != nil else { return (list.id, "Not UTF-8 text") }
                        try data.write(to: paths.listText(id: list.id), options: .atomic)
                        return (list.id, nil)
                    } catch {
                        return (list.id, error.localizedDescription)
                    }
                }
            }
            var results: [String: String?] = [:]
            for await (id, error) in group { results[id] = error }
            return results
        }
    }

    public func hasCachedText(for list: FilterListConfig) -> Bool {
        FileManager.default.fileExists(atPath: paths.listText(id: list.id).path)
    }

    // MARK: Compile

    /// Converts cached list text + user rules into shard files, advanced rules and the DNS list.
    public func compile(settings: SieveSettings) throws -> CompileResult {
        try paths.createDirectories()
        var sources: [FilterSource] = []
        var dnsBuilder = DNSBlocklistBuilder()

        for list in settings.lists where list.enabled {
            guard let data = try? Data(contentsOf: paths.listText(id: list.id)) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            switch list.target {
            case .contentBlocker(let shard):
                sources.append(FilterSource(id: list.id, text: text, shard: shard))
            case .dns:
                dnsBuilder.add(listText: text)
            }
        }
        if !settings.userRules.isEmpty {
            sources.append(FilterSource(id: "user-rules", text: settings.userRules, shard: .custom, trusted: true))
            // User `||domain^` rules also apply system-wide.
            dnsBuilder.add(listText: settings.userRules)
        }
        for domain in settings.allowlist { dnsBuilder.allow(domain) }

        let output = try FilterPipeline().run(sources: sources)

        var changed: [BlockerShard] = []
        var counts: [BlockerShard: Int] = [:]
        for shard in BlockerShard.allCases {
            guard let result = output.shards[shard] else { continue }
            counts[shard] = result.ruleCount
            if try writeIfChanged(result.json, to: paths.shard(shard), backup: paths.shardBackup(shard)) {
                changed.append(shard)
            }
        }
        try output.advanced.encoded().write(to: paths.advancedRules, options: .atomic)
        let dnsChanged = try writeIfChanged(dnsBuilder.build(), to: paths.dnsBlocklist, backup: nil)
        if dnsChanged { DarwinNotification.dnsBlocklistChanged.post() }

        return CompileResult(changedShards: changed, ruleCounts: counts, advancedRuleCount: output.advanced.rules.count,
                             dnsDomainCount: dnsBuilder.blockedCount, dnsChanged: dnsChanged, stats: output.stats)
    }

    /// Restores the previous shard after Safari failed to compile the new one.
    public func restoreBackup(_ shard: BlockerShard) throws {
        let backup = paths.shardBackup(shard)
        guard FileManager.default.fileExists(atPath: backup.path) else {
            try Data("[]".utf8).write(to: paths.shard(shard), options: .atomic)
            return
        }
        _ = try FileManager.default.replaceItemAt(paths.shard(shard), withItemAt: backup, backupItemName: nil, options: [])
    }

    private func writeIfChanged(_ data: Data, to url: URL, backup: URL?) throws -> Bool {
        if let existing = try? Data(contentsOf: url, options: .alwaysMapped), existing == data { return false }
        if let backup, FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: backup)
            try FileManager.default.copyItem(at: url, to: backup)
        }
        try data.write(to: url, options: .atomic)
        return true
    }
}
