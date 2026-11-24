import CryptoKit
import FilterKit
import Foundation

/// Which version of each shard file Safari last loaded, and with which allowlist (the
/// blocker extensions merge the allowlist in at load time).
///
/// Written by whoever reloads a blocker (the app or the web extension), only for a reload
/// that succeeded while the very same file stayed in place, so it never claims more than
/// Safari did. A version is the file's content hash plus its file number: every write is
/// atomic (a new file), so replacing A with B and back with A is not mistaken for A.
///
/// From it, "Safari has never loaded the file on disk" is a comparison rather than
/// bookkeeping that every update, retry and popup toggle must keep in step:
/// - such a shard needs a reload (even after the app was killed mid-update), as does one
///   loaded with a different allowlist than the current one (e.g. an allowlist edit whose
///   reload failed or never ran);
/// - only such a shard may be rolled back when Safari rejects it, since a loaded file
///   failing (e.g. an allowlist reload) says nothing against its rules;
/// - only such a shard keeps its backup when a newer file is written.
///
/// Installs from before the ledger start with no entries: every shard counts as not loaded
/// until Safari confirms it, which costs one reload of each and keeps their backups safe.
public struct LoadLedger: Sendable {
    public let paths: SharedPaths

    public init(paths: SharedPaths = .current) { self.paths = paths }

    /// A confirmed load couldn't be recorded. Not a sign of bad rules: never roll back on it.
    public struct WriteError: LocalizedError {
        public var underlying: Error
        public var errorDescription: String? { "Could not record the load: \(underlying.localizedDescription)" }
    }

    struct Entry: Codable, Equatable {
        var version: String
        var allowlist: String?
        var time: Date
    }

