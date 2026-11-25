import FilterKit
import Foundation

public struct FilterListConfig: Codable, Identifiable, Hashable, Sendable {
    public enum Target: Codable, Hashable, Sendable {
        case contentBlocker(BlockerShard)
        case dns
    }

    public var id: String
    public var name: String
    public var url: URL
    public var target: Target
    public var enabled: Bool
    public var isCustom: Bool
    public var lastUpdated: Date?
    public var lastError: String?

    public init(id: String, name: String, url: URL, target: Target, enabled: Bool, isCustom: Bool = false) {
        self.id = id
        self.name = name
        self.url = url
        self.target = target
        self.enabled = enabled
        self.isCustom = isCustom
    }
}

public enum DNSUpstream: String, Codable, CaseIterable, Identifiable, Sendable {
    case cloudflare, quad9, google

    public var id: String { rawValue }

    /// IP-literal DoH endpoints: no bootstrap DNS lookup is needed inside the tunnel.
    public var url: URL {
        switch self {
        case .cloudflare: return URL(string: "https://1.1.1.1/dns-query")!
        case .quad9: return URL(string: "https://9.9.9.9/dns-query")!
        case .google: return URL(string: "https://8.8.8.8/dns-query")!
        }
    }

    public var displayName: String {
        switch self {
        case .cloudflare: return "Cloudflare (1.1.1.1)"
        case .quad9: return "Quad9 (9.9.9.9)"
        case .google: return "Google (8.8.8.8)"
        }
    }
}

public struct ConversionSummary: Codable, Hashable, Sendable {
    public var date: Date
    public var ruleCounts: [String: Int]
    public var advancedRuleCount: Int
    public var dnsDomainCount: Int
    public var unsupportedCount: Int
    public var truncatedCount: Int?
    /// Shards whose file on disk Safari hasn't confirmed loading (e.g. blockers not running
    /// yet, or an interrupted update). Reloading the same file again may fix these.
    public var reloadErrors: [String: String]
    /// Shards whose new rules Safari rejected, rolled back to the previous file. Reloading
    /// can't fix these; only the next conversion clears them. (Optional for stored settings.)
    public var rejectedRules: [String: String]?
    /// Bumped by every `recordReloads` (app or web extension), so a long conversion can
    /// tell that reload outcomes were recorded while it ran.
    public var reloadRevision: Int?
    public init(date: Date, ruleCounts: [String: Int], advancedRuleCount: Int, dnsDomainCount: Int, unsupportedCount: Int,
                truncatedCount: Int? = nil, reloadErrors: [String: String], rejectedRules: [String: String]? = nil) {
        self.date = date
        self.ruleCounts = ruleCounts
        self.advancedRuleCount = advancedRuleCount
        self.dnsDomainCount = dnsDomainCount
        self.unsupportedCount = unsupportedCount
        self.truncatedCount = truncatedCount
        self.reloadErrors = reloadErrors
        self.rejectedRules = rejectedRules
    }

    /// Shards that may load if simply reloaded again.
    public var retryableShards: [BlockerShard] {
        reloadErrors.keys.sorted().compactMap(BlockerShard.init(rawValue:))
    }

    /// Records the outcome of reloading `attempted` shards' current files: confirmed ones
    /// lose their reload error, failed ones get one (and stay retryable).
    public mutating func recordReloads(attempted: [BlockerShard], failures: [(BlockerShard, Error)]) {
        for shard in attempted { reloadErrors[shard.rawValue] = nil }
        for (shard, error) in failures { reloadErrors[shard.rawValue] = error.localizedDescription }
        reloadRevision = (reloadRevision ?? 0) + 1
    }

