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
        public var truncatedCount: Int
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
    ///
    /// Shard files are written last, so a failure writing the DNS list or advanced rules
    /// aborts before any shard changes. (Shards replaced before a later failure are found by
    /// `LoadLedger`: their file no longer matches what Safari loaded.)
    /// - Parameter ledger: when given, a shard's file becomes its backup only if Safari loaded
    ///   it (decided under the ledger lock at the moment of replacing it); otherwise the backup
    ///   (the last loaded rules) is kept, so a later rejection still rolls back to rules Safari
    ///   accepted. Without a ledger the replaced file always becomes the backup.
    ///
    /// While it runs, a marker file says a conversion is in progress; it's removed only when
    /// every file has been published. If the app is cancelled or killed part-way (leaving
    /// files from different conversions), `conversionPending` tells the next launch to
    /// convert again from the stored inputs.
    /// - Parameter generation: from `beginConversion()`, taken before reading the inputs in
    ///   `settings`. The caller then owns it and calls `finishConversion` once it has also
    ///   saved what it needs (e.g. the app's conversion summary). Without one, `compile`
    ///   finishes its own generation when publishing completes.
    public func compile(settings: SieveSettings, ledger: LoadLedger? = nil,
                        generation: String? = nil) async throws -> CompileResult {
        try paths.createDirectories()
        // Cancellation is checked right before each thing published, so a cancelled update
        // (e.g. an expired background refresh) stops replacing files.
        try Task.checkCancellation()
        let ownGeneration = generation == nil ? try beginConversion() : nil
        // From here on outputs get replaced; the inputs (downloaded lists) for this generation
        // are in place, so if it's interrupted it can be finished from cache (see
        // `conversionPublishing`). A newer edit's generation won't match.
        try Data((generation ?? ownGeneration ?? "").utf8).write(to: publishingMarker, options: .atomic)
        let dns = try writeDNSBlocklist(settings: settings)

        var sources: [FilterSource] = []
        for list in settings.lists where list.enabled {
            guard case .contentBlocker(let shard) = list.target, let text = cachedText(for: list) else { continue }
            sources.append(FilterSource(id: list.id, text: text, shard: shard))
        }
        if !settings.userRules.isEmpty {
            sources.append(FilterSource(id: "user-rules", text: settings.userRules, shard: .custom, trusted: true))
        }

        let output = try FilterPipeline().run(sources: sources)

        let advanced = try output.advanced.encoded()
        try Task.checkCancellation()
        try advanced.write(to: paths.advancedRules, options: .atomic)

        var changed: [BlockerShard] = []
        var counts: [BlockerShard: Int] = [:]
        for shard in BlockerShard.allCases {
            guard let result = output.shards[shard] else { continue }
            counts[shard] = result.ruleCount
            // Unchanged (the usual case): nothing to write or decide, so no lock or hashing.
            if let existing = try? Data(contentsOf: paths.shard(shard), options: .alwaysMapped), existing == result.json {
                continue
            }
            try Task.checkCancellation()
            let json = result.json
            let write = { @Sendable (loaded: Bool) in
                try writeIfChanged(json, to: paths.shard(shard), backup: loaded ? paths.shardBackup(shard) : nil)
            }
            let didChange: Bool
            if let ledger {
                // Under the shard lock (like reload and rollback): a reload in progress elsewhere is
                // recorded first, so its file correctly becomes the backup, and no load of this
                // shard can be recorded while the file is replaced. The ledger itself isn't held.
                didChange = try await ShardLock.withLock(shard, paths: paths) {
                    let loaded: Bool
                    do {
                        loaded = try ledger.isLoadedStrict(shard)
                    } catch is LoadLedger.DamagedError, is LoadLedger.UnreadableError {
                        // Load state unknown (the ledger or the shard can't be read): replace the
                        // shard but keep its backup (it may be the last loaded rules). Rollback
                        // stays blocked until the ledger can be read again or heals.
                        loaded = false
                    }
                    try Task.checkCancellation()  // the lock may have taken a while
                    return try write(loaded)
                }
            } else {
                didChange = try write(true)
            }
            if didChange { changed.append(shard) }
        }

        if let ownGeneration { try? finishConversion(ownGeneration) }
        return CompileResult(changedShards: changed, ruleCounts: counts, advancedRuleCount: output.advanced.rules.count,
                             dnsDomainCount: dns.blockedCount,
                             truncatedCount: output.shards.values.reduce(0) { $0 + $1.truncated },
                             dnsChanged: dns.changed, stats: output.stats)
    }

    /// Format of dns.bin's contents. Version 1 baked the user allowlist in, so removing a
    /// site kept its DNS exemption; version 2 leaves the allowlist to the tunnel.

    /// A dns.bin in an older format is on disk (see `migrateDNSBlocklistIfNeeded`). The format
    /// is in the file's own header, so it's replaced atomically with the contents.
    public var dnsMigrationNeeded: Bool {
        guard let version = DNSBlocklist.storedVersion(at: paths.dnsBlocklist) else { return false }
        return version < DNSBlocklist.version
    }

    /// Rebuilds a dns.bin written in an older format, once. Cheap: cached list text only.
    /// Run by the app and by the DNS tunnel; whichever publishes first wins, and a migration
    /// never replaces a file published meanwhile (rechecked under the DNS publish lock).
    /// - Parameter deferToConversion: skip if a conversion is pending (it publishes the new
    ///   format itself), checked again under the publish lock. The tunnel defers; the app's
    ///   fallback (after a failed conversion) doesn't.
    public func migrateDNSBlocklistIfNeeded(settings: SieveSettings, deferToConversion: Bool = false) throws {
        guard dnsMigrationNeeded, !(deferToConversion && conversionPending) else { return }
        _ = try writeDNSBlocklist(settings: settings, onlyIfMigrationNeeded: true, deferToConversion: deferToConversion)
    }

    /// DNS lists + user `||domain^` rules. The user's allowlist is deliberately not baked in:
    /// the tunnel applies the live allowlist from settings, so allowlist edits (from the app
    /// or the Safari popup) take effect without rebuilding this file.
    private func writeDNSBlocklist(settings: SieveSettings, onlyIfMigrationNeeded: Bool = false,
                                   deferToConversion: Bool = false) throws -> (blockedCount: Int, changed: Bool) {
        var builder = DNSBlocklistBuilder()
        for list in settings.lists where list.enabled {
            try Task.checkCancellation()
            guard case .dns = list.target, let text = cachedText(for: list) else { continue }
            builder.add(listText: text)
        }
        // User `||domain^` rules also apply system-wide.
        if !settings.userRules.isEmpty { builder.add(listText: settings.userRules) }
        let data = builder.build()
        try Task.checkCancellation()
        // Publishing is serialized across processes (app conversions, app and tunnel
        // migrations): building took a while, so a migration rechecks that it's still owed.
        let changed = try withDNSPublishLock { () -> Bool in
            if onlyIfMigrationNeeded, !dnsMigrationNeeded || (deferToConversion && conversionPending) { return false }
            return try writeIfChanged(data, to: paths.dnsBlocklist, backup: nil)
        }
        if changed { DarwinNotification.dnsBlocklistChanged.post() }
        return (builder.blockedCount, changed)
    }

    /// Held only while writing dns.bin (brief), so a blocking `flock` is fine here.
    private func withDNSPublishLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(paths.root.appendingPathComponent(".dns.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }

    private var pendingMarker: URL { paths.root.appendingPathComponent("conversion.pending") }

    /// A conversion started but didn't finish publishing (see `compile`), or its inputs were
    /// changed (`markConversionPending`) and it hasn't run since.
    public var conversionPending: Bool { FileManager.default.fileExists(atPath: pendingMarker.path) }

    /// Records that the conversion inputs (lists, user rules, list text) are about to change,
    /// before they're saved: if the app ends before converting, the next launch converts.
    /// Each mark is a new generation, so a conversion of older inputs can't clear it.
    /// - Returns: the new generation.
    @discardableResult
    public func markConversionPending() throws -> String {
        try coordinatedMarker { url in try Self.writeGeneration(to: url) }
    }

    /// Call before reading the inputs to convert: returns the current generation (marking one
    /// if none is pending), which `compile` clears when done unless a newer edit replaced it.
    public func beginConversion() throws -> String {
        try coordinatedMarker { url in
            if let data = try? Data(contentsOf: url), let current = String(data: data, encoding: .utf8), !current.isEmpty {
                return current
            }
            return try Self.writeGeneration(to: url)
        }
    }

    /// Clears the pending marker if it still holds `generation` (no newer edit re-marked it).
    public func finishConversion(_ generation: String) throws {
        try coordinatedMarker { url in
            guard let data = try? Data(contentsOf: url), String(data: data, encoding: .utf8) == generation else { return }
            try FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: publishingMarker)
        }
    }

    private var publishingMarker: URL { paths.root.appendingPathComponent("conversion.publishing") }

    /// A pending conversion got as far as replacing outputs, so its downloads were done:
    /// finish it from cached list text rather than waiting on the network again.
    public var conversionPublishing: Bool {
        guard let pending = try? Data(contentsOf: pendingMarker), !pending.isEmpty,
              let publishing = try? Data(contentsOf: publishingMarker) else { return false }
        return pending == publishing
    }

    @discardableResult
    private static func writeGeneration(to url: URL) throws -> String {
        let generation = UUID().uuidString
        try Data(generation.utf8).write(to: url, options: .atomic)
        return generation
    }

    /// Marks, begins and finishes are serialized (across processes too) on the marker file.
    private func coordinatedMarker<T>(_ body: (URL) throws -> T) throws -> T {
        try paths.createDirectories()
        var coordinationError: NSError?
        var outcome: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: pendingMarker, options: .forMerging, error: &coordinationError) { url in
            outcome = Result { try body(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw CocoaError(.fileWriteUnknown) }
        return try outcome.get()
    }

    private func cachedText(for list: FilterListConfig) -> String? {
        (try? Data(contentsOf: paths.listText(id: list.id))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Puts the previous shard back after Safari failed to load the new one.
    ///
    /// With no previous shard (first conversion) the new one stays in place: emptying it
    /// would leave the blocker with no rules at all once the user enables it, and a reload
    /// can fail for reasons unrelated to the rules (e.g. Safari's loader being unavailable).
    /// - Parameter beforeReplacing: called with the backup's rule count just before the shard
    ///   file is replaced, so a caller can record the rollback first: if the app ends between
    ///   the record and the replacement, the rejected file is still there (never loaded) and
    ///   the next retry rejects and rolls it back again.
    /// - Returns: the restored shard's rule count, or nil if there was no previous shard, or
    ///   it holds the very rules that were rejected (e.g. a restored backup that Safari now
    ///   rejects too): copying it over itself and compiling it again wouldn't help.
    @discardableResult
    public func restoreBackup(_ shard: BlockerShard, beforeReplacing: (Int) throws -> Void = { _ in }) throws -> Int? {
        let fm = FileManager.default
        let backup = paths.shardBackup(shard)
        guard fm.fileExists(atPath: backup.path) else { return nil }
        if let live = try? Data(contentsOf: paths.shard(shard), options: .alwaysMapped),
           let previous = try? Data(contentsOf: backup, options: .alwaysMapped), live == previous {
            return nil
        }
        // Rare path (Safari rejected a list), so counting by parsing is fine.
        let rules = try JSONSerialization.jsonObject(with: Data(contentsOf: backup, options: .alwaysMapped))
        let count = (rules as? [Any])?.count ?? 0
        // Restore a copy: the backup stays the last confirmed rules until another version
        // is confirmed, in case loading this one is interrupted and a newer one is rejected.
        let copy = paths.shardsDirectory.appendingPathComponent(".\(shard.rawValue).restore.json")
        try? fm.removeItem(at: copy)
        try fm.copyItem(at: backup, to: copy)
        do {
            try Task.checkCancellation()  // the copy may have taken a while
        } catch {
            try? fm.removeItem(at: copy)
            throw error
        }
        // Recording and replacing are one step: once the rollback is recorded, the (quick,
        // local) replacement always follows, so the record never describes a restore that
        // didn't happen. Cancellation is honoured above, before anything is recorded.
        do {
            try beforeReplacing(count)
        } catch {
            try? fm.removeItem(at: copy)
            throw error
        }
        _ = try fm.replaceItemAt(paths.shard(shard), withItemAt: copy, backupItemName: nil, options: [])
        return count
    }

    private func writeIfChanged(_ data: Data, to url: URL, backup: URL?) throws -> Bool {
        if let existing = try? Data(contentsOf: url, options: .alwaysMapped), existing == data { return false }
        try Task.checkCancellation()  // after the (possibly slow) comparison, before changing anything
        if let backup, FileManager.default.fileExists(atPath: url.path) {
            // Staged first: the previous backup stays until the new one is complete, so a copy
            // that fails (or is cancelled) never leaves no backup at all.
            let staged = backup.deletingLastPathComponent().appendingPathComponent("." + backup.lastPathComponent + ".staged")
            try? FileManager.default.removeItem(at: staged)
            do {
                try FileManager.default.copyItem(at: url, to: staged)
                try Task.checkCancellation()  // the copy may have taken a while
            } catch {
                try? FileManager.default.removeItem(at: staged)
                throw error
            }
            guard rename(staged.path, backup.path) == 0 else {  // atomic replace
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                try? FileManager.default.removeItem(at: staged)
                throw error
            }
        }
        try data.write(to: url, options: .atomic)
        return true
    }
}
