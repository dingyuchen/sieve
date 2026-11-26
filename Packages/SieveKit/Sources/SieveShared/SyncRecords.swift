import CryptoKit
import Foundation

public enum Digest {
    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
    public var dnsDomainCount: Int
    public var listDomainCounts: [String: Int]

    public init(fingerprint: String, date: Date, dnsDomainCount: Int, listDomainCounts: [String: Int] = [:]) {
        self.fingerprint = fingerprint
        self.date = date
        self.dnsDomainCount = dnsDomainCount
        self.listDomainCounts = listDomainCounts
    }

    private enum CodingKeys: String, CodingKey {
        case fingerprint, date, dnsDomainCount, listDomainCounts
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fingerprint = try values.decode(String.self, forKey: .fingerprint)
        date = try values.decode(Date.self, forKey: .date)
        dnsDomainCount = try values.decode(Int.self, forKey: .dnsDomainCount)
        listDomainCounts = try values.decodeIfPresent([String: Int].self, forKey: .listDomainCounts) ?? [:]
    }

    public static func load(paths: SharedPaths = .current) -> BuildRecord? {
        try? JSONFile.read(Self.self, from: paths.build)
    }
}

public enum BuildInputs {
    private static let compilerVersion = 3

    public static func fingerprint(settings: SieveSettings, downloads: [String: DownloadRecord]) -> String {
        var data = Data()

        // Length-prefix each field so delimiters embedded in user input cannot change the framing.
        func append(_ field: String) {
            data.append(contentsOf: "\(field.utf8.count):".utf8)
            data.append(contentsOf: field.utf8)
        }

        append(String(compilerVersion))
        for list in settings.lists.filter(\.enabled).sorted(by: { $0.id < $1.id }) {
            append(list.id)
            append(downloads[list.id]?.sha256 ?? "none")
        }
        append(settings.userRules)
        return Digest.sha256(data)
    }
}