    /// Applies a reload `outcome` (a copy of an earlier version of this summary, updated for
    /// the `attempted` shards) to this, the latest stored summary. Other shards keep what's
    /// stored.
    ///
    /// - Failures always carry over, even if a newer conversion replaced the summary: that
    ///   conversion may not have reloaded the shard, and a lost failure could leave Safari on
    ///   old rules (e.g. a removed exemption), while an extra retry is cheap.
    /// - Successes clear errors only for the same conversion and only if no other outcome
    ///   was recorded meanwhile (`reloadRevision` unchanged since `revisionBefore`), since
    ///   which came last is unknown.
    /// - Rollback results (rejection, restored rule count) apply only to the `restored`
    ///   shards, so a reload-only batch can't put back a stale count.
    public func applying(_ outcome: ConversionSummary, attempted: [BlockerShard], restored: Set<BlockerShard> = [],
                         revisionBefore: Int?) -> ConversionSummary {
        var merged = self
        let sameConversion = date == outcome.date
        let concurrent = !sameConversion || reloadRevision != revisionBefore
        for shard in attempted {
            let key = shard.rawValue
            if let error = outcome.reloadErrors[key] {
                if sameConversion || merged.reloadErrors[key] == nil { merged.reloadErrors[key] = error }
            } else if !concurrent {
                merged.reloadErrors[key] = nil
            }
            guard sameConversion, restored.contains(shard) else { continue }
            if let rejection = outcome.rejectedRules?[key] {
                merged.rejectedRules = (merged.rejectedRules ?? [:]).merging([key: rejection]) { $1 }
            }
            if let count = outcome.ruleCounts[key] { merged.ruleCounts[key] = count }
        }
        merged.reloadRevision = (reloadRevision ?? 0) + 1
        return merged
    }

    /// Every shard with a problem to report, for messages.
    public var problemShards: [String] {
        Set(reloadErrors.keys).union((rejectedRules ?? [:]).keys).sorted()
    }
}

public struct SieveSettings: Codable, Hashable, Sendable {
    public var lists: [FilterListConfig]
    public var userRules: String
    public var allowlist: [String] {
        didSet { if allowlist != oldValue { allowlistRevision = (allowlistRevision ?? 0) &+ 1 } }
    }
    /// Bumped by every allowlist edit (app or Safari popup), so an update can tell the
    /// allowlist changed while it ran even if it ended up the same (added, then removed).
    public var allowlistRevision: Int?
    public var dnsEnabled: Bool
    public var dnsUpstream: DNSUpstream
    public var lastConversion: ConversionSummary?

    public init(lists: [FilterListConfig] = FilterCatalog.defaults, userRules: String = "", allowlist: [String] = [],
                dnsEnabled: Bool = false, dnsUpstream: DNSUpstream = .cloudflare, lastConversion: ConversionSummary? = nil) {
        self.lists = lists
        self.userRules = userRules
        self.allowlist = allowlist
        self.dnsEnabled = dnsEnabled
        self.dnsUpstream = dnsUpstream
        self.lastConversion = lastConversion
    }

    public var allowlistSet: Set<String> { Set(allowlist.map(Domain.normalize)) }

    /// Sets whether `host` is allowlisted. Idempotent, so a request based on what a (possibly
    /// stale) popup showed can't do the opposite of what the user asked.
    /// - Returns: whether the host is allowlisted afterwards.
    @discardableResult
    public mutating func setAllowlisted(_ host: String, _ allowlisted: Bool) -> Bool {
        let domain = Self.allowlistDomain(for: host)
        if allowlisted {
            if !allowlist.contains(domain) { allowlist.append(domain); allowlist.sort() }
        } else {
            allowlist.removeAll { $0 == domain }
        }
        return isAllowlisted(host)
    }

    /// Adds or removes `host` (normalized, without `www.`) from the allowlist. Returns the new state.
    @discardableResult
    public mutating func toggleAllowlist(_ host: String) -> Bool {
        let domain = Self.allowlistDomain(for: host)
        if let i = allowlist.firstIndex(of: domain) {
            allowlist.remove(at: i)
            return false
        }
        allowlist.append(domain)
        allowlist.sort()
        return true
    }

    public func isAllowlisted(_ host: String) -> Bool {
        let normalized = Domain.normalize(host)
        return allowlist.contains { Domain.host(normalized, isOrIsSubdomainOf: $0) }
    }

    public static func allowlistDomain(for host: String) -> String {
        var d = Domain.normalize(host)
        if d.hasPrefix("www.") { d.removeFirst(4) }
        return d
    }

    /// Adds built-in lists introduced by app updates without touching user choices.
    mutating func mergeCatalog() {
        let known = Set(lists.map(\.id))
        lists.append(contentsOf: FilterCatalog.defaults.filter { !known.contains($0.id) })
    }
}

/// Reads and writes `settings.json` in the App Group with file coordination,
/// then notifies other processes (extensions) through a Darwin notification.
public struct SettingsStore: Sendable {
    public let paths: SharedPaths

    public init(paths: SharedPaths = .current) { self.paths = paths }

