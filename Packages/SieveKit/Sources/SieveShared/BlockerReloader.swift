import FilterKit
import Foundation
#if canImport(SafariServices) && os(iOS)
import SafariServices
#endif

/// Asks Safari to reload Sieve's content blockers, retrying transient failures.
///
/// When Safari's loader has to cold-start a blocker extension, the first request
/// sometimes fails with `SFErrorDomain` 3 ("loading interrupted") even though an
/// immediate retry to the same extension succeeds. Treating that as "Safari rejected
/// the rules" would roll back rules the user just saved, so retry that error before
/// giving up. Other errors (no such extension, rejected rules) fail immediately.
public enum BlockerReloader {
    public static let attempts = 3

    /// Reloads one blocker; throws the last error if every attempt fails. A success is
    /// recorded in the `LoadLedger` if the same file was in place before and after, so the
    /// record is exactly the version Safari loaded. If recording fails, the reload counts as
    /// failed (retryable, never a rollback: see `isRejection`).
    /// - Parameter onlyIfOwed: skip the reload if Safari already has this file with the current
    ///   allowlist. Checked under the shard's lock, so a reload in flight (in any process)
    ///   finishes and records what it loaded first: an earlier request still applying an
    ///   older allowlist can't make this one skip a shard that's about to be out of date.
    public static func reload(_ shard: BlockerShard, ledger: LoadLedger = LoadLedger(),
                              lockTimeout: Duration = ShardLock.defaultTimeout, onlyIfOwed: Bool = false) async throws {
        try await withRetries(attempts: attempts, shouldRetry: isTransient) {
            try await gate.run {
                // Held across processes from the request until it's recorded (see ShardLock).
                try await ShardLock.withLock(shard, paths: ledger.paths, timeout: lockTimeout) {
                    let before = ledger.fileVersion(shard)
                    // nil if settings can't be read: never skip on that (nor record it as known).
                    let allowlistBefore = ledger.currentAllowlist()
                    if onlyIfOwed, let allowlistBefore,
                       ledger.isCurrent(shard, version: before, allowlistDigest: allowlistBefore.digest) {
                        return
                    }
                    try ledger.markReloading(shard)
                    try await reloadOnce(AppGroup.contentBlockerIdentifier(shard))
                    // Taken first: records are ordered by when Safari finished, so a slow writer
                    // can't overwrite a later reload's entry with its older result.
                    let completed = Date()
                    // The extension read the allowlist during the reload; if it changed meanwhile
                    // (even back to the same contents), or either read failed, which one it used
                    // is unknown, so record no allowlist and the shard stays owed.
                    let allowlistAfter = ledger.currentAllowlist()
                    let allowlist = allowlistBefore != nil && allowlistAfter == allowlistBefore ? allowlistBefore?.digest : nil
                    guard let before else {
                        // No shard file yet: nothing to record, but still not "applied" if the
                        // allowlist moved under it.
                        if allowlist == nil { throw AllowlistChangedError() }
                        return
                    }
                    do {
                        try ledger.recordLoaded(shard, version: before, allowlistDigest: allowlist, at: completed,
                                                heldShardLock: true)
                    } catch {
                        throw LoadLedger.WriteError(underlying: error)
                    }
                    // The file is confirmed (recorded above), but Safari may hold an allowlist
                    // that's no longer current: report it as not applied, so callers say so
                    // and it gets reloaded.
                    if allowlist == nil { throw AllowlistChangedError() }
                }
            }
        }
    }

    /// The allowlist changed while Safari was loading the blocker, so which one it applied is
    /// unknown. Retryable; never a rollback (the rules themselves loaded).
    public struct AllowlistChangedError: LocalizedError {
        public var errorDescription: String? { "The allowlist changed while Safari was loading it." }
    }

    /// Reloads blockers one at a time and returns those that still failed.
    /// Throws `CancellationError` (and stops) if the task is cancelled, so callers don't
    /// mistake cancellation for Safari rejecting rules.
    /// With `onlyIfOwed`, shards Safari already has with the current allowlist are skipped
    /// (and count as succeeded; see `reload(_:ledger:lockTimeout:onlyIfOwed:)`).
    public static func reload(_ shards: [BlockerShard], lockTimeout: Duration = ShardLock.defaultTimeout,
                              onlyIfOwed: Bool = false,
                              progress: (@MainActor (Int, Int) -> Void)? = nil) async throws -> [(BlockerShard, Error)] {
        var failures: [(BlockerShard, Error)] = []
        for (n, shard) in shards.enumerated() {
            try Task.checkCancellation()
            await progress?(n + 1, shards.count)
            do {
                try await reload(shard, lockTimeout: lockTimeout, onlyIfOwed: onlyIfOwed)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                failures.append((shard, error))
            }
        }
        // A cancelled batch's results are incomplete; never let them drive a rollback.
        try Task.checkCancellation()
        return failures
    }

    /// Runs `operation` up to `attempts` times while `shouldRetry` accepts the error,
    /// waiting a little longer after each failure. Stops early when the task is cancelled.
    public static func withRetries(attempts: Int, delay: Duration = .milliseconds(300),
                                   shouldRetry: (Error) -> Bool = { _ in true },
                                   _ operation: () async throws -> Void) async throws {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                try await operation()
                return
            } catch {
                attempt += 1
                guard attempt < attempts, !(error is CancellationError), shouldRetry(error), !Task.isCancelled else { throw error }
                try await Task.sleep(for: delay * attempt)
            }
        }
    }

    /// Whether a failed reload means Safari couldn't use the rules themselves, so rolling
    /// back to the previous rules helps: only WebKit failing to compile them
    /// (`WKErrorContentRuleListStoreCompileFailed`, e.g. invalid or too many rules).
    /// Everything else (Safari's loader, entitlements, the extension, cancellation, our own
    /// bookkeeping) says nothing about the rules: keep them and retry.
    public static func isRejection(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "WKErrorDomain" && nsError.code == 6
    }

    /// Only Safari's "loading interrupted" is worth retrying straight away.
    static func isTransient(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "SFErrorDomain" && error.code == 3
    }

    /// Every Safari reload in this process goes through here, one request at a time:
    /// `SFContentBlockerManager` creates its XPC connection lazily and concurrent first
    /// calls race on it (`xpc_connection_resume` API misuse crash). Callers are
    /// independent (the app's update, retry and allowlist paths; the web extension's
    /// toggles), so a per-call loop is not enough. Safari compiles serially anyway.
    private static let gate = SerialGate()

    private static func reloadOnce(_ identifier: String) async throws {
        #if canImport(SafariServices) && os(iOS)
        try await SFContentBlockerManager.reloadContentBlocker(withIdentifier: identifier)
        #endif
    }
}

/// Runs async operations strictly one after another, in call order.
actor SerialGate {
    private var tail: Task<Void, Never>?

    /// If the caller is cancelled while queued, `operation` doesn't start.
    func run(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let previous = tail
        let task = Task {
            await previous?.value
            try Task.checkCancellation()
            try await operation()
        }
        tail = Task { _ = try? await task.value }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
