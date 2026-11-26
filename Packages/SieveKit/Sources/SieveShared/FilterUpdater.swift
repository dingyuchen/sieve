import FilterKit
import Foundation

public protocol ListDownloading: Sendable {
    /// The previous record is supplied only when the cached text matches the source URL and digest.
    func fetch(_ list: FilterListConfig, previous: DownloadRecord?) async -> FetchResult
}

public enum FetchResult: Sendable {
    case notModified
    case downloaded(Data, etag: String?, lastModified: String?)
    case failed(String)
}

public struct URLSessionListDownloader: ListDownloading {
    private let session: URLSession

    public init(session: URLSession = .shared) { self.session = session }

    public func fetch(_ list: FilterListConfig, previous: DownloadRecord?) async -> FetchResult {
        var request = URLRequest(url: list.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("Sieve/1.0 (iOS DNS filter)", forHTTPHeaderField: "User-Agent")
        request.setValue(previous?.etag, forHTTPHeaderField: "If-None-Match")
        request.setValue(previous?.lastModified, forHTTPHeaderField: "If-Modified-Since")
        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            if let http {
                if http.statusCode == 304 { return .notModified }
                guard (200..<300).contains(http.statusCode) else { return .failed("HTTP \(http.statusCode)") }
            }
            guard String(data: data, encoding: .utf8) != nil else { return .failed("Not UTF-8 text") }
            return .downloaded(data, etag: http?.value(forHTTPHeaderField: "ETag"),
                               lastModified: http?.value(forHTTPHeaderField: "Last-Modified"))
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

public struct BuildOutput: Sendable {
    public var dns: Data
    public var dnsDomainCount: Int

    public var listDomainCounts: [String: Int]
    public var listDigests: [String: String]

    public init(dns: Data, dnsDomainCount: Int, listDomainCounts: [String: Int] = [:],
                listDigests: [String: String] = [:]) {
        self.dns = dns
        self.dnsDomainCount = dnsDomainCount
        self.listDomainCounts = listDomainCounts
        self.listDigests = listDigests
    }
}

public struct PublishResult: Sendable {
    public var dnsChanged: Bool

    public init(dnsChanged: Bool) {
        self.dnsChanged = dnsChanged
    }
}

public protocol FilterCompiling: Sendable {
    func build(settings: SieveSettings) throws -> BuildOutput
    func publish(_ output: BuildOutput, fingerprint: String) throws -> PublishResult
}

public struct FilterUpdater: FilterCompiling {
    public let paths: SharedPaths

    public init(paths: SharedPaths = .current) { self.paths = paths }

    private enum DownloadOutcome: Sendable {
        case downloaded(Data, DownloadRecord)
        case notModified(DownloadRecord)
        case failed(String, repairingCache: Bool)
    }

    /// Downloads enabled lists concurrently. Returns per-list errors (nil on success).
    public func download(_ lists: [FilterListConfig], using downloader: ListDownloading) async -> [String: String?] {
        let enabled = lists.filter(\.enabled)
        guard !enabled.isEmpty else { return [:] }
        do {
            try FileManager.default.createDirectory(at: paths.listsDirectory, withIntermediateDirectories: true)
        } catch {
            return enabled.reduce(into: [:]) { $0[$1.id] = error.localizedDescription }
        }

        let store = DownloadsStore(paths: paths)
        let previous = store.load()
        // Fetch concurrently, then publish text and update its record under the same coordination.
        let results = await withTaskGroup(of: (String, DownloadOutcome).self) { group in
            for list in enabled {
                group.addTask {
                    let previousRecord = previous[list.id]?.matching(list)
                    let record = cachedText(for: list, record: previousRecord) == nil ? nil : previousRecord
                    switch await downloader.fetch(list, previous: record) {
                    case .downloaded(let data, let etag, let lastModified):
                        let now = Date.now
                        let record = DownloadRecord(sha256: Digest.sha256(data), etag: etag,
                                                    lastModified: lastModified, date: now, lastAttempt: now,
                                                    sourceURL: list.url)
                        return (list.id, .downloaded(data, record))
                    case .notModified:
                        guard let record else { return (list.id, .failed("HTTP 304 without matching cached text", repairingCache: true)) }
                        return (list.id, .notModified(record))
                    case .failed(let error):
                        return (list.id, .failed(error, repairingCache: record == nil))
                    }
                }
            }
            var results: [String: DownloadOutcome] = [:]
            for await (id, result) in group { results[id] = result }
            return results
        }

        var errors: [String: String?] = [:]
        do {
            let now = Date.now
            try store.update { records in
                for list in enabled {
                    let id = list.id
                    guard let result = results[id] else { continue }
                    let previous = records[id]
                    var record = previous?.matching(list) ?? DownloadRecord(sourceURL: list.url)
                    switch result {
                    case .downloaded(let data, let fetched):
                        do {
                            try data.write(to: paths.listText(id: id), options: .atomic)
                            record = fetched
                            errors[id] = .some(nil)
                        } catch {
                            record.lastAttempt = now
                            record.lastError = error.localizedDescription
                            record.lastAttemptWasCacheRepair = cachedText(for: list, record: record) == nil ? true : nil
                            errors[id] = error.localizedDescription
                        }
                    case .notModified(let checked):
                        guard record.sha256 == checked.sha256 else {
                            errors[id] = "Cached text changed during the download"
                            continue
                        }
                        record.date = now
                        record.lastAttempt = now
                        record.lastError = nil
                        record.lastAttemptWasCacheRepair = nil
                        errors[id] = .some(nil)
                    case .failed(let error, let repairingCache):
                        record.lastAttempt = now
                        record.lastError = error
                        record.lastAttemptWasCacheRepair = repairingCache ? true : nil
                        errors[id] = error
                    }
                    record.wasEnabledLegacyDNSList = previous?.wasEnabledLegacyDNSList
                    records[id] = record
                }
            }
        } catch {
            for (id, result) in results {
                if case .failed(let message, _) = result {
                    errors[id] = message
                } else {
                    errors[id] = error.localizedDescription
                }
            }
        }
        return errors
    }

    public func download(_ lists: [FilterListConfig], session: URLSession = .shared) async -> [String: String?] {
        await download(lists, using: URLSessionListDownloader(session: session))
    }

    public func hasCachedText(for list: FilterListConfig) -> Bool {
        let record = DownloadsStore(paths: paths).load()[list.id]
        return cachedText(for: list, record: record) != nil
    }

    func verifiedDigests(for lists: [FilterListConfig], records: [String: DownloadRecord]) -> [String: String] {
        var digests: [String: String] = [:]
        for list in lists {
            digests[list.id] = cachedText(for: list, record: records[list.id])?.digest
        }
        return digests
    }

    private func cachedText(for list: FilterListConfig, record: DownloadRecord?) -> (data: Data, digest: String)? {
        guard let hash = record?.matching(list)?.sha256,
              let data = try? Data(contentsOf: paths.listText(id: list.id)),
              Digest.sha256(data) == hash else { return nil }
        return (data, hash)
    }

    /// Builds the DNS blocklist from cached text and user rules.
    public func build(settings: SieveSettings) throws -> BuildOutput {
        try Task.checkCancellation()
        let records = DownloadsStore(paths: paths).load()
        var builder = DNSBlocklistBuilder()
        var listDomainCounts: [String: Int] = [:]
        var listDigests: [String: String] = [:]
        for list in settings.lists.filter(\.enabled).sorted(by: { $0.id < $1.id }) {
            try Task.checkCancellation()
            guard let text = cachedText(for: list, record: records[list.id]) else { continue }
            listDigests[list.id] = text.digest
            let previousCount = builder.blockingEntryCount
            builder.add(listText: String(decoding: text.data, as: UTF8.self))
            listDomainCounts[list.id] = builder.blockingEntryCount - previousCount
        }
        let beforeUserRules = builder.blockingEntryCount
        builder.add(listText: settings.userRules)
        listDomainCounts["user-rules"] = builder.blockingEntryCount - beforeUserRules
        try Task.checkCancellation()
        let dns = builder.build()
        try Task.checkCancellation()
        return BuildOutput(dns: dns, dnsDomainCount: builder.blockedCount,
                           listDomainCounts: listDomainCounts, listDigests: listDigests)
    }

    public func publish(_ output: BuildOutput, fingerprint: String) throws -> PublishResult {
        try Task.checkCancellation()
        try paths.createDirectories()
        let dnsChanged = try writeIfChanged(output.dns, to: paths.dnsBlocklist)
        defer { if dnsChanged { DarwinNotification.dnsBlocklistChanged.post() } }

        try Task.checkCancellation()
        let record = BuildRecord(fingerprint: fingerprint, date: .now, dnsDomainCount: output.dnsDomainCount,
                                 listDomainCounts: output.listDomainCounts, dnsSHA256: Digest.sha256(output.dns))
        try JSONFile.write(record, to: paths.build)
        return PublishResult(dnsChanged: dnsChanged)
    }

    private func writeIfChanged(_ data: Data, to url: URL) throws -> Bool {
        if let existing = try? Data(contentsOf: url, options: .alwaysMapped), existing == data { return false }
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
        return true
    }

    public struct CompileResult: Sendable {
        public var dnsDomainCount: Int
        public var dnsChanged: Bool
    }

    public func compile(settings: SieveSettings) async throws -> CompileResult {
        let output = try build(settings: settings)
        let fingerprint = BuildInputs.fingerprint(settings: settings, listDigests: output.listDigests)
        let result = try publish(output, fingerprint: fingerprint)
        return CompileResult(dnsDomainCount: output.dnsDomainCount, dnsChanged: result.dnsChanged)
    }
}