    /// Fingerprint of an allowlist as the blocker extensions apply it.
    public static func allowlistDigest(_ allowlist: [String]) -> String {
        let canonical = Set(allowlist.map(Domain.normalize)).sorted().joined(separator: "\n")
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The current allowlist's fingerprint, from stored settings (for owed-shard scans; an
    /// unreadable file reads as empty, which only makes shards loaded with a non-empty
    /// allowlist count as owed).
    public func currentAllowlistDigest() -> String { Self.allowlistDigest(SettingsStore(paths: paths).load().allowlist) }

    /// The stored allowlist's revision and fingerprint, from one strict read (nil if settings
    /// can't be read: unknown, never "empty"). Comparing both before and after a reload
    /// catches an edit that was undone meanwhile (same contents, but the extension may have
    /// read the in-between one).
    public func currentAllowlist() -> AllowlistState? {
        guard let settings = try? SettingsStore(paths: paths).loadStrict() else { return nil }
        return AllowlistState(revision: settings.allowlistRevision, digest: Self.allowlistDigest(settings.allowlist))
    }

    public struct AllowlistState: Equatable, Sendable {
        public var revision: Int?
        public var digest: String
    }

    /// Shards Safari should reload: their file, or the allowlist, differs from their last load.
    /// A shard file that can't be read counts as owed (only a missing one is skipped).
    public func needsReload(allowlistDigest: String) -> Set<BlockerShard> {
        let entries = (try? entries()) ?? [:]
        return Set(BlockerShard.allCases.filter { shard in
            guard let version = fileVersion(shard) else { return !shardIsMissing(shard) }
            guard let entry = entries[shard.rawValue] else { return true }
            return entry.version != version || entry.allowlist != allowlistDigest
        })
    }

    /// Whether Safari has loaded `version` of the shard (read by the caller under the shard's
    /// `ShardLock`, so no reload of it is in flight) with the allowlist `allowlistDigest`.
    /// No file: nothing to load. An unreadable ledger answers "no" (reload it).
    /// A shard file that can't be read isn't "no file": it answers "no".
    public func isCurrent(_ shard: BlockerShard, version: String?, allowlistDigest: String) -> Bool {
        guard let version else { return shardIsMissing(shard) }
        guard let entry = (try? entries())?[shard.rawValue] else { return false }
        return entry.version == version && entry.allowlist == allowlistDigest
    }

    /// Only "no such file" (an unreadable or inaccessible file is not missing).
    func shardIsMissing(_ shard: BlockerShard) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: paths.shard(shard).path)
            return false
        } catch {
            return Self.isNoSuchFile(error)
        }
    }

    static func isNoSuchFile(_ error: Error) -> Bool {
        guard let error = error as? CocoaError else { return false }
        return error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }

    /// Called under the shard's lock just before asking Safari to reload it. Safari may apply
    /// the reload even if this process ends before recording it, so until it's recorded which
    /// allowlist Safari has is unknown: forget it (the shard counts as owed). The loaded file
    /// version stays, for rollback and backup decisions. A damaged ledger (one that reads but
    /// doesn't decode) already counts every shard as owed and is only ever reset, so there's
    /// nothing to mark; any other failure, e.g. a ledger that can't be read right now, is
    /// thrown (retry later rather than reload unmarked).
    public func markReloading(_ shard: BlockerShard) throws {
        do {
            try transaction { entries in
                guard var entry = entries[shard.rawValue], entry.allowlist != nil else { return }
                entry.allowlist = nil
                entries[shard.rawValue] = entry
            }
        } catch is DamagedError {
            return
        } catch {
            throw WriteError(underlying: error)
        }
    }

    private var url: URL { paths.shardsDirectory.appendingPathComponent("loaded.json") }

    /// The version of the shard file on disk (content hash + file number), or nil if none.
    public func fileVersion(_ shard: BlockerShard) -> String? {
        let file = paths.shard(shard)
        guard let data = try? Data(contentsOf: file, options: .alwaysMapped),
              let number = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.systemFileNumber] as? NSNumber
        else { return nil }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return "\(hash):\(number)"
    }

    /// Whether Safari has loaded the shard file currently on disk. An unreadable ledger
    /// answers "no" (reload it); decisions that could discard rules (rollback, dropping a
    /// backup) go through transactions, which fail instead.
    public func isLoaded(_ shard: BlockerShard) -> Bool {
        guard let version = fileVersion(shard) else { return shardIsMissing(shard) }  // no file: nothing to load
        return (try? entries())?[shard.rawValue]?.version == version
    }

    /// Shards whose file on disk Safari hasn't loaded (all of them if the ledger is unreadable;
    /// an unreadable shard file counts too).
    public func unloadedShards() -> Set<BlockerShard> {
        let entries = (try? entries()) ?? [:]
        return Set(BlockerShard.allCases.filter { shard in
            guard let version = fileVersion(shard) else { return !shardIsMissing(shard) }
            return entries[shard.rawValue]?.version != version
        })
    }

    /// Records that Safari loaded `version` with the allowlist `allowlistDigest`, if that file
    /// is still the one on disk (checked inside the transaction, so a concurrent restore can't
    /// slip in between) and no newer load was recorded by another process.
    /// A damaged ledger is replaced here (and only here), so it heals on the next load.
    /// - Parameter heldShardLock: the caller has held the shard's `ShardLock` since reading
    ///   `version`; every writer of shard files takes it, so the file can't have changed and
    ///   isn't hashed again.
    public func recordLoaded(_ shard: BlockerShard, version: String, allowlistDigest: String? = nil, at time: Date,
                             heldShardLock: Bool = false) throws {
        try transaction(resetIfDamaged: true) { entries in
            guard heldShardLock || fileVersion(shard) == version else { return }
            if let existing = entries[shard.rawValue], existing.time > time { return }
            entries[shard.rawValue] = Entry(version: version, allowlist: allowlistDigest, time: time)
        }
    }

    /// Runs `restore` (a rollback) only if Safari has never loaded the shard's current file,
    /// atomically with respect to `recordLoaded` in any process: a load confirmed just before
    /// wins, and one confirmed just after no longer matches the restored file.
    /// - Returns: `restore`'s result, or nil if the file was loaded (nothing restored).
    public func restoreIfUnloaded(_ shard: BlockerShard, _ restore: () throws -> Int?) throws -> Int? {
        try transaction { entries in
            guard let version = fileVersion(shard), entries[shard.rawValue]?.version != version else { return nil }
            try Task.checkCancellation()  // last moment before discarding the file
            return try restore()
        }
    }

    /// Whether Safari loaded the shard's current file, for decisions that could discard rules
    /// (e.g. whether the file must become the backup): throws rather than guessing, if the
    /// ledger (`DamagedError`, `UnreadableError`) or the shard file (`UnreadableError`) can't
    /// be read. Call it holding the shard's `ShardLock`; loads are only recorded under that
    /// lock, so the answer stays true while the caller works, without blocking the ledger.
    public func isLoadedStrict(_ shard: BlockerShard) throws -> Bool {
        guard let version = fileVersion(shard) else {
            if shardIsMissing(shard) { return true }  // no file: nothing to keep
            throw UnreadableError(underlying: CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: paths.shard(shard).path]))
        }
        return try entries()[shard.rawValue]?.version == version
    }

    func entries() throws -> [String: Entry] {
        var result: Result<[String: Entry], Error> = .success([:])
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { url in
            result = Result { try Self.read(url) }
        }
        // Couldn't coordinate: the ledger can't be read right now (not damaged, not empty).
        if let error { throw UnreadableError(underlying: error) }
        return try result.get()
    }

    /// Read–modify–write as one coordinated access (the app and the extension both write).
    private func transaction<T>(resetIfDamaged: Bool = false, _ body: (inout [String: Entry]) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: paths.shardsDirectory, withIntermediateDirectories: true)
        var coordinationError: NSError?
        var outcome: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forMerging, error: &coordinationError) { url in
            outcome = Result {
                var entries: [String: Entry]
                // Only a damaged ledger is reset; one that can't be read right now may be fine later.
                do { entries = try Self.read(url) } catch is DamagedError where resetIfDamaged { entries = [:] }
                let before = entries
                let result = try body(&entries)
                if entries != before { try JSONEncoder().encode(entries).write(to: url, options: .atomic) }
                return result
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw CocoaError(.fileWriteUnknown) }
        return try outcome.get()
    }

    /// The ledger can't be decoded, so which versions were loaded is unknown (until a load
    /// is recorded, which replaces it).
    public struct DamagedError: LocalizedError {
        public var underlying: Error
        public var errorDescription: String? { "The load record is damaged: \(underlying.localizedDescription)" }
    }

    /// A file (the ledger or a shard) can't be read right now (e.g. data protection, I/O): it
    /// may be fine later, so it's neither "missing" nor "damaged" (never reset).
    public struct UnreadableError: LocalizedError {
        public var underlying: Error
        public var errorDescription: String? { "Could not read the load record: \(underlying.localizedDescription)" }
    }

    /// Only a missing ledger reads as empty; one that can't be read or decoded is an error.
    private static func read(_ url: URL) throws -> [String: Entry] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if isNoSuchFile(error) { return [:] }
            throw UnreadableError(underlying: error)
        }
        do {
            return try JSONDecoder().decode([String: Entry].self, from: data)
        } catch {
            throw DamagedError(underlying: error)
        }
    }
}
