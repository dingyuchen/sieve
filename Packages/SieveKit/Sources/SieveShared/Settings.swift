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
    public var reloadErrors: [String: String]

    public init(date: Date, ruleCounts: [String: Int], advancedRuleCount: Int, dnsDomainCount: Int, unsupportedCount: Int, reloadErrors: [String: String]) {
        self.date = date
        self.ruleCounts = ruleCounts
        self.advancedRuleCount = advancedRuleCount
        self.dnsDomainCount = dnsDomainCount
        self.unsupportedCount = unsupportedCount
        self.reloadErrors = reloadErrors
    }
}

public struct SieveSettings: Codable, Hashable, Sendable {
    public var lists: [FilterListConfig]
    public var userRules: String
    public var allowlist: [String]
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
            if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(SieveSettings.self, from: data) {
                result = decoded
            }
        }
        result.mergeCatalog()
        return result
    }

    public func save(_ settings: SieveSettings) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: paths.settings, options: .forReplacing, error: &coordinationError) { url in
            do { try data.write(to: url, options: .atomic) } catch { writeError = error }
        }
        if let e = coordinationError ?? writeError { throw e }
        DarwinNotification.settingsChanged.post()
    }

    /// Load–modify–save in one step.
    @discardableResult
    public func update<T>(_ body: (inout SieveSettings) throws -> T) throws -> T {
        var settings = load()
        let result = try body(&settings)
        try save(settings)
        return result
    }
}