    public func load() -> SieveSettings {
        var result = SieveSettings()
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: paths.settings, options: [], error: &error) { url in
            result = Self.read(url)
        }
        return result
    }

    public func save(_ settings: SieveSettings) throws {
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: paths.settings, options: .forReplacing, error: &coordinationError) { url in
            do {
                // Never replace a file that can't be read or is damaged (it may hold the user's
                // settings); the app sets damaged files aside at launch.
                let stored = try Self.readStrict(url)
                // The allowlist revision only moves forward from what's stored, even if the
                // caller's copy is stale; otherwise a stale save could make an edit made in
                // between (e.g. from the popup) look like it never happened.
                var settings = settings
                settings.allowlistRevision = settings.allowlist == stored.allowlist
                    ? stored.allowlistRevision : (stored.allowlistRevision ?? 0) &+ 1
                try Self.encode(settings).write(to: url, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let e = coordinationError ?? writeError { throw e }
        DarwinNotification.settingsChanged.post()
    }

    /// Load–modify–save as one coordinated write, so concurrent updates from the app and
    /// its extensions (other processes) can't interleave and lose each other's changes.
    @discardableResult
    public func update<T>(_ body: (inout SieveSettings) throws -> T) throws -> T {
        var coordinationError: NSError?
        var outcome: Result<T, Error>?
        var wrote = false
        NSFileCoordinator().coordinate(writingItemAt: paths.settings, options: .forMerging, error: &coordinationError) { url in
            // Read and write directly: nesting another coordinator here would deadlock.
            outcome = Result {
                // Unlike `load()`, a damaged file is an error here: writing defaults back
                // would wipe the user's settings.
                let original = try Self.readStrict(url)
                var settings = original
                let result = try body(&settings)
                if settings != original {
                    try Self.encode(settings).write(to: url, options: .atomic)
                    wrote = true
                }
                return result
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw CocoaError(.fileWriteUnknown) }
        let result = try outcome.get()
        // Only real changes wake the app, tunnel and extension.
        if wrote { DarwinNotification.settingsChanged.post() }
        return result
    }

    /// Why stored settings couldn't be read.
    public enum ReadError: Error {
        /// Couldn't read the file (e.g. data protection before the first unlock): it may be
        /// fine later, so it must not be replaced.
        case unreadable(Error)
        /// The file is there but isn't valid settings.
        case damaged(Error)
    }

    /// Like `load()`, but a missing file is the only case that yields defaults.
    public func loadStrict() throws -> SieveSettings {
        var coordinationError: NSError?
        var result: Result<SieveSettings, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: paths.settings, options: [], error: &coordinationError) { url in
            result = Result { try Self.readStrict(url) }
        }
        if let coordinationError { throw ReadError.unreadable(coordinationError) }
        return try result.get()
    }

    /// Moves the settings file aside (kept for inspection) if it is still damaged, checked
    /// under coordination so a file repaired or replaced meanwhile isn't moved.
    /// - Returns: where it was kept, or nil if it isn't damaged (any more).
    public func setAsideIfDamaged() throws -> URL? {
        let kept = paths.root.appendingPathComponent("settings.damaged-\(UUID().uuidString).json")
        var coordinationError: NSError?
        var outcome: Result<URL?, Error> = .success(nil)
        NSFileCoordinator().coordinate(writingItemAt: paths.settings, options: .forMoving, error: &coordinationError) { url in
            outcome = Result {
                do {
                    _ = try Self.readStrict(url)
                    return nil  // readable now
                } catch ReadError.damaged {
                    try FileManager.default.moveItem(at: url, to: kept)
                    return kept
                }
            }
        }
        if let coordinationError { throw coordinationError }
        let movedTo = try outcome.get()
        // The effective settings are now the defaults: wake the tunnel and extensions, so
        // none keeps applying the damaged file's last good values (e.g. its allowlist).
        if movedTo != nil { DarwinNotification.settingsChanged.post() }
        return movedTo
    }

    /// Defaults only for a file that doesn't exist (not for one that can't be accessed).
    private static func readStrict(_ url: URL) throws -> SieveSettings {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            var settings = SieveSettings()
            settings.mergeCatalog()
            return settings
        } catch {
            throw ReadError.unreadable(error)
        }
        var settings: SieveSettings
        do { settings = try JSONDecoder().decode(SieveSettings.self, from: data) } catch { throw ReadError.damaged(error) }
        settings.mergeCatalog()
        return settings
    }

    private static func read(_ url: URL) -> SieveSettings {
        var result = SieveSettings()
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(SieveSettings.self, from: data) {
            result = decoded
        }
        result.mergeCatalog()
        return result
    }

    private static func encode(_ settings: SieveSettings) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(settings)
    }
}
