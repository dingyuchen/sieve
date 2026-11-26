import CryptoKit
import Foundation

public enum Digest {
    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public struct DownloadRecord: Codable, Equatable, Sendable {
    /// The source URL for this check. Older records have an unknown source.
    public var sourceURL: URL?
    public var sha256: String?
    public var etag: String?
    public var lastModified: String?
    /// The last successful check (downloaded or not modified).
    public var date: Date?
    /// The last check, successful or not.
    public var lastAttempt: Date?
    public var lastError: String?
    // Separates a failed repair from a failed refresh of previously valid text.
    var lastAttemptWasCacheRepair: Bool?
    var lastAttemptURL: URL?

    public init(sha256: String? = nil, etag: String? = nil, lastModified: String? = nil,
                date: Date? = nil, lastAttempt: Date? = nil, lastError: String? = nil, sourceURL: URL? = nil) {
        self.sourceURL = sourceURL
        self.sha256 = sha256
        self.etag = etag
        self.lastModified = lastModified
        self.date = date
        self.lastAttempt = lastAttempt
        self.lastError = lastError
    }

    func matching(_ list: FilterListConfig) -> DownloadRecord? {
        sourceURL == list.url ? self : nil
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
        if !hasText, record.sha256 != nil, record.lastAttemptWasCacheRepair != true { return true }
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
        (try? read { $0 }) ?? [:]
    }

    func read<T>(_ body: ([String: DownloadRecord]) throws -> T) throws -> T {
        try Coordinated.read(paths.downloads) { url in
            let records = (try? JSONFile.read([String: DownloadRecord].self, from: url)) ?? [:]
            return try body(records)
        }
    }

    public func update(_ body: (inout [String: DownloadRecord]) -> Void) throws {
        try commit { records in
            body(&records)
            return []
        }
    }

    /// Removes superseded text only after the replacement record is durable.
    func commit(_ body: (inout [String: DownloadRecord]) throws -> [URL]) throws {
        try Coordinated.write(paths.downloads) { url in
            var records = (try? JSONFile.read([String: DownloadRecord].self, from: url)) ?? [:]
            let superseded = try body(&records)
            try JSONFile.write(records, to: url)
            for file in superseded { try? FileManager.default.removeItem(at: file) }
        }
    }
}

public struct BuildRecord: Codable, Equatable, Sendable {
    public var fingerprint: String
    public var date: Date
    public var dnsDomainCount: Int
    /// Includes every list read by the build, even if it contributed zero domains.
    public var listDomainCounts: [String: Int]
    public var dnsSHA256: String?

    public init(fingerprint: String, date: Date, dnsDomainCount: Int, listDomainCounts: [String: Int] = [:],
                dnsSHA256: String? = nil) {
        self.fingerprint = fingerprint
        self.date = date
        self.dnsDomainCount = dnsDomainCount
        self.listDomainCounts = listDomainCounts
        self.dnsSHA256 = dnsSHA256
    }

    private enum CodingKeys: String, CodingKey {
        case fingerprint, date, dnsDomainCount, listDomainCounts, dnsSHA256
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fingerprint = try values.decode(String.self, forKey: .fingerprint)
        date = try values.decode(Date.self, forKey: .date)
        dnsDomainCount = try values.decode(Int.self, forKey: .dnsDomainCount)
        listDomainCounts = try values.decodeIfPresent([String: Int].self, forKey: .listDomainCounts) ?? [:]
        dnsSHA256 = try values.decodeIfPresent(String.self, forKey: .dnsSHA256)
    }

    public static func load(paths: SharedPaths = .current) -> BuildRecord? {
        try? JSONFile.read(Self.self, from: paths.build)
    }

    func matches(fingerprint: String, dnsBlocklist: URL) -> Bool {
        guard self.fingerprint == fingerprint, let dnsSHA256,
              let data = try? Data(contentsOf: dnsBlocklist, options: .alwaysMapped) else { return false }
        return Digest.sha256(data) == dnsSHA256
    }
}

public enum BuildInputs {
    private static let compilerVersion = 6

    public static func fingerprint(settings: SieveSettings, downloads: [String: DownloadRecord]) -> String {
        var listDigests: [String: String] = [:]
        for list in settings.lists where list.enabled {
            listDigests[list.id] = downloads[list.id]?.sha256
        }
        return fingerprint(settings: settings, listDigests: listDigests)
    }

    static func fingerprint(settings: SieveSettings, listDigests: [String: String]) -> String {
        var data = Data()

        // Length-prefix each field so delimiters embedded in user input cannot change the framing.
        func append(_ field: String) {
            data.append(contentsOf: "\(field.utf8.count):".utf8)
            data.append(contentsOf: field.utf8)
        }

        append(String(compilerVersion))
        for list in settings.lists.filter(\.enabled).sorted(by: { $0.id < $1.id }) {
            append(list.id)
            append(list.url.absoluteString)
            append(listDigests[list.id] ?? "none")
        }
        append(settings.userRules)
        return Digest.sha256(data)
    }
}
