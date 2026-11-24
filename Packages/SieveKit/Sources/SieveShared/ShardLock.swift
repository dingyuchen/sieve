import FilterKit
import Foundation

/// A per-shard lock shared by every process (the app and the web extension), held from
/// asking Safari to reload a shard until that load is recorded in the `LoadLedger`, around
/// a rollback, and while a conversion replaces the shard. Without it, a rollback could
/// replace a file in the gap between Safari accepting it and the load being recorded.
///
/// Uses `flock`, which the kernel releases if a holder dies. Acquisition polls without
/// blocking, so it honours cancellation and gives up after `timeout` (e.g. the app was
/// suspended while holding it): the caller then reports a retryable failure.
public enum ShardLock {
    /// The lock couldn't be taken (or not in time). Not a sign of bad rules: never roll
    /// back on it; retry later.
    public struct LockError: LocalizedError {
        public var underlying: Error
        public var errorDescription: String? { "Could not lock the blocker: \(underlying.localizedDescription)" }
    }

    public static let defaultTimeout: Duration = .seconds(120)

    public static func withLock<T: Sendable>(_ shard: BlockerShard, paths: SharedPaths,
                                             timeout: Duration = defaultTimeout,
                                             _ body: @Sendable () async throws -> T) async throws -> T {
        do {
            try FileManager.default.createDirectory(at: paths.shardsDirectory, withIntermediateDirectories: true)
        } catch {
            throw LockError(underlying: error)
        }
        let path = paths.shardsDirectory.appendingPathComponent(".\(shard.rawValue).lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw LockError(underlying: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
        defer { close(fd) }  // closing the descriptor releases the lock

        let deadline = ContinuousClock.now + timeout
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else {
                throw LockError(underlying: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
            }
            guard ContinuousClock.now < deadline else { throw LockError(underlying: POSIXError(.ETIMEDOUT)) }
            try await Task.sleep(for: .milliseconds(50))  // throws if cancelled
        }
        try Task.checkCancellation()  // don't start work the caller no longer wants
        return try await body()
    }
}
