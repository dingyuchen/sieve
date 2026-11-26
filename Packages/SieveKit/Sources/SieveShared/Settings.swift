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

public struct SieveSettings: Codable, Hashable, Sendable {
    public var lists: [FilterListConfig]
    public var userRules: String
    public var allowlist: [String]
    public var dnsEnabled: Bool
    public var dnsUpstream: DNSUpstream

    public init(lists: [FilterListConfig] = FilterCatalog.defaults, userRules: String = "", allowlist: [String] = [],
                dnsEnabled: Bool = false, dnsUpstream: DNSUpstream = .cloudflare) {
        self.lists = lists
        self.userRules = userRules
        self.allowlist = allowlist
        self.dnsEnabled = dnsEnabled
        self.dnsUpstream = dnsUpstream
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

    public enum ReadError: Error {
        /// The file could not be read. It may become accessible later.
        case unreadable(Error)
        /// The file does not contain valid settings.
        case damaged(Error)
    }

    /// Returns defaults only when the settings file is missing.
    public func load() throws -> SieveSettings {
        do {
            return try Coordinated.read(paths.settings, Self.read)
        } catch let error as ReadError {
            throw error
        } catch {
            throw ReadError.unreadable(error)
        }
    }

    /// Applies an edit to the latest settings under file coordination.
    @discardableResult
    public func update<T>(_ body: (inout SieveSettings) throws -> T) throws -> T {
        let (result, changed) = try Coordinated.write(paths.settings) { url in
            let original = try Self.read(url)
            var settings = original
            let result = try body(&settings)
            guard settings != original else { return (result, false) }
            try JSONFile.write(settings, to: url)
            return (result, true)
        }
        if changed { DarwinNotification.settingsChanged.post() }
        return result
    }

    /// Keeps a copy of damaged settings by moving the file after rechecking it under coordination.
    public func setAsideIfDamaged() throws -> URL? {
        let kept = paths.root.appendingPathComponent("settings.damaged-\(UUID().uuidString).json")
        let movedTo: URL? = try Coordinated.write(paths.settings, options: .forMoving) { url in
            do {
                _ = try Self.read(url)
                return nil
            } catch ReadError.damaged {
                try FileManager.default.moveItem(at: url, to: kept)
                return kept
            }
        }
        if movedTo != nil { DarwinNotification.settingsChanged.post() }
        return movedTo
    }

    private static func read(_ url: URL) throws -> SieveSettings {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch where error.isNoSuchFile {
            return SieveSettings()
        } catch {
            throw ReadError.unreadable(error)
        }
        var settings: SieveSettings
        do {
            settings = try JSONDecoder().decode(SieveSettings.self, from: data)
        } catch {
            throw ReadError.damaged(error)
        }
        settings.mergeCatalog()
        return settings
    }
}
