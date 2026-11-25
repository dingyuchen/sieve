import FilterKit
import Foundation

public struct Reconciler: Sendable {
    private let paths: SharedPaths
    private let reloader: SafariReloading
    private let retryDelay: Duration
    private let attempts: Int

    public init(paths: SharedPaths = .current, reloader: SafariReloading,
                retryDelay: Duration = .milliseconds(300), attempts: Int = 3) {
        self.paths = paths
        self.reloader = reloader
        self.retryDelay = retryDelay
        self.attempts = attempts
    }

    private struct Owed {
        var shard: BlockerShard
        /// Nil if the shard file can't be read.
        var shardHash: String?
        var allowlistDigest: String
    }

    /// Returns owed shards in shard order, or nil if settings are unreadable.
    public func owedShards() -> [BlockerShard]? {
        owed()?.map(\.shard)
    }

    private func owed() -> [Owed]? {
        guard let settings = try? SettingsStore(paths: paths).load() else { return nil }
        let digest = Digest.allowlist(settings.allowlist)
        let states = SafariStateStore(paths: paths).load()
        return BlockerShard.allCases.compactMap { shard in
            do {
                guard let hash = try Digest.sha256(fileAt: paths.shard(shard)) else { return nil }
                let state = states[shard]
                if state?.loadedShardHash == hash && state?.loadedAllowlistDigest == digest { return nil }
                if state?.rejectedShardHash == hash && state?.rejectedAllowlistDigest == digest { return nil }
                return Owed(shard: shard, shardHash: hash, allowlistDigest: digest)
            } catch {
                return Owed(shard: shard, shardHash: nil, allowlistDigest: digest)
            }
        }
    }

    /// Enable rollback only for callers that own the shard files.
    public func reconcile(rollback: Bool, shouldStop: @Sendable () async -> Bool = { false },
                          progress: (@Sendable (Int, Int) async -> Void)? = nil) async {
        guard attempts > 0, !Task.isCancelled, let owed = owed() else { return }
        let state = SafariStateStore(paths: paths)
        for (completed, item) in owed.enumerated() {
            let shard = item.shard
            if Task.isCancelled { return }
            if await shouldStop() { return }
            await progress?(completed, owed.count)
            do {
                do {
                    try await reload(shard, promote: rollback)
                } catch {
                    if error is CancellationError { throw error }
                    try Task.checkCancellation()
                    guard rollback, ReloadError.isRejection(error) else { throw error }
                    guard restoreGood(shard) else {
                        // Nothing to fall back to. The owner's shard can't change mid-pass, and an
                        // allowlist edited since `owed()` only makes the shard owed again.
                        if let hash = item.shardHash {
                            try? state.update(shard) {
                                $0.rejectedShardHash = hash
                                $0.rejectedAllowlistDigest = item.allowlistDigest
                            }
                        }
                        throw error
                    }
                    try? state.update(shard) {
                        $0.rejected = "Safari rejected the new rules: \(error.localizedDescription)"
                        $0.lastError = nil
                    }
                    try await reload(shard, promote: true)
                }
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                try? state.update(shard) { $0.lastError = error.localizedDescription }
            }
        }
    }

    private func reload(_ shard: BlockerShard, promote: Bool) async throws {
        let served = ServedStore(paths: paths)
        for attempt in 1...attempts {
            try Task.checkCancellation()
            let before = served.read(shard)?.counter ?? 0
            do {
                try await reloader.reload(shard)
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                guard attempt < attempts, ReloadError.isTransient(error) else { throw error }
                try await Task.sleep(for: retryDelay * attempt)
                continue
            }

            try Task.checkCancellation()
            // Safari is assumed to call the extension on every reload (unverified on device).
            // No serve or overlapping serves leave the shard owed for a later pass.
            guard let after = served.read(shard), before < Int.max, after.counter == before + 1 else { return }
            // Missing serve writes and failed Safari state writes leave the shard owed.
            try? SafariStateStore(paths: paths).update(shard) {
                $0.loadedShardHash = after.shardHash
                $0.loadedAllowlistDigest = after.allowlistDigest
                $0.lastError = nil
            }
            if promote, (try? Digest.sha256(fileAt: paths.shard(shard))) == after.shardHash {
                _ = try? copyAtomically(from: paths.shard(shard), to: paths.good(shard), matching: after.shardHash)
            }
            return
        }
    }

    private func restoreGood(_ shard: BlockerShard) -> Bool {
        do {
            guard let goodHash = try Digest.sha256(fileAt: paths.good(shard)),
                  goodHash != (try Digest.sha256(fileAt: paths.shard(shard))) else { return false }
            return try copyAtomically(from: paths.good(shard), to: paths.shard(shard), matching: goodHash)
        } catch {
            return false
        }
    }

    private func copyAtomically(from source: URL, to destination: URL, matching hash: String) throws -> Bool {
        let manager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: source, to: temporary)
        guard try Digest.sha256(fileAt: temporary) == hash else { return false }
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: destination)
        }
        return true
    }
}
