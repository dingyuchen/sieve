import CryptoKit
import FilterKit
import Foundation

public enum Digest {
    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256(fileAt url: URL) throws -> String? {
        do {
            return sha256(try Data(contentsOf: url, options: .alwaysMapped))
        } catch where error.isNoSuchFile {
            return nil
        }
    }

    public static func allowlist(_ allowlist: [String]) -> String {
        sha256(Data(Set(allowlist.map(Domain.normalize)).sorted().joined(separator: "\n").utf8))
    }
}

public struct DownloadRecord: Codable, Equatable, Sendable {
    public var sha256: String?
    public var etag: String?
    public var lastModified: String?
    /// The last successful check (downloaded or not modified).
    public var date: Date?
    /// The last check, successful or not.
    public var lastAttempt: Date?
    public var lastError: String?

    public init(sha256: String? = nil, etag: String? = nil, lastModified: String? = nil,
                date: Date? = nil, lastAttempt: Date? = nil, lastError: String? = nil) {
        self.sha256 = sha256
        self.etag = etag
        self.lastModified = lastModified
        self.date = date
        self.lastAttempt = lastAttempt
        self.lastError = lastError
    }

    /// Whether a list should be checked again: never checked, last failed before `retryInterval`
    /// ago (`missingTextRetryInterval` if it has no text yet), or last succeeded before
    /// `refreshInterval` ago (or its text is missing). A failure waits too, or a list server that
    /// hangs would delay every run, including each edit's build; a list with no text waits less,
    /// so a first launch or a newly enabled list that was offline doesn't go without rules for long.
    public static func isDue(_ record: DownloadRecord?, hasText: Bool, now: Date = .now,
                             refreshInterval: TimeInterval, retryInterval: TimeInterval,
                             missingTextRetryInterval: TimeInterval) -> Bool {
        guard let record, let attempt = record.lastAttempt ?? record.date else { return true }
        if record.lastError != nil {
            let wait = hasText ? retryInterval : missingTextRetryInterval
            return attempt < now.addingTimeInterval(-min(wait, refreshInterval))
        }
        return !hasText || attempt < now.addingTimeInterval(-refreshInterval)
    }
}

public struct DownloadsStore: Sendable {
    public let paths: SharedPaths

    public init(paths: SharedPaths = .current) { self.paths = paths }

    public func load() -> [String: DownloadRecord] {
        (try? Coordinated.read(paths.downloads) { try JSONFile.read([String: DownloadRecord].self, from: $0) }) ?? [:]
    }

    public func update(_ body: (inout [String: DownloadRecord]) -> Void) throws {
        try Coordinated.write(paths.downloads) { url in
            var records = (try? JSONFile.read([String: DownloadRecord].self, from: url)) ?? [:]
            body(&records)
            try JSONFile.write(records, to: url)
        }
    }
}

public struct BuildRecord: Codable, Equatable, Sendable {
    public var fingerprint: String
    public var date: Date
    public var ruleCounts: [String: Int]
    public var advancedRuleCount: Int
    public var dnsDomainCount: Int
    public var unsupportedCount: Int
    public var truncatedCount: Int

    public static func load(paths: SharedPaths = .current) -> BuildRecord? {
        try? JSONFile.read(Self.self, from: paths.build)
    }
}

public struct SafariShardState: Codable, Equatable, Sendable {
    public var loadedShardHash: String?
    public var loadedAllowlistDigest: String?
    public var lastError: String?
    public var rejected: String?
    /// What Safari rejected with no other rules to fall back to. Rejection is deterministic,
    /// so these aren't reloaded again until the shard or the allowlist changes.
    public var rejectedShardHash: String?
    public var rejectedAllowlistDigest: String?

    public init(loadedShardHash: String? = nil, loadedAllowlistDigest: String? = nil,
                lastError: String? = nil, rejected: String? = nil,
                rejectedShardHash: String? = nil, rejectedAllowlistDigest: String? = nil) {
        self.loadedShardHash = loadedShardHash
        self.loadedAllowlistDigest = loadedAllowlistDigest
        self.lastError = lastError
        self.rejected = rejected
        self.rejectedShardHash = rejectedShardHash
        self.rejectedAllowlistDigest = rejectedAllowlistDigest
    }
}

public struct SafariStateStore: Sendable {
    public let paths: SharedPaths

    public init(paths: SharedPaths = .current) { self.paths = paths }

    public func load() -> [BlockerShard: SafariShardState] {
        (try? Coordinated.read(paths.safariState, Self.read)) ?? [:]
    }

    public func update(_ shard: BlockerShard, _ body: (inout SafariShardState) -> Void) throws {
        try update { body(&$0[shard, default: SafariShardState()]) }
    }

    public func update(_ body: (inout [BlockerShard: SafariShardState]) -> Void) throws {
        try Coordinated.write(paths.safariState) { url in
            var states = Self.read(url)
            body(&states)
            let stored = Dictionary(uniqueKeysWithValues: states.map { ($0.key.rawValue, $0.value) })
            try JSONFile.write(stored, to: url)
        }
    }

    private static func read(_ url: URL) -> [BlockerShard: SafariShardState] {
        let stored = (try? JSONFile.read([String: SafariShardState].self, from: url)) ?? [:]
        return Dictionary(uniqueKeysWithValues: stored.compactMap { key, state in
            BlockerShard(rawValue: key).map { ($0, state) }
        })
    }
}

public struct ServedRecord: Codable, Equatable, Sendable {
    public var counter: Int
    public var shardHash: String
    public var allowlistDigest: String
}

public struct ServedStore: Sendable {
    public let paths: SharedPaths

    public init(paths: SharedPaths = .current) { self.paths = paths }

    public func read(_ shard: BlockerShard) -> ServedRecord? {
        try? Coordinated.read(paths.served(shard)) { try JSONFile.read(ServedRecord.self, from: $0) }
    }

    /// Records each handoff to Safari in one synchronous coordinated update.
    public func recordServe(_ shard: BlockerShard, shardHash: String, allowlistDigest: String) throws {
        try Coordinated.write(paths.served(shard)) { url in
            let previous = try? JSONFile.read(ServedRecord.self, from: url)
            let counter = (previous?.counter ?? 0) + 1
            try JSONFile.write(ServedRecord(counter: counter, shardHash: shardHash, allowlistDigest: allowlistDigest), to: url)
        }
    }
}

public enum BuildInputs {
    public static func fingerprint(settings: SieveSettings, downloads: [String: DownloadRecord]) -> String {
        var data = Data()

        // Length-prefix each field so delimiters embedded in user input cannot change the framing.
        func append(_ field: String) {
            data.append(contentsOf: "\(field.utf8.count):".utf8)
            data.append(contentsOf: field.utf8)
        }

        append(String(FilterPipeline.compilerVersion))
        for list in settings.lists.filter(\.enabled).sorted(by: { $0.id < $1.id }) {
            append(list.id)
            switch list.target {
            case .dns: append("dns")
            case .contentBlocker(let shard): append("cb:\(shard.rawValue)")
            }
            append(downloads[list.id]?.sha256 ?? "none")
        }
        append(settings.userRules)
        return Digest.sha256(data)
    }
}
