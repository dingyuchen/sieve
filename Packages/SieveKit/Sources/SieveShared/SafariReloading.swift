import FilterKit
import Foundation

public protocol SafariReloading: Sendable {
    func reload(_ shard: BlockerShard) async throws
}

public enum ReloadError {
    public static func isTransient(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "SFErrorDomain" && error.code == 3
    }

    public static func isRejection(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "WKErrorDomain" && error.code == 6
    }
}

#if canImport(SafariServices) && os(iOS)
import SafariServices

/// Serializes reloads in this process. SFContentBlockerManager lazily creates its XPC
/// connection, and concurrent first calls can crash with xpc_connection_resume API misuse.
public struct SafariBlockerReloader: SafariReloading {
    private static let queue = ReloadQueue()

    public init() {}

    public func reload(_ shard: BlockerShard) async throws {
        try await Self.queue.reload(shard)
    }
}

private actor ReloadQueue {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func reload(_ shard: BlockerShard) async throws {
        try Task.checkCancellation()
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        defer {
            if waiters.isEmpty {
                busy = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        try Task.checkCancellation()
        try await SFContentBlockerManager.reloadContentBlocker(withIdentifier: AppGroup.contentBlockerIdentifier(shard))
    }
}
#endif
